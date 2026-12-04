#!/usr/bin/env bash
# Установщик окружения Claude Code на Debian 13 / Ubuntu Server 26.04 LTS. Вопросов не задаёт. Сеть не
# трогает: на машине она должна быть готова.
#
#   sudo bash bootstrap.sh [--dry-run] [--yes] [--os debian|ubuntu]
#   --yes: на все вопросы о замене файлов отвечать «да» (diff всё равно печатается, .bak сохраняется).
#   На вопрос можно ответить «все» — «да» на этот и все следующие.
#
# bootstrap.sh — один автономный файл: этот скрипт и все файлы эталона внутри
# (собирает infra/build.sh). С GitHub ничего не скачивается, файл можно
# перенести флешкой. Из сети берутся только пакеты ОС и Claude Code.
#
# Каждая команда, меняющая систему, сначала печатается (строка «+ …»), потом
# выполняется. Существующие файлы без вопроса не заменяются; при замене
# старый файл сохраняется рядом с суффиксом .bak-<дата>. Повторный запуск
# обновляет машину и не трогает source/, memory/ и вход в Claude.
set -Eeuo pipefail
# su без дефиса оставляет PATH обычного пользователя без /usr/sbin (useradd и др.)
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Неожиданная ошибка не должна обрывать установку молча.
trap 'printf "\nОШИБКА: установка прервана, строка %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
INFRA_DIR="$(dirname "$SELF")"
GOLDEN_DIR=/opt/claude-golden
BUNDLED=0
BUILD_ID=""

AGENT_USER=claude
AGENT_HOME=/home/claude
WORKDIR=/home/claude/github

CLAUDE_KEY_URL=https://downloads.claude.ai/keys/claude-code.asc
CLAUDE_KEY_FILE=/etc/apt/keyrings/claude-code.asc
CLAUDE_KEY_FPR=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
CLAUDE_APT_LIST=/etc/apt/sources.list.d/claude-code.list
CLAUDE_APT_LINE="deb [signed-by=$CLAUDE_KEY_FILE] https://downloads.claude.ai/claude-code/apt/stable stable main"

# Имена этих пакетов одинаковы в Debian и Ubuntu; passt содержит pasta для podman.
PACKAGES=(sudo curl git gnupg tmux auditd qemu-guest-agent podman uidmap passt openssh-client acl)

DRY=0
ALL=0
TARGET_OS=""
STAMP="$(date +%Y%m%d-%H%M%S)"
RESULTS=()
FAILS=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    -y|--yes) ALL=1 ;;
    --os)
      case "${2:-}" in
        debian|ubuntu) TARGET_OS=$2; shift ;;
        *) echo "для --os укажите debian или ubuntu" >&2; exit 2 ;;
      esac
      ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$SELF"; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; exit 2 ;;
  esac
  shift
done

# --- вывод и выполнение ---------------------------------------------------

step() { printf '\n==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '    ВНИМАНИЕ: %s\n' "$*" >&2; }
die()  { printf '\nОШИБКА: %s\n' "$*" >&2; exit 1; }

# Печатает команду и выполняет её (в --dry-run только печатает).
run() {
  printf '+ '; printf '%q ' "$@"; printf '\n'
  [ "$DRY" -eq 1 ] || "$@"
}

# То же от имени пользователя агента, с его HOME.
run_as_agent() {
  printf '+ (от %s) ' "$AGENT_USER"; printf '%q ' "$@"; printf '\n'
  [ "$DRY" -eq 1 ] || as_agent "$@"
}

# Без печати: для проверок, которые ничего не меняют.
as_agent() {
  if [ "$(id -un)" = "$AGENT_USER" ]; then
    (cd "$AGENT_HOME" && "$@")
  elif [ "$EUID" -eq 0 ]; then
    # shellcheck disable=SC2016  # $HOME и $@ раскрывает внутренний sh
    runuser -u "$AGENT_USER" -- env HOME="$AGENT_HOME" USER="$AGENT_USER" LOGNAME="$AGENT_USER" \
      sh -c 'cd "$HOME" && exec "$@"' sh "$@"
  else
    return 1
  fi
}

result() {  # result PASS|FAIL текст
  RESULTS+=("$1  $2")
  [ "$1" = PASS ] || FAILS=$((FAILS + 1))
}

# Ответы читаются из stdin. ask_yes: 0 — да, 1 — нет, 2 — ввод кончился.
ask_yes() {
  if [ "$DRY" -eq 1 ]; then
    note "(dry-run) здесь был бы вопрос: $1 — считаю «нет»"
    return 1
  fi
  if [ "$ALL" -eq 1 ]; then
    printf '%s — да (--yes или «все»)\n' "$1" >&2
    return 0
  fi
  local reply
  while printf '%s [да/нет/все]: ' "$1" >&2 && IFS= read -r reply; do
    reply="${reply//[[:space:]]/}"
    case "${reply,,}" in
      все|всё|a|all) ALL=1; return 0 ;;
      да|д|yes|y) return 0 ;;
      нет|н|no|n) return 1 ;;
    esac
  done
  printf '\n' >&2
  return 2
}

# --- файлы -------------------------------------------------------------

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

# Автономная сборка: файлы эталона лежат в конце этого же файла после строки-метки
# (tar.gz в base64). Распаковываем во временную папку и работаем с ней.
payload_line="$(awk '/^__INFRA_PAYLOAD__$/ {print NR + 1; exit}' "$SELF")"
if [ -n "$payload_line" ]; then
  install -d "$TMPD/infra"
  tail -n +"$payload_line" "$SELF" | base64 -d | tar -xz -C "$TMPD/infra" \
    || die "не удалось распаковать файлы эталона из $SELF"
  INFRA_DIR="$TMPD/infra"
  BUNDLED=1
  BUILD_ID="$(tail -n +"$payload_line" "$SELF" | sha256sum | cut -c1-12)"
fi

# put_file ИСТОЧНИК НАЗНАЧЕНИЕ РЕЖИМ ВЛАДЕЛЕЦ:ГРУППА
# 0 — файл на месте (совпадал или установлен), 1 — человек отказался заменять.
CHANGED=0
put_file() {
  local src=$1 dest=$2 mode=$3 owner=$4
  if [ -e "$dest" ]; then
    if cmp -s "$src" "$dest" 2>/dev/null; then
      note "без изменений: $dest"
      local cur
      cur="$(stat -c '%a %U:%G' "$dest" 2>/dev/null || true)"
      if [ "$cur" != "$mode $owner" ]; then
        run chmod "$mode" "$dest" || die "не удалось chmod $dest"
        run chown "$owner" "$dest" || die "не удалось chown $dest"
      fi
      return 0
    fi
    note "$dest уже есть и отличается:"
    diff -u "$dest" "$src" | sed 's/^/      /' || true
    if [ "$DRY" -eq 1 ]; then
      # в dry-run показываем путь «да»: обязательные файлы иначе остановили бы прогон
      note "(dry-run) здесь вопрос «Заменить $dest?»; при «да»:"
    elif ! ask_yes "Заменить $dest (старый сохранится как $dest.bak-$STAMP)?"; then
      warn "оставлен как есть: $dest"
      return 1
    fi
    # put_file зовут с «|| true», а там set -e не действует: ошибки проверяем явно
    run cp -p "$dest" "$dest.bak-$STAMP" || die "не удалось сохранить копию $dest, файл не заменён"
  fi
  run install -D -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$src" "$dest" \
    || die "не удалось установить $dest"
  CHANGED=1
}

# Каталог в домашней папке агента (install -D создал бы его от root).
agent_dir() {  # agent_dir КАТАЛОГ РЕЖИМ
  if [ -d "$1" ] && [ "$(stat -c %U "$1")" = "$AGENT_USER" ]; then
    return 0
  fi
  run install -d -m "$2" -o "$AGENT_USER" -g "$AGENT_USER" "$1"
}

# --- шаги ----------------------------------------------------------------

check_system() {
  step "1. Проверки"
  if [ "$EUID" -ne 0 ]; then
    [ "$DRY" -eq 1 ] || die "нужен root: запустите через sudo: sudo bash bootstrap.sh — или, если sudo нет, войдите в root командой «su -» (именно с дефисом) и запустите снова"
    warn "запуск не от root: в dry-run это допустимо, часть проверок будет неполной"
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  if [ -n "$TARGET_OS" ] && [ "$TARGET_OS" != "${ID:-}" ]; then
    die "выбрана ОС $TARGET_OS (--os), а здесь ${PRETTY_NAME:-неизвестная система} (ID=${ID:-не задан})"
  fi
  TARGET_OS=${TARGET_OS:-${ID:-}}
  case "$TARGET_OS:${VERSION_ID:-}" in
    debian:13|ubuntu:26.04) ;;
    *) die "нужен Debian 13 или Ubuntu Server 26.04 LTS, а здесь ${PRETTY_NAME:-неизвестная система} (ID=${ID:-не задан}, VERSION_ID=${VERSION_ID:-не задан})" ;;
  esac
  note "система: $PRETTY_NAME"
  for f in CLAUDE.md systemd/claude-agent.service \
           systemd/claude-agent.service.d/{resume,workdir,wait-dns,wait-time}.conf \
           systemd/claude-code-update.{service,timer} \
           bin/claude-agent-start bin/claude-rc bin/claude-connect-memory bin/jarvis-plan-backoff bin/exchange-new \
           bin/agent-attach bin/cc-watchdog bin/jarvis-check-tick profile/claude-alias.sh \
           templates/cc-watchdog.conf systemd-user/cc-watchdog.{service,timer} \
           templates/plan-check.conf templates/plan-check.md systemd-user/jarvis-check.{service,timer} \
           bin/claude-audit-refresh systemd/claude-audit-refresh.{service,path} profile/sshd-agents-deny.conf \
           managed-settings.json agents/silent-failure-hunter.md agents/network-config-reviewer.md \
           templates/memory/README.md templates/host/JOURNAL.md; do
    [ -r "$INFRA_DIR/$f" ] || die "нет файла $INFRA_DIR/$f"
  done
  if [ "$BUNDLED" -eq 1 ]; then
    note "файлы эталона внутри $SELF (сборка $BUILD_ID)"
  else
    note "файлы эталона из папки $INFRA_DIR (не сборка bootstrap.sh)"
  fi
}

# От root выполняется этот файл. Если агент может его менять (например, он
# лежит в его домашней папке), он получил бы root.
check_source_trust() {
  [ "$EUID" -eq 0 ] && id "$AGENT_USER" >/dev/null 2>&1 || return 0
  local p
  while IFS= read -r -d '' p; do
    # каталог со sticky-битом (как /tmp): чужой файл в нём агент не удалит и не подменит
    if [ -d "$p" ] && [ -k "$p" ] && [ "$(stat -c %U "$p")" != "$AGENT_USER" ]; then
      continue
    fi
    if runuser -u "$AGENT_USER" -- test -w "$p" 2>/dev/null; then
      die "$p доступен на запись пользователю $AGENT_USER. Положите bootstrap.sh туда, где пишете только вы или root (не в $AGENT_HOME), и запустите снова."
    fi
  done < <(
    # одним файлом — он сам; из папки (без сборки) — вся папка infra/; плюс каталоги выше
    if [ "$BUNDLED" -eq 1 ]; then printf '%s\0' "$SELF"; else find "$INFRA_DIR" -print0; fi
    p=$SELF
    while p=$(dirname "$p"); [ "$p" != / ]; do printf '%s\0' "$p"; done
  )
  note "$SELF и каталоги над ним пользователю $AGENT_USER на запись недоступны"
}

create_user() {
  step "2. Пользователь $AGENT_USER"
  if id "$AGENT_USER" >/dev/null 2>&1; then
    note "уже есть: $(id "$AGENT_USER")"
    local home
    home="$(getent passwd "$AGENT_USER" | cut -d: -f6)"
    [ "$home" = "$AGENT_HOME" ] || die "домашняя папка $AGENT_USER — $home, ожидалась $AGENT_HOME"
  else
    # UID выбирает useradd: существующий ubuntu (обычно UID 1000) не меняется.
    run useradd -m -s /bin/bash -c 'Claude Code agent' "$AGENT_USER"
  fi
  # useradd не трогает уже существующую папку: тогда она может быть чужой
  if [ -d "$AGENT_HOME" ] && [ "$(stat -c %U "$AGENT_HOME")" != "$AGENT_USER" ]; then
    die "$AGENT_HOME принадлежит $(stat -c %U "$AGENT_HOME"), а не $AGENT_USER. Проверьте, откуда она, и сделайте: chown $AGENT_USER:$AGENT_USER $AGENT_HOME"
  fi
  if [ "$(passwd -S "$AGENT_USER" 2>/dev/null | awk '{print $2}')" = L ]; then
    note "пароль заблокирован"
  else
    run passwd -l "$AGENT_USER"
  fi
  if id -nG "$AGENT_USER" 2>/dev/null | tr ' ' '\n' | grep -qx sudo; then
    warn "$AGENT_USER состоит в группе sudo"
    if ask_yes "Убрать $AGENT_USER из группы sudo?"; then
      run gpasswd -d "$AGENT_USER" sudo
    fi
  fi
  agent_dir "$WORKDIR" 755
}

install_packages() {
  step "3. Пакеты"
  local missing=() p
  for p in "${PACKAGES[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  if [ ${#missing[@]} -eq 0 ]; then
    note "все пакеты уже стоят"
    return
  fi
  note "поставлю: ${missing[*]}"
  run apt-get update
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
}

key_fpr() {  # отпечаток единственного ключа в файле, иначе пусто
  local out
  out="$(gpg --show-keys --with-colons "$1" 2>/dev/null)" || return 0
  [ "$(grep -c '^pub:' <<<"$out")" -eq 1 ] || return 0
  awk -F: '$1=="fpr"{print $10; exit}' <<<"$out"
}

install_claude_code() {
  step "4. Claude Code из репозитория Anthropic (канал stable)"
  if [ -r "$CLAUDE_KEY_FILE" ] && [ "$(key_fpr "$CLAUDE_KEY_FILE")" = "$CLAUDE_KEY_FPR" ]; then
    note "ключ на месте, отпечаток совпадает: $CLAUDE_KEY_FPR"
  else
    [ -e "$CLAUDE_KEY_FILE" ] && warn "$CLAUDE_KEY_FILE есть, но отпечаток другой или файл не читается"
    run curl -fsSL "$CLAUDE_KEY_URL" -o "$TMPD/claude-code.asc"
    if [ "$DRY" -eq 0 ]; then
      local got
      got="$(key_fpr "$TMPD/claude-code.asc")"
      [ "$got" = "$CLAUDE_KEY_FPR" ] \
        || die "отпечаток скачанного ключа «${got:-нет}» не совпадает с $CLAUDE_KEY_FPR, ставить не буду"
      note "отпечаток ключа проверен: $got"
      put_file "$TMPD/claude-code.asc" "$CLAUDE_KEY_FILE" 644 root:root \
        || die "без ключа Anthropic продолжать нельзя"
    else
      note "(dry-run) после скачивания сверю отпечаток с $CLAUDE_KEY_FPR"
      run install -D -m 644 -o root -g root "$TMPD/claude-code.asc" "$CLAUDE_KEY_FILE"
    fi
  fi
  printf '%s\n' "$CLAUDE_APT_LINE" >"$TMPD/claude-code.list"
  put_file "$TMPD/claude-code.list" "$CLAUDE_APT_LIST" 644 root:root \
    || die "без репозитория Anthropic продолжать нельзя"
  if dpkg-query -W -f='${Status}' claude-code 2>/dev/null | grep -q 'install ok installed'; then
    note "claude-code уже стоит: $(claude --version 2>/dev/null || echo '?')"
  else
    run apt-get update
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y claude-code
  fi
}

install_rules() {
  step "5. Правила Claude: /etc/claude-code/CLAUDE.md"
  put_file "$INFRA_DIR/CLAUDE.md" /etc/claude-code/CLAUDE.md 644 root:root || true
  # Хостовый слой правил: создаётся один раз, дальше его ведёт владелец от root
  [ -e /etc/claude-code/host.md ] || put_file "$INFRA_DIR/templates/host/CLAUDE.md" /etc/claude-code/host.md 644 root:root || true
  # Запреты для всех сессий на машине (чтение ключей, .env, «curl | bash»); агент их не снимет
  put_file "$INFRA_DIR/managed-settings.json" /etc/claude-code/managed-settings.json 644 root:root || true
  # Субагенты эталона: в домашней папке агента, это только промпты, root их не исполняет
  agent_dir "$AGENT_HOME/.claude" 775
  agent_dir "$AGENT_HOME/.claude/agents" 755
  local a
  for a in silent-failure-hunter network-config-reviewer; do
    put_file "$INFRA_DIR/agents/$a.md" "$AGENT_HOME/.claude/agents/$a.md" 644 "$AGENT_USER:$AGENT_USER" || true
  done
  # Единственный файл правил: старые дополнительные CLAUDE.md в рабочей папке убираем,
  # иначе агент получит второй, расходящийся источник правил.
  run rm -f "$AGENT_HOME/github/CLAUDE.md"
  if ! cmp -s "$INFRA_DIR/CLAUDE.md" /etc/claude-code/CLAUDE.md; then
    warn "/etc/claude-code/CLAUDE.md не совпадает с infra/CLAUDE.md — правила не установлены"
  fi
}

install_exchange() {
  # Общая папка агентов и владельца для обмена файлами внутри VM.
  # Группа agents; setgid и default ACL, чтобы файлы любого участника были доступны остальным.
  step "5b. Общая папка обмена: /home/exchange (группа agents)"
  getent group agents >/dev/null || run groupadd agents
  run usermod -aG agents "$AGENT_USER"
  id codex >/dev/null 2>&1 && run usermod -aG agents codex || true
  run install -d -m 2775 -o root -g agents /home/exchange
  run setfacl -m g:agents:rwx -m d:g:agents:rwx /home/exchange
  note "/home/exchange: root:agents, 2775, default ACL группы agents"
  # Владелец (тот, кто запустил установку через sudo, например g) пишет в обмен через ACL,
  # не вступая в группу agents. Переопределение: CC_OWNER_USER=имя.
  local owner="${CC_OWNER_USER:-${SUDO_USER:-$(logname 2>/dev/null || true)}}"
  if [ -n "$owner" ] && [ "$owner" != root ] && [ "$owner" != "$AGENT_USER" ] && id "$owner" >/dev/null 2>&1; then
    run setfacl -R -m "u:$owner:rwX" /home/exchange
    run find /home/exchange -type d -exec setfacl -d -m "u:$owner:rwX" {} +
    note "/home/exchange: владелец $owner — чтение и запись через ACL (без группы agents)"
  else
    warn "владелец для /home/exchange не определён (установка не через sudo?): задайте CC_OWNER_USER=имя и повторите"
  fi
}

install_systemd() {
  step "6. Служба агента, обновление Claude Code, скрипты"
  local d=/etc/systemd/system f
  CHANGED=0
  put_file "$INFRA_DIR/systemd/claude-agent.service" "$d/claude-agent.service" 644 root:root || true
  for f in resume wait-dns wait-time workdir; do
    put_file "$INFRA_DIR/systemd/claude-agent.service.d/$f.conf" \
      "$d/claude-agent.service.d/$f.conf" 644 root:root || true
  done
  UNITS_CHANGED=$CHANGED
  for f in claude-code-update.service claude-code-update.timer; do
    put_file "$INFRA_DIR/systemd/$f" "$d/$f" 644 root:root || true
  done
  agent_dir "$AGENT_HOME/.local" 755
  agent_dir "$AGENT_HOME/.local/bin" 755
  for f in claude-agent-start claude-rc claude-connect-memory jarvis-plan-backoff exchange-new; do
    put_file "$INFRA_DIR/bin/$f" "$AGENT_HOME/.local/bin/$f" 755 "$AGENT_USER:$AGENT_USER" || true
  done
  # Сторож зависшей сессии: скрипт, конфиг (существующий не трогаем) и пользовательские юниты
  put_file "$INFRA_DIR/bin/cc-watchdog" "$AGENT_HOME/.local/bin/cc-watchdog" 755 "$AGENT_USER:$AGENT_USER" || true
  agent_dir "$AGENT_HOME/.config" 755
  agent_dir "$AGENT_HOME/.config/cc-watchdog" 755
  if [ -e "$AGENT_HOME/.config/cc-watchdog/watchdog.conf" ]; then
    note "конфиг сторожа уже есть, не трогаю: $AGENT_HOME/.config/cc-watchdog/watchdog.conf"
  else
    put_file "$INFRA_DIR/templates/cc-watchdog.conf" "$AGENT_HOME/.config/cc-watchdog/watchdog.conf" 644 "$AGENT_USER:$AGENT_USER" || true
  fi
  agent_dir "$AGENT_HOME/.config/systemd" 755
  agent_dir "$AGENT_HOME/.config/systemd/user" 755
  # Сторож сессии и плановых проверок: скрипт, настройки (существующие не трогаем), юниты
  put_file "$INFRA_DIR/bin/jarvis-check-tick" "$AGENT_HOME/.local/bin/jarvis-check-tick" 755 "$AGENT_USER:$AGENT_USER" || true
  if [ -e "$AGENT_HOME/.config/plan-check.conf" ]; then
    note "настройки плановых проверок уже есть, не трогаю: $AGENT_HOME/.config/plan-check.conf"
  else
    put_file "$INFRA_DIR/templates/plan-check.conf" "$AGENT_HOME/.config/plan-check.conf" 644 "$AGENT_USER:$AGENT_USER" || true
  fi
  for f in cc-watchdog.service cc-watchdog.timer jarvis-check.service jarvis-check.timer; do
    put_file "$INFRA_DIR/systemd-user/$f" "$AGENT_HOME/.config/systemd/user/$f" 644 "$AGENT_USER:$AGENT_USER" || true
  done
  # claude, codex, gemini, jarvis = подключение к единственным сессиям агентов (tmux) для входящих по SSH
  put_file "$INFRA_DIR/bin/agent-attach" /usr/local/bin/agent-attach 755 root:root || true
  put_file "$INFRA_DIR/profile/claude-alias.sh" /etc/profile.d/claude-alias.sh 644 root:root || true
  # Старый таймер задач из канала GitHub больше не нужен: убираем, если остался от прошлой установки
  run rm -f "$AGENT_HOME/.local/bin/claude-watch-exchange"
  # Аудит запуска программ для группы agents и запрет входа агентов по SSH
  put_file "$INFRA_DIR/bin/claude-audit-refresh" /usr/local/sbin/claude-audit-refresh 755 root:root || true
  for f in claude-audit-refresh.service claude-audit-refresh.path; do
    put_file "$INFRA_DIR/systemd/$f" "$d/$f" 644 root:root || true
  done
  if [ -d /etc/ssh/sshd_config.d ]; then
    put_file "$INFRA_DIR/profile/sshd-agents-deny.conf" /etc/ssh/sshd_config.d/10-agents-deny.conf 644 root:root || true
  fi
  run systemctl daemon-reload
}

setup_golden() {
  step "7. Копия эталона $GOLDEN_DIR и рабочая папка $WORKDIR"
  local new="$GOLDEN_DIR.new"
  # копия принадлежит root: агент может её читать (шаблоны), но не менять
  if [ -d "$GOLDEN_DIR/infra" ] \
      && diff -rq --exclude=install.sh --exclude=build.sh "$INFRA_DIR" "$GOLDEN_DIR/infra" >/dev/null 2>&1; then
    note "без изменений: $GOLDEN_DIR"
  else
    run rm -rf "$new"
    run install -d -m 755 -o root -g root "$new"
    run cp -a "$INFRA_DIR" "$new/infra"
    run rm -f "$new/infra/install.sh" "$new/infra/build.sh"
    run chown -R root:root "$new"
    run chmod -R go-w "$new"
    if [ -e "$GOLDEN_DIR" ]; then
      run rm -rf "$GOLDEN_DIR.prev"
      run mv "$GOLDEN_DIR" "$GOLDEN_DIR.prev"
    fi
    run mv "$new" "$GOLDEN_DIR"
  fi

  agent_dir "$WORKDIR/source" 755
  local link="$WORKDIR/infra"
  if [ -L "$link" ] && [ "$(readlink "$link")" = "$GOLDEN_DIR/infra" ]; then
    note "ссылка уже есть: $link"
  elif [ -e "$link" ] || [ -L "$link" ]; then
    result FAIL "$link уже существует и не ссылка на $GOLDEN_DIR/infra, не трогаю"
  else
    run_as_agent ln -s "$GOLDEN_DIR/infra" "$link"
  fi
}

# Служба запускает claude в $AGENT_HOME (WorkingDirectory=/home/claude), а подтверждение доверия раньше
# просили только для $WORKDIR: после перезагрузки консольный claude снова спрашивал «доверять папке?».
# Записываем доверие для обеих папок; codex и gemini получают доверие к своим домашним папкам.
trust_agent_dirs() {
  step "7б. Доверие к рабочим папкам агентов"
  if [ "$DRY" -eq 1 ]; then
    note "(dry-run) записал бы доверие: $AGENT_HOME и $WORKDIR (claude), домашние папки codex и gemini"
    return
  fi
  local cj="$AGENT_HOME/.claude.json"
  if [ -f "$cj" ]; then
    as_agent python3 -I - "$cj" "$AGENT_HOME" "$WORKDIR" <<'PY' || warn "не удалось записать доверие в $cj"
import json, os, sys, tempfile
p, dirs = sys.argv[1], sys.argv[2:]
d = json.load(open(p))
pr = d.setdefault("projects", {})
ch = False
for x in dirs:
    e = pr.setdefault(x, {})
    if not e.get("hasTrustDialogAccepted"):
        e["hasTrustDialogAccepted"] = True
        ch = True
if ch:
    fd, t = tempfile.mkstemp(dir=os.path.dirname(p))
    with os.fdopen(fd, "w") as f:
        json.dump(d, f, indent=2)
    os.chmod(t, 0o600)
    os.replace(t, p)
    print("    доверие записано: " + ", ".join(dirs))
else:
    print("    claude уже доверяет: " + ", ".join(dirs))
PY
  else
    note "claude ещё не запускался ($cj нет): доверие запишет claude-agent-start при запуске службы"
  fi
  # Формат конфигов codex и gemini задан по их документации и на живом экземпляре не проверялся.
  if id codex >/dev/null 2>&1 && [ -d /home/codex ]; then
    local cc=/home/codex/.codex/config.toml
    install -d -m 700 -o codex -g codex /home/codex/.codex
    if ! grep -qF '[projects."/home/codex"]' "$cc" 2>/dev/null; then
      printf '\n[projects."/home/codex"]\ntrust_level = "trusted"\n' >>"$cc"
      chown codex:codex "$cc"; chmod 600 "$cc"
      note "codex: доверие к /home/codex записано"
    else
      note "codex: уже доверяет /home/codex"
    fi
  fi
  if id gemini >/dev/null 2>&1 && [ -d /home/gemini ]; then
    local gf=/home/gemini/.gemini/trustedFolders.json
    install -d -m 700 -o gemini -g gemini /home/gemini/.gemini
    python3 -I - "$gf" /home/gemini <<'PY' && chown gemini:gemini "$gf" && chmod 600 "$gf" || warn "gemini: не удалось записать $gf"
import json, os, sys
p, d = sys.argv[1], sys.argv[2]
try:
    j = json.load(open(p))
except Exception:
    j = {}
if j.get(d) != "TRUST_FOLDER":
    j[d] = "TRUST_FOLDER"
    json.dump(j, open(p, "w"), indent=2)
    print("    gemini: доверие к " + d + " записано")
else:
    print("    gemini: уже доверяет " + d)
PY
  fi
}

# Таймер сторожа живёт в пользовательском менеджере systemd агента (нужен linger).
# Любая неудача — только предупреждение: установка из-за сторожа не падает.
enable_watchdog() {
  local uid rt i
  run loginctl enable-linger "$AGENT_USER" || warn "linger для $AGENT_USER не включён"
  [ "$DRY" -eq 0 ] || return 0
  uid="$(id -u "$AGENT_USER")"; rt="/run/user/$uid"
  for i in 1 2 3 4 5 6 7 8 9 10; do [ -S "$rt/bus" ] && break; sleep 1; done
  if [ ! -S "$rt/bus" ]; then
    warn "пользовательский systemd агента не запущен; включите позже: sudo -u $AGENT_USER XDG_RUNTIME_DIR=$rt systemctl --user enable --now cc-watchdog.timer jarvis-check.timer"
    return 0
  fi
  if runuser -u "$AGENT_USER" -- env HOME="$AGENT_HOME" XDG_RUNTIME_DIR="$rt" DBUS_SESSION_BUS_ADDRESS="unix:path=$rt/bus" \
       sh -c 'systemctl --user daemon-reload && systemctl --user enable --now cc-watchdog.timer jarvis-check.timer'; then
    note "cc-watchdog.timer и jarvis-check.timer включены"
  else
    warn "не удалось включить таймеры сторожа; включите позже от имени $AGENT_USER: systemctl --user enable --now cc-watchdog.timer jarvis-check.timer"
  fi
}

enable_services() {
  step "8. Службы"
  run systemctl enable --now auditd
  run systemctl enable --now claude-audit-refresh.path
  run systemctl start claude-audit-refresh.service
  if [ -d /etc/ssh/sshd_config.d ] && command -v sshd >/dev/null 2>&1 && [ "$DRY" -eq 0 ]; then
    if sshd -t 2>/dev/null; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
    else
      warn "sshd -t сообщил об ошибке конфигурации; убираю 10-agents-deny.conf"
      run rm -f /etc/ssh/sshd_config.d/10-agents-deny.conf
    fi
  fi
  run systemctl enable --now claude-code-update.timer
  enable_watchdog
  run systemctl enable claude-agent.service
  if systemctl is-active -q claude-agent.service 2>/dev/null; then
    if [ "${UNITS_CHANGED:-0}" -eq 1 ]; then
      warn "служба уже работает; новые файлы вступят в силу после"
      warn "  sudo systemctl restart claude-agent.service   (оборвёт текущую сессию Claude)"
    else
      note "claude-agent.service уже работает"
    fi
  else
    run systemctl start claude-agent.service
  fi
}

self_check() {
  step "9. Самопроверка"
  if [ "$DRY" -eq 1 ]; then
    note "(dry-run) проверил бы: claude установлен, claude-agent active, таймер обновления включён,"
    note "эталон в $GOLDEN_DIR, source/ и infra в рабочей папке, subuid/subgid есть, аудит agents-exec включён"
    return
  fi
  local uid
  uid="$(id -u "$AGENT_USER")"

  if command -v claude >/dev/null; then
    result PASS "claude установлен: $(claude --version 2>/dev/null)"
  else
    result FAIL "claude не установлен"
  fi
  if systemctl is-active -q claude-agent.service; then
    result PASS "claude-agent.service active"
  else
    result FAIL "claude-agent.service: $(systemctl is-active claude-agent.service 2>/dev/null || true)"
  fi
  if systemctl is-enabled -q claude-code-update.timer 2>/dev/null; then
    result PASS "еженедельное обновление Claude Code включено"
  else
    result FAIL "claude-code-update.timer не включён"
  fi
  if [ -d "$WORKDIR/source" ] && [ "$(readlink "$WORKDIR/infra" 2>/dev/null)" = "$GOLDEN_DIR/infra" ] \
      && [ -d "$GOLDEN_DIR/infra/templates" ]; then
    result PASS "рабочая папка: есть source/, infra → $GOLDEN_DIR/infra"
  else
    result FAIL "в $WORKDIR нет source/ или ссылки infra на $GOLDEN_DIR/infra"
  fi
  if grep -q "^$AGENT_USER:" /etc/subuid && grep -q "^$AGENT_USER:" /etc/subgid; then
    result PASS "subuid/subgid для rootless podman есть"
  else
    result FAIL "нет записей $AGENT_USER в /etc/subuid или /etc/subgid"
  fi
  if ! systemctl is-active -q auditd; then
    result FAIL "auditd не активен"
  elif ! auditctl -l 2>/dev/null | grep -q 'agents-exec'; then
    result FAIL "правила аудита agents-exec не загружены (claude-audit-refresh)"
  else
    runuser -u "$AGENT_USER" -- /bin/true 2>/dev/null || true
    sleep 1
    if ausearch -k agents-exec -ts recent >/dev/null 2>&1; then
      result PASS "аудит запуска программ агентов включён (метка agents-exec)"
    else
      result FAIL "правила загружены, но событий agents-exec нет"
    fi
  fi
}

# Как этот экземпляр будет выглядеть у владельца: имена берутся из имени хоста.
show_instance() {
  local host
  host="$(uname -n | cut -d. -f1)"
  step "Как этот экземпляр будет выглядеть у вас"
  cat <<EOF
    Приложение Claude → Code → сессия:  claude-$host
    Имя хоста (этой VM):                $host
    Память после подключения:           memory/hosts/$host/
    tmux-сессия на VM:                  claude
    Рабочая папка агента:               $WORKDIR
    Служба:                             claude-agent.service (пользователь $AGENT_USER)

    Имя берётся из имени хоста. Своё имя задайте ДО подключения памяти:
      sudo hostnamectl set-hostname НОВОЕ_ИМЯ && sudo systemctl restart claude-agent.service
    (перезапуск службы оборвёт текущую сессию Claude)
EOF
}

manual_steps() {
  local bar='!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!'
  printf '\a\n%s\n' "$bar"
  cat <<EOF
!!  СДЕЛАЙТЕ РУКАМИ — установщик этого не делает.
!!  Под своим пользователем через sudo (или под root без sudo):
!!
!!  1. Войти в Claude:
!!       sudo -u $AGENT_USER tmux attach -t claude
!!     выбрать тему, войти в аккаунт по ссылке,
!!     доверие к папкам $AGENT_HOME и $WORKDIR записано установщиком; если Claude
!!     всё же спросит «доверять папке?» — ответить «Да» (запомнится).
!!     Выйти из tmux: Ctrl+B, затем D  (НЕ Ctrl+C и НЕ exit).
!!
!!  2. Перезагрузить:
!!       sudo reboot
!!
!!  3. После загрузки проверить:
!!       systemctl is-active claude-agent.service      → active
!!       sudo -u $AGENT_USER tmux attach -t claude          → шапка Claude Code, /rc active
!!     и что сессия claude-$(uname -n | cut -d. -f1) видна в приложении Claude, вкладка Code.
!!
!!  4. Подключить память (приватный репозиторий), можно попросить агента:
!!       sudo -u $AGENT_USER -i claude-connect-memory git@github.com:ВЛАДЕЛЕЦ/РЕПО.git
!!
!!  5. СЕТЬ: агенту видна вся ваша локальная сеть. Изолируйте эту VM
!!     на роутере (отдельная VLAN или правило «только интернет»).
EOF
  printf '%s\n' "$bar"
}

report() {
  step "Отчёт"
  if [ ${#RESULTS[@]} -eq 0 ]; then
    note "проверок не было"
  else
    printf '    %s\n' "${RESULTS[@]}"
  fi
  if [ "$DRY" -eq 1 ]; then
    printf '\nЭто был dry-run: система не менялась.\n'
  elif [ "$FAILS" -eq 0 ]; then
    printf '\nГотово, все проверки прошли.\n'
  else
    printf '\nНе прошло проверок: %d. Подробности выше.\n' "$FAILS"
  fi
  show_instance
  manual_steps
  [ "$DRY" -eq 1 ] || [ "$FAILS" -eq 0 ] || exit 1
}

[ "$DRY" -eq 1 ] && printf 'Режим dry-run: команды только печатаются, система не меняется.\n'
check_system
create_user
check_source_trust
install_packages
install_claude_code
install_rules
install_exchange
install_systemd
setup_golden
trust_agent_dirs
enable_services
self_check
report

# Ниже встроенные файлы infra/, не редактировать: собирает infra/build.sh
exit 0
__INFRA_PAYLOAD__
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
foaf4Wf4GX6Gn+Fn+KHP/wU1S3ryALgBAA==
