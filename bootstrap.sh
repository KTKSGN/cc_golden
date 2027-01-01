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
H4sIAAAAAAACA+29e3dT150wPH/rU+wKU0ugI8nGQEeOmDrgBFpuyzbpZAi1hHRsq5YlVxcuBbq4
lCR9SUOTaadZnSZpOl3TZ62u513CQUHYxqyV9wvIX2E+yfu77X32PjoyNKXQmbFnGuxz2Wdffvdr
OvMPf/OfLPwcPniQ/oWf8L8Rvx/KToz/gzr4Dy/hp91sFRtK/cP/0p905ujJqXPHptMr5b/p+R+a
mBhy/hNjh7OHQ+d/+MABOP/s7vn/zX/2qP7n2zf7nf5av9ff6HfU0WqxXfbV0Tr8J9Hv9h/C9Sfb
9/qP1fbP4LHH/Q0F1za276v+2vatfnf7rupv9jvb7+Nzqt9T8NCX8N6T7dv9rf4aPIXDwitdeOmD
7Xf7nWQs1v+jHuopfBxepCc24Jmv+r3t26pRr7dorEd0o7P90fbt7Vv0zdBo3f5mWs8ZhuniZLZg
lC6MggPQpYdwaQMv4gy7ML0tfAzneB/G/SCt+v8XZ6vMcm/Bn2v4wMDSnwableOBn9LgT3DePCt8
B3bF4JXer7dO0Yyewvv4zjpNbvt2Otb/jD+3/R5+ZWCN23fwpS1v++b2HZjZrf56v5eOxfZYR9eh
kb+kv3AmsMuxmKf6f9i+p+jig/4WfKMD33h/+wMFI3Tk+3IAfPq4NT34ewuHNIvnFcK6HvENvU5V
KNG+F1IKxu/2H6lmu1xPm8OD2b6HB4eni0f3iBbegyV8oGh9m3TyeOE2ThKPAP+NAgq4qQigcB7r
eFQDm5TGBX8K78FtWMdDHIhO/ykcB679MUMQrwbmhicGUzGwJg/D8mGPe7Rv8Mb7tCP8qDn9Ts56
vEuzRKjH08M98Gww6XdSdDTbd+DTMBdVwEdg0wrlemnZb+Bv1StlulBpLuO/y5dWCgIrWwRjD+go
uin+KkyPxiecW2OYAaiig9tA2ICN+Bim/lFKwQkgYNMGd/sPYA5dQS8YC0HiIa9nCNh9Sc/AqcPX
N3FCuLebBBv4Il0KiAHt8hqCJ3z4Fs0eEOwWgRmcM+KqmRGM84Tf7uJntz9EROB54woRH7b0/ceC
jz0+vh7A8B1DDxSAYKVVlr1ShWK7Us4LYKYRIAYhABfaY9THDQU42SCQ6TH5gk16iAdO8/kVrQ5B
niaBFI2WpgGB9oBBaA0O6Q7tdE/9181fufCKj1T9ZlOt1ssrxRrM7GMELHj8DgwC80H0ALzFNSa+
/9appAAYDAngD5MU8B5cDULHFvxxG2EWCTKiJx5YF+8FNOE9PgVczV0EcRwDpvHvSIpwCkS47mx/
KIPg3gyQbgN/6zIoQvVj2jYgJ93tjxSRqNsEivrYYI9kMTBVgtufB7NnwoH7uX2fSPdjg4MwoQfb
94TS/cqFA6Ju/0FAuKGhK4Uw0CVAd0hNj0+OaEpPLVYA9BfqjZKvVtvNJXwJ1vCAjmDdHAHRLFzc
V4gGPT2n9/A7TDf1WmDb+5u822FYHQACwohbOGMFqwV4IbDbEtgVJnATzvuhOauoM1gjeOyvw17/
HJGKSfwjHArRBndAcOke02wgOvQ1oP407F01dfYEcPd1OifghGqq1lpq1FcrJVzsm5XW8fZFj3YS
Z/aIeBtvYDeapafk4AkstogIdJjVrRNEIt4kiquw9bXVlZRaraymVPvSFfzzCu3vxvaHeNq0jbTx
X/JWE5smEos8/eb2vWRKk8V1fEmDNTx76uhZj2D3puwjiR8iRDABfkTzQvilxTzVMkoPYbBHMgu+
SHwZHnyFB8gUtEeo5iwTkQmnK68I/VRf/7n/Sy134XH3WBDi272vNwDTfysD9ej0kVrcJtzHd+4p
Gj3MOgM8ume4hIqECyYCa8xU1oiA3CMg/IIWepOvAMxZjCqlzOKQY1izSSk5SBiYWZ+ivd6ki50k
f8zQWxLUCAbCBLCD0IS0+xssqRexJMPuDJBu34Wt/TUBRc85bHjhXRFl6C5QKpqe3g367ntIQVJG
jkAZQSSKnsMqad7wNkuJsN6UoUosfqDMSzILyXlExT6k/f9cSOJDlvoANJGXE9UDatDlX1nk6xIR
fqyI/f1s+2fMHO05C2RF7by91ZOybt5X4S1M25Gu3hX07TKCMV99qph/bRFl/bnB6iGC3p+IL+KQ
0eBIolKHwGAddvIuPL5OlIMlNdZV6MzCZCOnSGTpkDS+ocXRLZYXCWBI7dgQdNlUhTSLGxkU3dIr
pdX0j5r1WkF/leHIpjkI3/guz1Zz6ieaVOHJEIdFoQgwpge70QNhu92o4hcuL/ot/LdWwv82m0v4
z+tTs9Pz52ZO4u9+rXix6k9Vq2cb9R/5pdap0uqs37jkN5qFlMwDJQj6Lkq6gFVrROPuqXO1SgkU
v2TKkAeH8t2m9ToKxWOiU3hUm3pDI4TiMHPAQyS2vgPNIlqxJbz7PsHZFs6Y6B5B2vtDgYSUTCQ+
xNpdhTQxtejXWqpVr1eToQ2n1aC8YjQakZG7Ngg74gmfpBDN7V+wtM3DbRE6sSJKCyLBkqe9hlSE
7gW7uX0nx4yEqH5KCTYhVr4n4EyEi0UvXHXPwV3mueu0gyjZ/U7vJYlycNwPSJUJVknSHk9p+yN4
Av60AZO0Nq1rkEhDMndOFZaKleV2gbDXnrDZGYYtotZ3A+mTNVetNVmaAoEfEoTeJAB0vVYDAOfB
aTECi10eGB6pg+BWyBQWEMwLQkOEBIqqibLbXdHI13Fn8YMpUoPoEISlMGj0eKthAz4Qmvl7PHt4
EGHpNuuet0KQ1Bkkm7ypALZCPlPWrJNkK2CUAi6f0io43BW6QhK3DQw4nnB3Af7HqDUQSIpi3Y1U
2gjy6BDXCRjpU480u9OfJjFwYFkiMiFOy1Os5Bm8JCk9TKj6G7htaDICie5Nf6VSqxBwOpIckV60
BmjgCDA9UkZC4TXg0VpP2EHOipCiGDgYK6OEKZH8UAN4goCCH96KkJXRQkTASEIIKxV3HYll0pJl
tG2ALTpMJie/CR8l6eOpCOlP+TUzNNNY0d7TvPuMNVtsxXIOif6QHSIYt9bDSqFZDG4fIHlmqb7i
Z/wrpaVibdHPzJw7OT07P3fm+9On56ePnjl95tTb6ZWyRj8SpzZoSBKoLAbaNYKHFpbFqKcPDs8l
bET7EHb8E8YWvVqyQaQcSFgTQsVaOZEAlvhBIWMxHeGdNULQLzaJ0Rrs6TBOjqFkrE0lGi5o4Pfo
AJ8gusJL90EX/Ii+0WVueJOMSIy4vPuoOxH0i+RFa2Ib2kMhjHdQ0LHISH8zZ3OQQQEygGY0jIKY
/zQY9mtji9XfJ3TiOaS0UGHzaxIpDG8btA7I6WkOzraZu4yNDw0h+pK3hI2IX+kTXlc0zXWhecai
l1YzaB9B0mTTz0HlqjtUitaf39DmW6a1k4pwgs0vaCKViX9FKuMmflHQRZv8jAV0wN6Hl+nYXINI
FK0KzDyI82QlZL2xE0XJEmSh2SBqioSf19IVu4XYly35M8VmZbapo4X6vqK3H8ie0drWCKMINAly
ukoLStu3kxZKodWWTTQ7n3nv2RR20hDSJ8x4DI2EAZBGkskhxJ5g6WGoMMZlLb1r4Owanm/YFw4N
B0N4gojDtBCVt7vE7s3kEIkCKm+oSX8jZW5o2WlDsZ7Q/zIwjwacdgNt/T3m/Ns3UQZlWzSg/4bK
EL8Qm0SPL/BENxjX+BJbbMX8m7RP6B4bxiyVUlMKsSoY0Yj8A081tdwU5wCtlUVwkVcE7gQwEL+Q
RT8MyA6JIrmBYXC33/04rEES9ecbfL637Eu8kSJ6w9LSYmYGqiSK65YobuRfoQMGEkVzwxUJrkUI
LSlZK6IZs1i8hIaCByR23tSDOHRBdIjPHH0xYnykBaQOfByiK0anI0H8Fltl8NbP6Dg7ilgAsQ81
46/UW+gXq7Ua9WrOAFGYPTnSV8Cu1owqc5NJus3JusLwSVAjZw78syYmZ0Nw/1LOF1iMHzApQM0j
2OMvWdIxx4LffcT6fkgHn1Qy5ENUEVAbBdDSwr8GXAPRpHv8gda0yb5DNvz+P+wL0HZ3W1fYZAV5
Q2jDZqQPg9DpIQPXGv2HTmYTZZdAbL5H9NbSk5B8Wl6LQQ9lShnCtE7zEGkcxSY0bOqFhvxvHooN
ZljLMuQ4QgKBTMhd8Cn8M1GYBEXm298uJI2OKJ5GHNoLGSo3JwNRqiMiLylPIJdsKmIyJMKpQqFA
eLBJ58GfAqqA4jTqiInCxSKbDRr1dstv1JsFpFJr9hCGQRCYoL/kfWI88Kf4RXpMD9jWK5rreqQI
Y/kM2DELUgwLn4SEsAScHFopU4Zh0/kxpFjA4zAsG3b5HG1pgsj4OnH2m9pvyRqWMRzwFpKVehPB
0rhVf490kqUEvW2xwBkUpa0wYyJlk4+8u/1zIIwM1x0SIMRhoL2ogQ6vn+BlkDpJExRPgvV0moXK
TcLeDpvTuiEhivd9i2gR4YqFWlskbVoSpfYZbxL6sqTLG73FTh12gpKbcUtM0rAf94EGPNEuQfI/
acMjXkppRWwtcE+Kgw0tP4ZMvR+4bugcUGnpyJO41C8IEW9aviIyW32gAw9uGRr4hPfBfJWJClOy
B8LFHhoD9yYB8EdoCMDBHhpjntZON7X1C6V//ltjsNAc0de2YJYfGSLOAjKCEWsNNEHxKRLwP6RX
A1sI02A6vifGpWy5agFpfwEDvkuT2yCyRpbhwJiCovkj4vtPjNFTtBOWdoNLREceagsQb+g6+1c2
aKUd2Zjhtuwnsr8kJRFR9oxAqLdLAIeFvQ+04Q8NeGskNPCXRV4m/pAydkPhXXgom2LNITJ/T05W
nPAkySOKEOVmc+AdPTsE7Z4TpsGGuzCxDNhVN+cQ6J8ZJH0csNwNQm08iJ7goDBgtpc/FUrUYdum
tn47nPqJFvxwFx4gjeWjETM1kpn3NJ4ZWoqCCO4T2qIMIVt3fBnrYv8W6xyrG7BlfBasp3gEMbdp
Iw2edJKTjj/rF9o4pT3PEqeyKaEYLE98QvbCD4f6ho2qJogvEgXuO+r0X2i/frAPPe0P0wDBGicD
LAO3jOUatgi1LPMkyr2PdVyMnM1DkqNt8UDo+JYR2/SaBwINemKEB5hLmTgiURJI5/tAMdjqGKX3
tIHlCYtaOVxYYQXkxsbVTAEOhsiWKizVm60mOgtY5u1pfSLSd0720Q1ydrC12eI0HPYjRk4yLjj7
mtT+qw1Xo6XdpcNdD7baDEkxEyiCPNREjkHGMbeL6xu3gOTVLeYZaEOG93/DKjGdwEZgJdaYoGNp
tOGY92HoMthKI8PL5LckCALWxZKisAPBOWN1+Yosv09Y66OvkO8JjasWTKCqoaGXhUUkul2Qk+Tw
+MReI08/xnEdyXzvzLmZ01Mn0QI26awOrfpEvVibLcycO/36mTPf916j9YG0eATfSeaiVM9A1LVi
lPjygKOO1azgjU/7v1aCrgjQG/a90OXAWHNbmF6Pgdz4G0WC3WA3R1pLuptkgmLyemf7fUf8jzDx
sfSpVQ04UPIGpcMu4ecyhA4aixygZsOKc94ItXe0RsUQt6mFBpjDL3WUTwhIDF2V+ECjo//eMqIR
Z9OoynqUNgneF8+mSEYguH6EQ6VsqydpuENCGek7YfdWAgRmiyOuM7EJpGPmgfe+3kiq//r570NR
WtoWy5SVwx3/3cjzYnQJOZL10EPUFlwcKyG3xWj2qyEWq1zo1HTkzF0xUm8ynkokIDG6TeG6JO90
mLAIcifmTs7qGC021hLw/swN3dkkCyAhOUZ8bGip9LnCHbthessSgG28l7DWSMczLP5uivgCYwtF
3shqO8kgHs1xkDI8vU+mmpuudvBQ2JDoqcSuHqujU6lAJ0N1aKnYKPu1Sm0RJwxC4zoZ/kkXhpkZ
2w7HAQ1AXVJo/kOA1a/0douRlN2YN4U7BPcM1PQkNIL4FdkHSA4RYeGRCeCR0LObJJoac6kJWYsI
mTOxb1us5FgBM3i2RE/ITmTZRZ7S4MzkyIEnoiLvExvbAm5H1IcgbcMGhO17Ob3XvYBV9sgwG8CJ
64lBp/pH2l4zqbkIQuaXwsI0fqCcEawasY327bZEW7wrpuE19rXrUD0d+7kD3LHsM6PDWS2Pg4g9
X9ghCNpewcbzIDTGBB8wBPDGSsTyYNiCFWxtBVRbFpacE/lAElGmtbKa4ZAJr1lqVFZRGlL7VXOp
OH7wUCpC8XCdjWSsCwxzFE6rGu2a54ypXtOmlCMoe4mKsS7GIdL8M7T2/UriatiBvn0XJGGALbhe
qNWX2quFJIHNf+wYzGy5hfGAg1CyDuFNj8ypHSvgqStkNAiH6rK9doOjDzGWMjLEGPd3Us3OHhfT
Em5GEGi9JTK3WFCiXKuB1ZSPTOnIBCuUksDlN84wliTLktQdOvwNY5f+cMAQsWUHWgnn+VSsJRLt
2RWPFllib2lR5OuNDJmUeU49dHM9R8icWQV74+X0iYg/cmInBH8jnVXMmnshHx1GJoQC5IhcWd8g
Y8Mjl0JE0Fqj7AJmeRKzjABMsJg2Ma1AibXsbezD70kgmbZS/U5nXUj4P4FMhDO134thioEYQ3hc
Yaii9D22UjjEghoRN5waMnpKDXJVCe5zaIXlxAtheFLM+4H1E9SkjN8qaTKBQUkkhaPwjPF2OuoS
WSDH0oVpxpaJc2dq17VU20C2e5+A8jPEAiuXQ4fm/EJUCjuYfzJytezzJtPCAB9j6m2s2EN3gSYS
Fa/NVPhJ4Pokh+L2hzTOYzGHMVgCaHx32MZp2ybLse8xHTOKoHb4S+g8gIyJzQqnkNzmGbkvpEOc
NcXbxwa9JybzZVNziCCvA2nLYqW11L6ItMVxrxIdzJnbldpCo4h2a/mbKZJ1oVlvN0owF6RfBXo6
MxChwAIxzL6+2tLbtFivgvwk4+dsNmEvgpy5ocyOQFok8v5UDBQsKW+Ixn7HxESR1MJWdsC0pGxa
dAIUxw8hzg5QVspJMPEKIG0hYd1i+UuJDfkW02TtjOhFYEkqzPPvq8JF+HKz1SiupptLBeR8Ad0X
96wcqMaCjq3kRYomjok9p5M7HmshySj+KUcXS7FpmXkUOuc4lmaLtKTPnQjwjkigrquHvlEwiFCr
+aWWJyCjoTU4Kk2C9HJnpqeOncL0rUJqMAJUU5OnQXBtYE5ynNoctaVdlN2B3DlMChtg0ZPaZOYg
KNkThlokCkRi7pA8GRiZQgSPJOACY4nGjCGhz4P2PTgDzgzQlis9ta6IrpGBuDq5TtNTTRDcSCWh
cD3SnobHgQgFvM2cXht7SGUld7TkwyF96QbG9SBnTInNl5xkZf+SybIKu9/X+bp2zG5ZsZMuhkRA
HNOdi+1KtUw4hFERhZVipVawwwec/AD2k0QyMkvSPduuVtWM/+O232zlBuaBjMXhX5IeFOR74TqZ
4VNozJqZ1VPWtYmfdMOZdvhHKBadN4ycRjQ12PrQbKxZk3geoWAYL95AAOOQzLoo/UTw0FJT1kOi
B2U0kQSgdZX3xRZk0j+B12mnhyXkmsghN9OEaT6bu9jGo6WozejMTS3r2umobPB7LD7tsKXuCUcj
abLzPvKRwG5vJF6TG/UFCbG3RFYYIKuRoQ/i4Q8oJ4c/SDLZ8MAHExETBIwgveEM3JSTlUJBaUkO
fAzm98QKRtXf1kTaomcFshMa1moeKWLwdrrpNy5VgNEbT4ub4qPjukzir+CWQXTxBj4e2FNHsfxp
Jl2tl4rVzMVKLWN/38Oc8VbBBAFYm62MZ5vABX0AHKqlj9D2PiNlAX2TfQb3OfbOQGBglR4gYprt
PBXrkDiGNRFzja+P3fAIoruO9rqmnsvOndKkjgxbIte8T3vwh2D1JBhqBkO6PEgwntaxODmZNE7h
VWinCUIe1nh6lhJl2eYlMZtOWTvjKGAvSB1zDPESqtKVtF8nUL4nYXmbnEvDFjolcT/a0RDsWwpD
nKwEkFCIDIWc84dJkbpt+2jJKhuVSOYKg3c042j5K6vVYstvZuCfmlda8kvLuP+BmzIIIyDr6dFG
vXa04cMrMmxgrAUu96MioErTo7EuFkvL9YWFgkqMKcopkCyd26RH9Wib/7/fjKeCbI8NdqDdIrMa
+pQA0v4YDqwIwhjfE88P/lGCaWmafZPjIfpPJiMyFsR890RwkKxdHNtgRaCYsJBBfc/KCvpjcH5B
cOe7TH4wFZ6Net0wTiSsWIKvkMIv+/6q30ixpEHRBaLoOv5/myqzAxB9bl9yxIRxcoliviVkWcff
9cLpG6IYFVabBZGn7ur9kFS6IJWrAOTILzYK2sMX+KxExnoaslAwqQlyaShk0rigHP0Ojhw3hBVi
4z+RjdYhKZvJgGmR93+o92hSn6xkkwSswIm+43O2PXHw3IcDpI78i1+w4sgW8hCz07GQaxKezSnN
bCNx6iMgfuu94nA8EzpxS6fgOVDiBEdwegZL/D2OndMhD0dPnqDcenHdiznKFhMpBoaHsWyj1tof
SuztYHKaddrBkrvp2F9R/4U4WjPzd1X/5/CB8QO79X9eTv0fOf+a37pcbyyjorxQWfQa/qWKf9lv
vIi6QDvX/xkD2Bhzz39sYuLAgd36Py/jx/O8WK244ufUEACIlX12qFTqtRynxlHguevi2mK/VODb
0/HIIjLS9Y4VtJw4VVlu1Ocqy2qGYlDPzKbU0UqzVFcnzswmc0N8wBSKM8QlScImirT3pUyDZfPr
kTFJhmLZYN0N3kVW90SHXlsaOhkw/mCrw1aaUDqGWaTNHOhIxXJKvdnwV+G/1frFlHq92FyKrYAC
VM0pTmmM4Va/9i0P/aLCid9jn0JOFRcWiiCfrWT8S37jamupUlv0LAuuujSeHk8fSKln4mpKnTox
N6lEl39Kkl0gpW0pzzsC2i6WBQqlL3YDjdNNB5BIGvFaWFFSViy4DQomNPcRCUsdUTLfl1orJvmb
kwyHyxgcBj5873ORAiIxU2PtSg21JdgFXVKc8N0j0Z2WxGGVHfr1tslVdoLKYmNk1rMTpTj9nuIX
oyO5dApkENVHmtC7Okd3wDiUjo3riBCKY70p/nKt/uSsohUwKB/NvZR66+TU6ZQTQJNiD89NOIeb
ZF6Hp6aOnswsVBr+5WK1mnIz1CSdg8LqjIqTuNS6mmk2lzKXK7WL9SuZ4moFpMCpqalMdIUoxLrZ
06fOptTpubMpEwOcjh0gGW4wxV6A8QMTET2IjRJIw8FUItRa6rwNiCkTQMAQLFFPO0i16dgEzWzL
GEceD4SvWACszaC2m2vTCV21YwpNCPpkEGbfY/uUNg2bXHMOkGSDBaHhho7wtSw+sFGgUT0KCCCm
4DYqrUqpWM05BaEk1Muk/W9awXbi75TE/Ui/7iSdolptX6xWSpnVRuUSqJopJQHrxqVI+GwZFvDF
ll8FWmXlv4egymTgDtZe2SFhTaIzbRJKNnOpDECFLZxqbIP0PtHwq3Wk2X6j2PSJAjzQ2UkWDHHi
OCNbasBLHoF9zEHYeC1eua2QHoqPOLgY1H4i/dEqPMDReVT66XhlcSnnsDRRaihLi73iIbrcRQxP
Kcrx8FaKwJpWG/5C5YpXrTRbwEvK5YbfbNJfk7axu2vnR3M6oK6qghT1oS6XpE6cnTT+jMBEKrYT
4xcTBXGHoC2245zyy5X2Sk4/btMMTaQDY9lHQQIhQ8G6AfNgz07WL+eC+NqOZcASxz77OiThcp0g
X995l+kvh0rojMZYZE5yTjxu5MvABJCzU7OzKqN+MDVz+sTpN+G310+eOfr9NP/D6imVO+JYLkFZ
gyRDoJhjAQboYRS8TJpP47cQcpDP8P5O8ux0vqBQM6saIcbyMYx3DX3ToZ3h+i05x96bsQxPndSO
lFYlhsbVRUWDAjydOJsk67IuNeFEfht5jBJQjTEkF9jVw4GzYoIcuNnTReG6kjt7P1RpkYtkDnrH
dLVFWZcuKsgVEft/ejFV+AKvqe1wGh6nOaQIn0kMtMqydCw/1GOrchd5sE1gv1WQwc7/7WL+b2pY
cbiNHSrMPUf5N+95A4ZPnHXMhKZ2E+Muvxjt7ZSPbAWGFwlO0tVUUoPajpur940M14auDM0mdUsX
2NUKnDh32/0QBNEMC8E0oYe9cDjmywjB1B6TlxYaKZs9PEJ5mKrJR+qGJr+KCOSdgol/HancEABI
NMKGyAlRRFVi1pHf3R0eUeyEHT9HmLIdgRyQGp3ceJsT2wKNC3eaBBU3tMbIUUZ2NTmcjqry9Z9N
STbKH/wyCG9j70va5G1GPhARr2UXAkmAvFsDMt1cql9OhrN+Ra9iTzIKXR3t1LMs7QifdhmaQRW7
Z8eFhBlLTtsmIrShxymL76ciXCvG4TnUQmzsf81KFT2bC8VKtd3wvaV2rfVirH/Psv9lD46PZ8P2
v+zh3frfL9n+FwkAIevfJ6Rm3GaP4V1dcfEBB8qvaXaJtpmnkhvDuaVdO+rWZHYZf5opyPVIrAJG
zYvWSI2Dkm1XTwIVP+SLdz/2hOqRsX2C0jR17swDXW7k79DWNwwv/wJLX49ODS1wkedmJPEnUZVV
dtiSSVq5lnyQfC3SrixWWqpaXwwKwplQIR18/ie7IhcRdbKnfW5FSpaKrdISJ3kKyb4pImVX19sd
KOiFRWqsM+9oYqsNkV1hhaqGkVRBuUJJUma+xJ5G0ohEqhlwMbJd7gsRIUhQFOOWyxiNMjs4RCoI
7eAIfqHcmDyK0QZOyPqGKWOLcQ4bwNPIhvaZY9FeKFar6ODPhdBI63ERAfvEf29pQ5QuR9i1ih89
1nCCtSrSdCaJRFLlj6jzF5IYeHv9umo12lgDvjB+JFP2L2Vwbyf5Im51c8mvVqmgJAa8P5KiKmwX
kfp7HFr/lVE4dfAB4mhQsk/sb1zpmk11nwdEQFdafY9j2HPKUIcgwIn3P6Vjn1DMafhY9/hyyqnp
bFzhmrAUm1drpUmzGlOGCfar0PRbyqMa+EE9KcuqboWlPnTt4gwEDrRKMYrHqASkYwc5XYzoWJhQ
GcjiiBQ6yDs6I9gMSkBMtYS4EJ+RrVOO7pLCKga/mjTAapkS3NelqM+X9IEOK0Kckrslegvbc7SZ
8o/iAu+ICB/YTmP932kDvEroueRsA4IOHBswc5oQkgckQG9ySH4Q2aVzuJE+aaNvL1TG8oNdrX5X
q/9vrNV/qtmfU/xAkxl2n+R28l1EVI82PifvL88G3SkTdDKirolbUChQNv+KQJbdn28Y/4HBrX93
/b8Oje32/3qJ589RzcVWq1haeunnf/DwgYmQ/o8/u/r/S+n/9a1Mu9kgIPBrlxQWhovtCedXkchk
SkZFNMmSqhCRWc9b2qZLcZ+h1Fqx7Oo01LdO5VRJUglKdknbRS4qneBoZmbLdt0O22SaTOMKPrXr
xXAZsQ0SEIMqONasHhshY4OTkoh960QkN4Oh65RAGExES2lBOkFLyPDck7pQuWQJo4QgQp5uMTM4
FK3kM64w6p5Eykqp0TXjQhG2H+bU0Vaj6h0DCfuObGsQUMvlsoyeKFbiLetbIlma0oQ02EUnAKOM
E5x6c/r03PzU3NzU0ePzx2bezo9Fx7u7xVi4E8OTdIwVqHYdm8L4aOYge1Q+PnJtLOfdiMdKxaav
4iN4Ma4qtZiSpSRVu+k3pNXTpGrWS8v5eFxNTqqhP3ucdE1lp3SoRGulfUWqhG1J15qhmnMSZ4GH
e10fLs1FZqknk2k2LmWKlQyOnKFbabyBc4T3GZSTOCtOXyFXyfukCZbqDd8Utjfz1ZYap1YWbmPO
2l+dWoNhHRR47pS36UWYp2O4NZUFdR52+Vr4MHNe9kZc5UFCvQBK/ZJfU35pqa7idoUHXknOKZ3J
NWKGYKi84TVb7YuwW/6VSktlJ9VChaZSKrZU5lKxkalWLmasJzNAqVvtJnXXUI6xAadEr/pX/BIn
nP2o3m7UitVSq6q8tv095dXUgazyFvgU9iX1gpyaya4Vx2aPAjXX7eO/zuPH1ZFvj8tyxnF4v1ks
xQQy3J09Nzs9k/NG8B6AOOZRwyOJRb+FoLhabDYvl+E08HZcXVelNqBIOQeTPpSMx2LF5jzNKJFU
1/TBJSplWGgtiWelX9QnFh/5Lu5yFfCI9gY2RD/CtxYqk+pGrLUSDOjhWwysehT9VUWI4s2aB6zh
3WfswWPPDWBwKIMgRtiTGtqKEB7A9aQs5IVL13B+OW8IDsO+6y+NJa2KhTatp8/+E69mqQgA5Deb
FYA+r8W3cIjzhjjlNZG9oL79bRl6PGksNTYPxHrKdBbNq82Wv4JgSjllDk1KWVWWWE8cz8IwABHX
nz06zbnmXw7mDADS5Gkrr6RGEOgmrU52NuHrqEOHspOhqvVs4uUJBnt3IMmfEuywd4bxOgZoHQuA
6trcqXP/jIQ9TFA+xgSdO2wGtIsA4OiTLmfqSfjmByrBTEmVkypccJEeSts4ySQG5/ItGDV8oPoU
XTMmA6QAb/iYzX0Dsl9Yp1AKupLqqrCh9j42UbzjHD3Pm0Z+JpjQUwv1hpoH9qhGEk3/xwAoyUkF
7w0uU2ZlrRKB9WLDLy4D36r6/qoaw1drPoxLFBnGGIQjvRkASXECJTxwg/6lpZV6GWHIEAn7e2Iz
5qGb1JrIK5ZK2B3RK0ZNMHjBbHNQa6UTgbIg8ViFGJVVTYcM6P2tpGwwLHAYvUNeMl9aKecTYYIX
gLrsQlLIX+iVqOf0B3em2MTHAFf0gOe/e+FG3PpIBB0PPwsfen79r1TyLqNtv1xffPn6/6GJbDj/
I3t4fGJX/3t1+p8FDznlJEd2dYkL7XfApDSH+TgNpBEPkiEXom5ZEjxHas7nVsHXda3YWGXcc2rJ
B9J30QfxMKE9SNQal2QB00/LnlhQm9XlKfaE3Q5eToIiB748EFN8J2lM61z1IIXT7gTxGaxBsNVf
eiCwxNGTuEqrwiw5B6l7CK0SC45NN0vFVZ/t2zyik9Z9auqf56eOzp04c3qWHWE6CfKxEwO65vSu
ZPcn1wsPHC1q6uT0zBzryb8hU+8d9j0EtUFNsXIqFiDBKQ+oZjYHgOH2axjhKCnqJor5EfimfVre
kcHQFLz20N0QvLb9C91RSkdTpTgV9CM7M98229MiPhkuu1ugrM57Xrlx1Wu0axeAZSbsYVBcPHp0
/gfH5o+eOf1GzvtpJs3ZNTZtzOhf6N6NJOuu7Ri+giK+PcDI8TOnpp9jkHhsdm5qbhpe5xe44gCq
Or79Vjw2NzXz5vRcPs78MZdNZ4HKw7snp+dn82PfyYJ0c+IY/XEIfz965szJY2d+cNrctOAnfyB2
fHpqZu716SkYcIQmkDHnBcN+f/rtfJzhEeb3/RNn58+CxD49czo/eqyurtbbcPTUQ+/6O4mrmdo7
yetT1Wr9MjCvSvP6234zpYq18mjsPKpZ8RHckDgLxWn9ZwwOIg+zIp2AFH1kg+Z85HF8aCy2slyu
NJS3qmSqMMGTZ940Ezf7WYVtmlS1+uX8SKKM6fD79zaTMbhKeg0Fci2o0b1Ntbf5Tm0UWTA9Nbp/
7xtq79xoEtnoPpALjsC/8IE46S2yBrNfODOQR67B4tvA3O07kxj1oOKgELZs8Lcrw1na7o3Y0kWY
KJ40SlF733bGAlEBRCm4n4D1KE8tXUwmteQAN0DwqrZ4P/DIA8mhscLz5a0pljBwpxk3FwjxXZU7
FqXdoJxO8LZ3b27fjQHx7RqvVERbHMBzeIDztokGEsnX2QOYISySplCuNFerxaveCkwDlogHTjPh
oeJqdM+1y5VauX55Hpd1qdK6emM0PDGSD7PJ2I/bFb8V7B68EGwf3dMbyChjS156Y8heFMTecTDq
R9yRE51jobpoSbt+P/dnoLYz1WITJ4JGDX0IeGmejyY+bAHnlZk8Pp5MynwDtBYUESWrFvqGOfkh
42uNBvZhEc1rFnWIW4rNeRuaGHg0/LMoHsYhFcgNI7UwnxoBumIV1tE1qXsmVYtKfb0nHSzQtrwO
6DgAvAx7f+j/vv/r/sf9z/r/2v9l1NciPkQo7SimrWKlOt+6YoAQSF4L46xWi7VBCHT2koKdlHdJ
jf7wnea+kVG4goMp7xDtbkBukNLoz8TNez9W3jSuzCKucbPtvEIHa3LaVM5NOXQTrp26KqnESGL4
NHiyY9q8VBrzvpNNJg1y4u7QNCxC5kg/PJ+Ra4CqN7ZvpSxUscQeuE/oBk9MWnOH43rmzMbxt4Ya
RVI9en3Umud4NpuMawgGFuHaJ2nSwkZyBiZwvmh5ZBBcU/pMHVJIEND0a2Vv2b/adM8+jm/GYwL1
gJk2ZNoYzeZIQl+1X40B5h4ZwMqYJp96bqFpce9bKXKP4lIwWsZGVdgGVtnHY8WFlt944VBM7AZH
Zi01OCVnty3RbBzrSJlzNqESVtM09F7APqIq+6yXB96b5KCIpxwXNAhFMtXnBKHnVpL/x/t/B4tb
vUT9f+LA4cMh/X98/MDhXf3/1en/s2RkBAQPV38TETGlGn6zvVKpLdJDVK6qBdeKVQVKDbYaLyKh
Q93saLFa9cvq4lUVVcFNVWrNStknERKfPoeSX04NwiPqbjX/8gVbh4PnlaLL7N7jB4tqASa35EwE
P9Pyi2VVXzAzl7dlMKXqtepV5tq0plJ9ZQWUGPgdON/lertaxhrjEd5KGCd6kxTH1deBBK/6DfXW
qZRq1uEmzAr26a1TTZB4FxbgTqVGXyyurorrU5Y/kmiztb5mfEBpkMfGgOpj+QdQikRrjMMc5hrF
mlRTV9XKJdxZhUost6Zf5Vbwzcxr8qa6XGktqQzsBsjcJT4g70gMnwvGHXx95Jq8n8m8k8mgezYG
25/PkqYGMkO9oYqNRfw2O3/K6JcTDy7cEAeunFoS7cr5MXbEWWeRZL1PXzcuunZtGfhuDb/QXgHI
APpPY4a8biDfod+NTNiwMaf9ywicLbM/vHQ41aoPbJvOB42oSvSOdPg44bFLfhNG8ldWW1cVORHl
iJvwtqI4fgY+OmHYUFi/h9U5WpVa21crRQCsSmkZQBNfTscA5PNxI8HAJoAU7v9YZVmiP48m9viI
HIUtjV9eqlR9deKN2TziWll5DbUge0w+Ci1ZjsZbV0Fzz8XJOIyMcSFu+SoAU3ACIwnAdp8gDB9Q
5FitJuPyDLkE2LeAXgDcTvWaei1RFcFIzy+zj1+05YokydZkCRdzvuc1aFdpV3BXtUk8po3vlbJo
NPDa/nwCXwBE9eVWMuYIfLhdtsfQiAGweFReLZs5+4YtkR9xpd1kLEdoRiq2gAWgG0110V9A17t1
pGk1t0RkqoWErAHAXGNSgd6VpQrCxWUUhAyusX+6WMUTuorfbbaakwgnmjC9dUrBXADbQbBuIhwu
VBpNypio1NCkyFQHFt6SaVaaMr9/igPJKKLUxATpYrUOUIXPAqFotUBwBUQW0EzHVq+2luq1A8o7
AUqki9A0R5RpBZvj+j7X0Y6r114bPfv2aOBoHCTIQKRpDrU6Ev5SvVGWSSqaNrtXKiurdSDJ+LWU
qjdT6MdKKaxwuACQHFtNwXpgD/J4PQ24fOn82IVU8Md47kKsDHfx/TTWa0jUV/1aYhVkagCGejO9
WmwtpXmL4Sr7R67dACoGL5WBx7TKQKPb1VYirilYPAUPkGgLxwnSY3rRbyWu0EX6Nb5UbBJ4HKON
niqV/NWWD/BHHrYrSNlwyskc++ZgpghZCdConft8G4a35sBfOT/sCxdgznPo5VoowxbBH3qb0ivL
6PxbTSBh1ouG3xF/cC9iRM/gxkKZtgffj1+GGRcBbngitIHlNo6RUgspmGUZDjI/nozBa+SsSwDt
ytYPgViMl4Qr4MXVZOzs2zFizX7DqwJmVBVlQqmEZZ5MqYg6kykTqWMxJFNRNQdjrhSXMSYBMA6B
WPNNRIAgOQqRBZhCkzBvocLIsZKO+VcItkB3Ph4ynuLgI3gduFOpbEF5TPvVNHnYDTd25f92udIC
ukt06uXFf2bHD4bl/4O78v8rjf8M2qMFzWU4mDLIS6MirU4rZSy4wdU4MC+D6zE/pUZUnMyIfddM
UwkrJ5qz4IJW7WvWy/2uvDwpJXWsCqO6ug/MODHY20AycTbc8sCRZarsbix2PSez4CBmw2ST2c2U
kugklXKm5hExGUubXOrXAd/elMoLt7h/h2WllArs+D45tX6lK+s4nfWc4FnKiSGv5i10kNpzNSm4
0uB3k/KG0Hb3pV3ohuaT4B32kDwmI+scBXGjupyOnf+v3y/71SRKMJTxKcmWEl+konsK6DdBQVpB
P/EnnHjqFFWgs1DtSpkAw2lupHOkdCCrSRK0Kow7WzZptw03MV+cumxVubE+YnzTVp6Y3RjgkT6z
oMx0z07B4o6tXZNw07M/tTmY099T1L9lsVFvr6pEFGEmASAZFTg7c+7k9Gye3qc3Mo121W+my5mD
WU8wkK7wEQWJruTvviUdKgXPKTFM0tPWHOcrA9l9ivP8MLdTrxuzv06QN9W+uiu1jdZpmJsERG0Q
p4B/V7kmGK2gnIzhRXLgEXNX9XYLw3xLkySQlWxVUwUjxEdKoCQAQBdLLWXZO8ePfHsMdQwaZeQa
/JPbPwL/Td2AFzjsaVJ7NuBynOMiV1FZWllGIQythtjlQI1qTxvcBhVr+p9PzMWumQilPcqJUdpS
UQeZozIiz0dnI4npp3bLip7ujW0VPk6jMrfir1wE3cYKMGXg4mGc8NIJMZimRkGNGiVVEHe5TYFl
Mo5RONusRFIYEwYiOZblJEUpahU4xtHXOn8yDG+mN4TG61DzLSt2a42RjQZEbbCNaiO6sMZAcnBd
U3tsvyMlf6uRdo4ICb4Gyiy+A+epZ8nOIesIzTTgBZXQL4qGzE95RVAkLhdBrSEN03tDFRulpfzF
QxMYMYYEFSRfuIqbRV/1lpVFbeN28LU296xQTNiV7xyah1HcKMlhnzsw/nyfM0HWexgpi40V+AaV
4eEcX64LYzXbjULWDj/DcafsEYoiGrCeaqW2jMZCDt8lTQP/qV+u/dfN/5Qyr9g5kWsSWjFCPeo0
zinCUhXnPs/xuTd/JIHUQPEk5J9iSyYj/5i/i61x1VgBJSE5ZPuAt8X/0k9zGOSC/Q+q+/LLOG8E
/o3/VO2/iq1h80BOGRd7TOyGOsIEKCYGCuXVGcu8Rfl3RWGAndAp+Id4RDxWbMNwxAyATKJqbVHJ
Xa3of6n+5zbJekn639ihQ2MHwvrf4Ynd/L+/n/w/3T7H7vjGKeqRLb+cfm8oXP804zTsS0tvUbeV
E9ZBEetkbA85ZyKhEqvLfJeHS5fqK7n+x/1/B63yV/1fw7+/7v9nhsJCPu9/lsYyNOc9dOWj3QkL
F/d/C8/8v/0/XaAPaAXL7jPODc5ypp4pO+Ija6c8MQ1YZHSe1DxPE9QouOZxA1OssgIf5AdkHVHl
ulDvfEr1Vzvi9w8WSgEWqFE+1GpXymR9RXRKe0iBqyIX4mL1goZVyTMVksv+arV+VeG2UaUJES9J
WbH1Il1+hW5IV8BUqMGhRI7G9thVdoY3CkzZ7e4GmxG5HYiCRvRpDbE69UPKQTnasFvkj1oz6f4n
knTSNXXkw3FcqJCTtjXtqFusB4jrIf5Orf9Z//+ABvsRgNkvJeiNG3d0uEO9Xd5E7W3mKA4RefLJ
E6enT5/B316fmj0+f/TMqVNTp4+RCR00i5mZWOwHZ2a+f+zETN4108dOTZ+CS3JTsCsem5s+dfbk
1ByogsG9UG+heOz4mVmM/RzuYpw6eWJqNu/ALGej/owaqPScKkEh0EWlMgBdlSjXS820Dctf/5kx
bbRJrYwR2BYqtUW/QbvZ/HojGXvzxNzxc6/PTx8bP3hw7B/n3zg7kx+dPT41fvBQbv+xytsHLl+6
9Nahufb3vrd0cfVfKs03Mj85eWwq+5Ozp2YvHS8vNybOXTp65sfnRmOxRrvmBIDuV6OTYYcRKpD6
0js1uM+XbsRq9ZbvvI0ioI4f3UePlCvuE2FACJ62PJVjFFxabC7TqyCOw68qbgd0xTEeemb67Mm3
J4OmYu8iqq9x+RLdANoUELL9YE1a1phOI3J8hjQoakowc/rmGhu+HICNx2B+7UYVlW04HmNiH6B0
8Ri7Jc+rkT0gdrbQjek6fscsty8MlZTxro3n/snqvciU2goE5EqiyBrWDfnavoM+veZSZcE4e2HU
peuet+RXV5Oq6ZcRlkfHU2PZVdyBLEYD4dXRZuaHe9Q717KpsXduZDKjOvDLDLIvKfvBDbxd9ePx
gOksp3BdgYv6vPJ+gvpooyoRkjyYXVMzcohJhZs8MqZXFXJgi3c0NCyWnOEOhJylbFjYEMKaewG8
NB4LZy2ZbEez2lCDR55cwNhzJm9Je4UrQyYG2iF+jxzhhpw5G8vqZ3AzF+o3/MSthLSl60SrBM0B
BR1l96zExFqNPfn8EWQoVrdiToB465Qh26PkMZ2lwEA8HPSQeZ5Hte8q6FyrtK7ihW/8Q/7EZTS8
oBM/TVSafvNXgPcIgnHuGsJdAj/MyQbw2cVq/WKxir/46KpfjusUumTcyVpkzMUbxqpjrBHLeMTB
ty84AQRK6NUnbEiV6n+VlmdzaK6oZBusE2ScNV06tm8CI5A8oARtZxIofy5uPiLQTwRLogOCsARF
/l53QtO4OX/NfBgcv0uTYXeiMx8gckw98z9VPzz/w/O55mqx5OcufPfC/u+6f76Tdv8eURcG5i+2
GIVOdEafUN2+oAeplG7izovUTE9qr/PkJF9ToadURYECnafeyZi1dfxpfGVkGQMqd4YjNglWTHAN
grybJYziMrL0RFTPamb6yedFjFipCt+ZJwIJ/6EIEDgB+JX2P6Be7xD5Spyf8v6l6P0k6/1jet67
sD8T+juJZ2DAuFltL+ZHrpHENTN9amru6PHzYxduUH0J/VXcl++OkCSUG8EXcPm4xcbcUkYLy+Fs
Vln8MW4wE7kfcDUX6eSwtUAeEj/hDPAN+4jwg6hMwPVFv0ah4y3ll0kuUt5pNTqqvKM6RoNBVwkd
DYT5OFurZWyMg1Fqeclh6xRdNU9yNz5TamMcWAIIpvXtN2y5jkdciszuTTqxxXtG1Tu0luvOSqoL
ygvFIxcvL6vRjEh9mWsckDcyfgOjd5dIgKmNBdQsyM2G2XKM8qDcGLX91iqAKFgrT0XJslK92umR
fIub/IVl4U0+uiCrmCZmT0CkLjjnJewjaM1EmqJuRQvUOJLpsPtAtyuQRHjX7u+AT8h/wYErfAhN
jKmwgMmai30q2siIby7W0XOSCJ2imBcjjtI6Qfk2nhaMssNpsRXfdrBMyq7tqGZ8/eeRazBwzmPh
4MbXG6Z4oT69jR3OTZv/Az0BE2qOHFGgI1CyIOOrrcbsbSZZFEAk4FWZEiayJUeO0F1GZGtFBglL
C4sOFjLxFciWiL4rKn4cgFMxKcJPwVvRpQo0gLvWB3kzTGwo5QCHsuElWD9ZEbidj3he8AXQLXQH
I0WzggtYccKxVejd0rISzTcezF/okLK0JhnrnZqiYU+j1BGMiZcxBAkv4e8nRMh6AyUYfksuVfzm
GQzQu+rTt98RHhv6OB2MLF3pggVEx+Uinw4Vi6CCxk2JYMQnNIOIh32L1jEgDLz22vSZN2L0JzUg
eMDd6VkufrZFhlgOR3Ax56R9nvVbLdCVedOPGQLPf0+VyxbRF2K2yYU56bNf/5lTNS83KrAWLruA
BYVpjr/lKeVky3RKGYyUXm1fxCBMXA85/2Cnq3/Rxhj5kiXHT0l/2RQNZhqrWjuZ2MH2BKYsEeCt
elT7j2pvM2X3sEEOzY5aarMLWQjjdcSVdd5kgxFxCRElwUasWn+VHG9JM8wTUKU5NX0qQzqVxRjq
jcpipZYXUR4ZOj4WV7K5IIF5KPjwY0ldeYb/ZFpq7X6gKOEgBu31goy3bydrHIjk1seQGIXmdclb
LTZAw0eBxLvkNyoLV9Xx6aljKpIsack0GGEVgYNeXljwMKaWD0ozT18/p6OikZtS+PGU3HG0mWC1
uhKzaH/KOJCNlTJk4UOGKeTPyM+4lzg5Z1v5s1I15Ft/1YbsCRUej6QAOVM5loq7SXL/uth+QNep
xaI2tnl15WK9WilhoAFPAH5pYoZ3uZmhtwIgDxlsXxicf8scYGYGZnBqOr1Sto+LkXGoA4G3xtRI
eKjL9XNjM3fSWigvAats1GyLgZhEM2k5ugydHcp5nOSAl9jOzMq8haLy0OCULRO1VbdwUIx3xrWg
y8pm198YPn98gmcvz2biMYdDS382snJQEQzk0dpkTqx6LXzEPLGwEYPnqTjC1lq+h6kECuR0rjuD
9rUKSBcZfJ5XlwHOfu2G2u9Szgg7vXpBFLSmBogkl4aDD6zWGyUfEzAc2jCIIkXgk95UjGsCarM8
dfU23Sd1SUu3yHPXFLM2npueSjCIO46vpBY+gz7n6CmxyzDDJ6IoK6YFYf5IsbQE263VqBpuPOYM
U3m4eqN8nevEXW/6pYbfut6qL/u168XVynnQdf8JWPb1szMn3gIowmoO11+ffvPEaXXm7PRpUM7j
RiiydDTnK6MR+spgf1LdQohbRnSVqcak63qnDOHV4AAaTi7U7pMEACaswqgHjwuzsfDCj1HdjjNW
YwYCGQ0JopWB4ChG01yid9vCPokoaqQUtB5oriMhLiwRWMb9fw0Kt+esE2dpem/TcWLZFAJJtsa9
NCMfzU7j3qv3/zdKr6L+8xj8X7j+04FDu/Hfrzz/M1FvoM+Iq5i16klVdIo7Dcl63DGjs1FS5+VB
D83KF9R5Sc64EJVaaVWC5QFu2KmP18alzA5cbZTmnzd3UhcAjKp6MrwE4JB6ik4dPJNNhaIPJaYM
yUvRxrrBtLjREVkJOaiA4+KJxJ9VQ1HPr3m50iotwV5VMMwzWJEmddFl6WK7afD/y+O//CulpWJt
0ces3JdO/8cPjUXUf9+t//cq47+kenq/mwnkIm66rDtU6ibpplXbGlfjExHKjQHTgUQYrLBh9YOx
RWhdZE4KgwedcUJPJiXcRxuBTXAatdIWCWufAenMvoGmLlLXr6sj1Z7SBCTeCP85kkF7L312k1eL
z2Nk9PfOnJs5PXUyc3zq9LEzb7yRxKmwNerrP+v2SUHwdHib+o+pHeVn2iRnNPmfunXf9NzTK8XG
Moeg6e5GWjQNd1brul3wRPeKzBLBoKGRa/DfMzNvzx87MaNr1TkxejdiwLwSuBnMRpvJ2Kl8RIk6
Z6p2pbaEZKiilItuw1JZW09QNg9MPw0fs9DDHiT3GTEPRdaExRICrA0G9heU7imxvElfD1Wsonz7
I3RH53o8z9E5Zcvq1bIpuAXL07npcJlNcfSNUIHjv+wbwJP3DPQlvUMRgI5CdZuanQmEumkUCbI2
c/rU13/+r5v/iU529LArjV5sq+Boxm5EDlsM82SC3cVW8bzKdJqXeF1CCHRoUcmy85r4n4Q0BMRq
U3CY9cZKsZXfWyTnGNrwQB/bF8epxZNBLsYkB8HooXAI1Iu9VsNHsalW91gn9DAghWRJhhGYhCT/
qNFBWgBKl7bLZPZpvz6VNjCaMGjYPzTPJAThr2uEp3AizDsGXVJ7IWODgKUvUYaR9zxH/4qSkZn/
S/J2ackvLXutSmn5JfL/8YnD2YH47+zErv73Kvi/1IyIxePx/hdB2d8dGrgkbIYtabYh1k6V/Lhi
YkSLt8cBy5f2mWTkXQ8V6T3aqNeOojbqA1Prf6wot25LXjDt56TzCXWUDPpMSqc7y0pKMb2q/+vI
Bi8Pg14l3NzGrkYMM40lNEKHk6FljFumNXiHR9uQQuRYrvPk/KkTp6WvODc3/8TJlIxsQ8nm/y2T
hvkQn93gJo+WaKX7xuH2WfXOdeg+tqm+nUzF6FHTfwau69rDCVoRddvm6WxyqKndD9Sqz7ZG2/8Q
vgNABGp+0mkOI3CwSWbAXmDJp8qZVmViNO0P1C7EM6ZU8CBbl1x8nOTLXivphG4KJ2M7dL00SYje
4jhSimu1UoKD7aUvfUonx0bgx9xeM6j/SxUtiDLSFZXA4rhvTZ08N50MWsjKsWw6nY6lb6Zprae2
P6Rf4Exzse9Nzbx1Ynb+7Mmp0/MnTs/OzZyjkn4pZd84O3Pm1Nk5lbiG8UaNNlUPvBFh9NeNRpPm
dbQQmD8M2JkrVEoThT9Y/efhNATpZcu4K6Wl3VrNj3XTF4tlWLW0znseSEbjoNl5Y2Pe2MG5sfFc
Ngv/vz97CP57IY7Fj7g0DFYPbVUwOXCReilbpWLqpWUfKyq1L6426uim1uVj4PFYDEVRELWCIjCr
xVoZwxUT8Z+CQEZBUHkZBCu7aFE2kUw3V6uVViKejifPZy/EYrGyv6AwBW4ezzchpV2QAkbAhSmh
HQILScZgkzZnRzLteT7QSOOWkMi0sAjTvsaRKK3G1ZyRgDAetFqpUR0VqvMCSweSXQG6yJVrbMCh
GsspRZu0X8WHAXM8mQw+gD/0gTz9kwaIq6wmks59kHPpESzRgpV/5MFio4Wmp6VEfA/WnUEPUp7k
OrzvfgF/llPqkvkKH0YeZjuWHHgStuP8sp4JVsi5pP+Qf+PvxEfjSWn+g5V01JnZ6Uaj3gi+im4S
vbfp9ipCXOLacg6mQCG2OBfc0mA3Ky1/pZmgGkPLzuJkh+PJG/zFht9qN2o4LkDR0TfexDUFcBRD
HIRLcMM5ILwMqxUTIEw+4Ap5mEkrEX7B3Me3xrNwaLGTZ/BjwfHaKllwxlyeh+pic5Xx53+HLmMS
iNCJiHWYezitDPYACQRt2FmvfrnmN2B5BJA7f94qHiRfZgc5Bc8jwY6oLpRTi8XVPGo15bZP/yb8
1XppKRmzyGnEtMMU10YTUYFDyTI21qyU9YqENg/5AN/Fnel/bhk0OrpGhEVwQQ75GMiCtH7ljuch
ryM7dR8phw8A/TKFmuLOHfistUCYr56qNbXY0Zkzp+dPTSGEHj7If5nnEo70l3ONMlFrsLrR6agG
qpUhsYmoWpKH1RIXhwt7Jm/fCrfUtTM0ObUzDbrJtIqHSUfc5mswCZQfT4L+Ohm09dPlQySkcksa
JWyZthHatPWEfZlWIffHSui7VRgjkFBzWBGt3WhUaov5hWK1CdxtcH4leNxzUsLoiEmI1hk+hQi4
F193IeU0CDayFrZe+PrPcQBnG0oBuNH0FLFLvwnktTUXCm25HgVs98xBcMJ4MGKetfplzTaFJGq2
nja/0DPpYhP/+Ako3Imk4byLiZXmorwPZBiLgmENtUS41hkQPRBwqNzbfH05P0e6N6UxUAE05Inw
COx10Sl+RswzTfFuiYX4NZ5IpVlnQ0QCJ9Rc9Uv50aYPhLvcHE3eUNdgRjfeqZkVitNnHuux2RLC
v7kd7uymIlz9hytPYGftiDL5tiJlJABkSqvIkVAgSuN/EhYb53qcuvyk1F6MW1zckRnIuhFZQM88
Ilxzmv6BMd2XnQIeIgAAnUmUmeLhkpDGAUuyGSUxPphvToSBUKW+hTgWFC1lrvEoo6uVMux5PCSK
4D78KHIfFuKDhUn3wWjnR2VfTpRHL9zgqpThUS0Y/ZENsKcpoYHOmopc+zUQL/xmAuedUsVWHh9I
qdrFq8AQ8ofms9ks/k9DbRsL9p2/EIJGfjneuBgBj03fX05kU2o8Gb64UryCNxbSLb9aBTHEk69a
h2bLggtpNL4BSJd97EmYiLdbC9538FQqi7V6AwQMlrHw+WYitB0D0DIAMc0EvjgomeGCB7F8oVFf
CVCrfD5O2NUqrqzGLwTM6l9wdvtJI4gn3aF3BsdIkBSwBI2j0qRzVLA7LfVaHi4Nvg5Hlcbam7Vy
AssblpOOKAd3BQpAaARgMucf4Lx3BJhYoL2Ta8Oxz3dDFaQi7QImkF8aFQ3T+yUXwOj96P/QlAKr
zqcULgUYTUohQ4FDYUAFADqtc4IQWnCpVGg4Crht8nGVSmcydmMR2aSN+ng3r+LcjS5OuC3PgpbG
j/MDGLnUrvrl+VaxuQxUE8AwRFh4sq2I0WHngUwUa63QK85y8V1YZUDGqsEAP277bd8DDGxQ8efQ
MPXVYIXBMwNqDj4GY/k1Gi0+CEh6IvvzaswF4Sq/DrudiJd9fh8AfrW+OlWNJEjBmnhBlXLVl5Mk
jQvLFGvYphqnCewZw41B0q16q1idF94F5CKjDvEouMXYj88aiXY9YiS8vsNIghw4rRC84fiCMCij
zIMobrPHj431RuMHShKaJT7L06cF+pRVkw/9djZ2dXRFNgsDt+9HSKiTghh2U2enEa4R9Ax+7ax+
B2pN6ERFR3Y0R1RRdmBFqPXhO+cnchccZTYh2mxKvVWstn36PRmh2kZwMWDNiX1FVywLbClpzIo/
rxn4vuKFlG4aMQ80cLXdIvEKa/Ve4V9R18AxkMcgZmSNZFQrz8OgK6stffL06bjpo4Gw77Xgv2yT
intV+J3lUl4rcQ7qY5EQE8AzRqBsASObFaWCbqIFRO9ysdLKjx20YPBzLRk7VlALEBCa6D0dungH
4OChth0SeKzpBhTk5u6Zjng9tm5rcd0W7gwUYVZ7XtZ7Pncoy0LCErrSbHVYBBq8jiVSWHhhUKgh
Q6ZNwv8AYu6n6doZvNbN1/CFHeTBQDzBb0WLJzuKKc8UV8ZFNop45ZvLLee9iWzuwuAUh0oxf5E0
83yix44iiJlM0+KgRvpJYdOloY/DfzJcwQ65WFMdUWP+2DhT6FYz8j15EN7N4pYTL0ZQg521BHTp
qSUy+vAVCX2Ya1iLGmZPcwhPNP7KcG+g7quxtOo3QNkCciLToOCAPAjz14wh6Qa3eNIhdh7l2Hqi
scGqFgjER/e+vXdlb9nbe3zvKdAb0CQzSK4DKOfSc6GC2IN64R7V/4PdLTEXcgo5dVcxzvkamphv
iOFDd158jxnSO7V3as+naCYsDwc6NNiqn6QBcLNYCR08DlyLZVlFJXohTnvsoY7q+fTQNf+GIZOY
96EpdLlxNdRuD8FGyq7TE0WkTrQCXaEwjkZ958Hg88Xn0QZMWXf9SxrLkAOdp4GRqo1dMF9D4zLO
UhuamSNY8ZoOT7AgW0CP4vptVfsJNwV3Oi6Hi+luSXwNBedIz+UyZymCpIzuBMcMYGS1CKEIHg5r
ELgsGocFL0dOTw5C8GrDvzRfX0YfB4IxSxqaZooRXH0LThG2x9M8ML6zJdwMaRCd2xogjSShE2RD
3G2SD3Hr6eIRy2+JFxNaXj2isqhr4RsytOxJbaGOVsSFOL4/v1Kp5a+N/tMoboD+SiCBNupt0MXw
OqCDjJy/Jr/c0APnr6GMpL9yI2TJWojrfXc+Zg4j4oP6HhoedEXMz1+CJ1slLE92zk0+sUSJiFrJ
Ee0F03rmn6GsErQodGsvrIWD8YLZ2NZQCQGyNdAN13a739iMAwU4aUyzlkOeU9rsVXtByFqPfMMD
JZRvb39glvMJ4aSuRbSBmZ1BNWs96Jp40zBycAtneYdTwpPsi5PUi01K6hEz8H2dg9NV3DEPPk71
TG/pQmZhVf5LHpo3BSd5T9e9pnJlHRrHVkfYx7dpPNeSUSJHBXoAIEagKmlyh9cFSC2ijp0V84NQ
jHWP9bUjSp9JTFdEGRig2EobQYQENPxa8KLa52iM1TpJpgnEaqEObMXD0cx8XUqFuJmIE5WIs4mQ
qQpTujh+yTtJiWYaK+krdDteXwbRJEVEA2i6kNg8WrBRkKFi18kQebe5hP6W5hRm+DB3JMeWAvJ3
DT8FaM+wZoNthzVVw/ZzzxFI0t+MEDqIWj9T6ogbsj1sgRGLkZos4sXRVwNvVODIiRmDLe1QeD/o
uGQzchw48aHEUljzeZYqNvB8IAyKzgACqqO+MN+x1Ua2oSJfcnS5A1lDmcOxID2nD7WJBAlqmRmU
DKI+ovQ3ihvS/h6kN19xWp4QFekQjdRXnC3BR61ixx3XZWeK64tYskf3OQhkRQov4gretlZKlCOc
MWiF0bh0vRsZvWR334wOPkoLk54nSWknzv9aPngr9rwQPgjdCIQJON96Q39VevW4sktyKMA2fNSS
4la1OB3z83SIdu/uiS2eY0ofGfiWZQ47j4pBRfbQXHWPq9RRuqOUXYl2iwoXI24ptiqbLQZSDKtH
C/H+FzsoHV0lJT5lJAZ7DGm/5khR/L0Ux+TbtmMVyFXDLM5DwlMHXIcL8YSsc4vkCqpwybDN4WM7
B4/lJGQspaTgCfyyUscGEoAVduShOR2URvh8JmG5fhP931EUzZuZnj13cs6QEpYcUWjUipTLI+lN
w6GMmAJzfhDd64EC46IFveCbo2OjNpAlRrHjA8pmniZWLA4LEtJDo1lyPQp3ilHG1zwlg83PkzF6
fh6VuPl5sUazRhd7cfG/tpv55eX/HB6bGOj/eeBwdjf+91XWfx4ibUtKvCWbu3EC1AXAJoKkN9iV
GXN2VUYu6tILc2i7TZhDBDn35yMOSbRyGNifEJ4Z9dbAX50P5NQY2jPhfxPwv+9ksdakUEzFTP+p
JHhvSHTOp9aHiNs+EJ3BtKNQXGEY/XndNNWujgrcoE7YcI84yEAATZAf1UmZxRmxU9suLB9KL/I0
1mjN5CV5EDD/oXOq+ZebSs/JikLmr3ef76PwzBMtCD3QsTQILUM/C/TbbIVs6BaXXgj7ZBIoDlFE
73usS9+moLAel5fuDUwmOfSbUiOCvxlIc1ErolrNw76asiXRSL+WazXgfLpQJCkFQj1f0PAtcj58
QAy7G2SydYbHKDulpnsqCFjO0ebYcWqvT81Ok2EndHIRWyI4khjLJgeGOTp1lkexsQe+br01MRHx
HnDsmTkOiB/83hYhluX5+5KrdUcgtVsnh07rbrRElsjrlXYipzM3TWKBifONAsmfPiN6kdICv3Df
Q1zCgMUUhSummBjkCbylgYp1uADagA3weAZV9XBWVjI9mP8YiiZDYxLnUwbWJpUIRaVFZgfGMHQY
k+vD4cQ6TXAIzN2Ix/x5TOXLu69qAMt5NyaVPw/yW+gBAR24DwOQzzT0gIERGYK2ePCZuWkcgkuE
egtqBOds1/tEPay55FerNGdVrjSLF6t+fvboWPYf2fyRVnF6ixLi9bzhQ7wuWP+QhY1lb9yIyTLo
cVhk+GmzSsQDeNwsil7gjqre0HWP6I/xm3PT+q2WH/EW7kREquYAmMJg6JCj8GdDBzQmm6+bjD4s
vXrtW5ducO3brPePQVHbREJuoUU4mXTSLS+JFkr60hZlpGgRmomEVLEOKjEywN+im5tOe2cqt04+
bkSlOJaFRMc6/MvoJE2VGQAYmR0IwLdGErpIeDPzQ7yQyVClcHpcVAQc1XkOL0Q8x191nuRLoWcB
nuTRa/RvzsveiMWaS+hfUdestkJhKpiDfYU5apVu0mJEQMtkNJMRggbOh5NhnhRFBrHSL7ppqNbV
d0dgeXE1un/vG2rvjNr7k1GnxRUFjQxQkyEjeKfUXu84/K8M/1sZTap9VEgeW0FTGQ9mwjdilBo6
Apd1aXi+4UQbnafa1ji0e4rGQUnTCxNoUzc5COLdUgk+imQ8FGxGTaGNSlsxv+LRxIY8JjXfSYSx
7HZS25OPPPbMORqp531upxgxxejv0pEH32WQTjCcAN4bvL2h9qlxZZlO4SF4RL0W4DpgKiAvjaCv
hZ8+YgiC9bBcMs9qNEiIiLtfjdkflomjqBma98BXeaSBNe9LhjaU6EOonafmsiNZHuY6fvA6HdN1
hi7dDcHa3nH7U5RxHGPkT2j43r+3ib5J3Aw0lOPC9nDrPWMH7klhL5XLZlEmzR3IipmITTYdanDG
7Ut1G5WHVOm7Iz4H0/xTt6MkVyRyceNo2b6DtA3mNZbdM4h6+/eeSqq9Cj6MsTkwSbuAlywIEQmO
5ju0BqwoE52uL0Qrbmpe4VFhuTgcB//lQ9IF5OAu1rCiWcRH6B5nQQsmECrtFlr5u63/slKsFRf9
steUsrIUevTC878PTUwMs/9kJybC9V/Gxw7v9v96KT8ofMSxp2CFMwriOZFH4mW/dhX+Oq/LJ89g
5IG0utq3LxlPOTcynAC2b/h9bEcYcWMfvOLXLg25nLaff73YXEqUsAjuPnWdTFXD70bcu4xNDIa+
ae7SPbqFkXo3QHr5n43/q406hrNk/nbfeIb9N+L3wwez4/+gDu7i/0s8f92huFopNtPNpZdI/w9n
Dw3Y/w8d3KX/L8X+r/q/1E0CKMzGafxoinuth3oyO4VNE1iHKs0Naj2uLoitfbtcW0KKBnTt4mF2
npzlOJC6YRukzN7Hrnt7xJLL4vRXbradDuS755FE/SVeAHUKTZ5sEVGlesNPG+sreSq5gLQVToS1
fjexiBLWE0LPt5RmzAQX6mX/ivX3or9SqVXSMUIVeTw/ai9fLo7qR3CA8BN4TT/AI4ae4Iv6Ed6H
0CN8cTT2IvAf+HbZM82Oa1fJqvdS8H/8UBj/Dxw8ML6L/y8J//8jaDy/QyN26p0l8U93NYJyeGDQ
zB0VVtMAarAp6dPBrrJsvKdqNT22/Ol0amkVl0zHjgE0vokt65vSBHtXnXyB/F/CnP/O5L8Du/Lf
Sz5/Lf8hhqWbPjCWkv+S5L8D4fpvByYO7sZ/vJSf8+dqldYFILHNUqNCaU/556jxncCo0BR1hxRR
JxmbWmj5jXzNb2EVbKzFiDmQsLegV8d+UASqPeRe7PwsA9uF2NzVVT+/AI9UaosxbPaU58FBDHwD
a36enTqF8VqYgiITadYVPFBplVWruNhU/iW/cbW1hLkJFKlYbFfKegx4GVtK5WmA2A/4K8cqDb+E
CXd5tl/Is9NX/BLVQM+b6Jgh9b9FWBxaz5uvO7W8efD6amjs5Uq1ahcjl6nMYL/PGm3u9JVKK3/V
b8KWneD+gxdoZ/3y61fzK+1qq+JRv07Z2BeA/+kXwhb+Yvo/duAwkItd+v/K6T+cf8Nvtlf8v0oZ
eAb9Hzs40P/h0NjYLv1/OfTfEF/KInpIbiyOuTXuyidReRE6+Fy4hVTIxCSb902ydCKDPjYKxsZY
tMeYmYNZ1ZJQ80jUBZN1F2gEQUQZVkHW1cNNIIE0yB2asMOlNb6UuL2bmP1vRXlTCMItk0m1pcT7
pq0dCYng57D5A1mYQFKC9mAn7lC++CG8mrYYxTfgGZy7ncMAC9XKjxh/495mclLZ/MgKh3TQ1KO4
ESliPbrDSaQiC2dJKXKtj/WoFjRFSGJrPe+iKo9OcnvVEfKH2hNUnmqhS9irtnCHdKlrSvyAzZnk
iGb+8wBWs56kMstxOE4a/BipjtqI5KZqblmTkupfW1w+ubv9ESVdBQ7+daeu51FpMx4RtFjgjSso
CYJ4wolyt7Y/5MyRrzBy05zh2XozfI7wC6XAYKDHUQ+7LKIJRnptxP7H0n+sNOCVa82/ggM8S/4f
OxyW/w8dmNi1/7xk+h/AfsPPewHsV1Z8LG8FBI/+xk5aJTUq/T/9FjaaoXLpqrhaSYM0utSor1ZK
1JDXbqMDNI6pwThTgtFdI85/H/yn7L1vTACeqf8fGsD/g+O7/v+XZf/9NxN4RAz4yfZdEoyeUOeX
DjU97CkKNqY+2jkOdZo6/pZcRLfRx/3fWXngHXSskKC0jnx6k6t8IwvXwZ8w1EMKnOLQpnsqkDvv
o7i3LsVDORSyk0LptOOIoCkjOlL6WYfLN7FooFk8p3Tbidg9EUZ7TilwiiXT6ds97YQaSO/qd9Ix
sZewsQPRwmterZVcO8fA5ecmsmPjUVQWO4uMUPkQlL9KrSqFJ2Lc1um5s7PwHSC5tcpPMAbVu4Rl
opLYhOSq30Sx7Bl099n4zz3N/hoF8Fn4nz04oP+N7/b/e9n8f2eL2C6n/N/C/9Gcio2jG35zicq2
/s3t/wcOHAzh/8RE9tAu/r8i+3//CzGn9KTFSZAD1aGsQOCpzN+f9p/muOsbG2ukEwVLAhwYTdUZ
O5S01eM0dselHIudPwsgdiGG/z1KtePL+YzfKmUW0eE7eLm5VCzXL79IC/gu/u+A/y/ED/hM/D8Y
lv8Pjo3t6v+vDP9/qdFVOWX2OwNRUzorCCtg6BASjOMKtUUyxALkfAngYPmZXXcayGIz/o/bIH00
w9fDHkKQYkEAboUtrpLrZhtJbVjepQbPhf8Yl+Zxl5QXFQXwTP1/IP5/4uDELv9/Vfh/jg7fafWN
hRzRwK+mtH1PFVexJ+RqvVlBZeGFef8NbnMvnhWgFvlj06+fmDo9/8bMmdNz06eP5Wug7WIF4GKp
VbmEwQFnsPEjTs+eMzWrrDSVoL9fJhcFpu21VH2BfmfQx4dA0a63sWh5OsqPA2v1MD2A0UJ5dQVa
Ui433Srlcs16u1Hy8WN5/rWZxj/SDkLRpaj3VrFEdN7DW1Nn53K5N/1WLodtSryjVb9Ya6/msztN
qMJCkPKuguqP7S8BcxcbRVi99fHYN8Z/NDk0/noYe2b853hY/58YHzuwi/+vCP9/4PvLgE82LjE8
ALLOIURciJ2pHS1W/Vq52MhfpqdjM8Vaub6CRqhjfrV4ddYv5ceWYmf9BtbyRySmZr1RYjsBWXNX
ZH/F/J8Up79NEOhfHv+TPYj6/278z0s//5npqWOnpr1SidvAleuL6ZXy35j+T2SzA/YfkAB36f/L
+NmjrLNWCVMR8BFH7LN+h8WynYKb5gVKT1/nIoBYgAKL6sTs+n1SUJ260mJpG25348R72IxG2mSl
Vf8PdqVLKT4RPJiOxTy15INQdNEvtnLu6EF+vV2luRcqw0w9TxRnNXSkcDt1Vu9gqT5dbWhI6d+g
ECPauwokPKpQWSBrYzNmqoU01dCIGrg7ULj5qTSGc4pZSq/3BxI31RmsdnxH1xTCzacgoMfBXql8
qDYmdTlmHxqVn9Jus55pjhF0Pk7HvIhSIuFCDLqaC1kNeuGzF3qjCjaRISGgIIFbeCgHTUk2xwTB
2/1TJyAqGKaA86NHN2gmPV0x03SuxeCmYCtM7SVdHnV6flYlDmTl20lqzSxbQnC5Q3XVE8f47bHg
bQoZ6wl4dblo7UdO92Ep9TZY1ttss6xcnK5B/UxKxKH7XDltsIOyShyrq6v1NiBrraVa9ZRKXM0g
xAMi3E73n6ZlgtyWGffmfYzHo5G/AkD6SObhdv7t5pw3rO7La8FWSaxVLpvOFiZlgegq/jn+wtQF
a/Wqo2fOnDx25gen52ed+LxTU/88P0WtK2dp2TCdDjWUfGzaEeuCrgi0VM9Nl+sq7ICE1FyioDjE
TJcgRDhZF8i28gtzO45k4LaKQKcGWyg/0CUKzeQR8myQD9olA9TG+v8RnpAK9SegoLZ1qhTSM9Wq
0ZVeCCMB7qyDItgq8n0CuQ1uasP3pY5X5LrwHr4mDavRQe+8pJVGEhrgwQJfQN+0R5KE8mtYXgv+
qtUvqwhUT0gNXVgetoRZ9BtY1szZBimqmhAtN91cSrp0V8oqk+N+E3fxcwlyfCI4ob5HCZLEHwis
u5xhBgvC5xRtJJK5REAU/uvdjwerxtHFECbQRZgCE6YNDpWgHtzwC6FhUASGej9q/OAQRsbcd5kU
Z6RYLr2WiviULhkZ9DGnSIVMVFxnKmJWjCV3uIEBEnjy8dAY6V2la1f/E/nfRtQXlgP2bPvPoQH7
z8Fd+8+rsv9YMJCLqFNrBEKqXPZ4qCz/bK/N3qUhctwuQfp7wP8XZP19Hvw/PJD/dWBiF/9fPf4b
dZhKAxy0qtFZpuDX6/UW2XuzK5Ua/I0jTpFrBq8exItTpVK7USyRWfhAtrlrBv57xX+pEctlfV+U
APDM+I+JwfiviV3+/6rw32m/MbRfPanRzy79b7dSWbMtTx+GbV1B8PiaFYvdS8b+UkHChmGvVSkt
71KTb4b/L0oA+Abxn2Pju/Ffrwz/f2vxfGMMRabP7QpfEG2IPbcIcSAbliHG8MKuFPFC8B+QfxVb
+zX/ZhWAvoH/NzuR3fX/vuzzt5W/F1b87TnovwUbWv8by+7m/72UH+p625GA3i41MLwXcgk/0h4s
7fp8ym1YtCuMXaIfiny3Tq3ynqLBPRmbm5p5c3ouHw/8QXHFnTgcg/hwG5I45fJj38lm7cr9e4Z5
8bwjOi+QW7uKjTvG7rn8IXcY6i3ZCxxXw917OG7IKB8L3Ffu/PbYhSIo8RC56Z2QOwjZasxydeUP
uNPSfXQ2lTQZlsbkKmGcXeTQSqZCA4ujgD2F1P9B+sbEnoH/mMad+bug/4D+B3fp/8um/3T+R09O
nTs2/QKifp6b/o+NTQzU/x0/vBv//dLov5OsZWqyYD0e02gt4XY+D9X1xOosWN4dY39+qdUAGQl/
0fSKgwu4uA5liqVV/zfUePcW5oTfRtfo9nvcKnfgI7qdy4aiWkHcdH0rar4UpKDTVHT/Zt2x2zQO
Yc82jY9liLnFK+8CBjkBJ0rH+p9RD1RTMTjYJnLIrllN05hS6+ZsXQkKCI3I3aZ5udKGLjCB4GSs
9YP69VC39HO3AvZuDddObcA4QiiyTfU93f4mHYvtwa7qUUvHQKoEe47xw0l+NGLu0Q9+FrXNA4/u
6ln/bej/986cmzk9dfJFMoBn138eD9P/iYO78v/Lov//ZlVVP35mdg6I+KfSBjJUDppCDzEC5e72
HSA+fyRLEJLd2zlVQGrwr/x/Xv93/d95/V/1fyUhZkTSEm+dUhkOBLudLFCQS8fI10L2qC5IV1uO
lFiEibJggI/nebu05G+G/yv+Sr1x9cVrAN9A/j9wcNf+86rOn3MAXiAD2Jn+j6ECEKb/h8Z3/f8v
0f6DrYwpmJRtLxhJKQJgRxoDPFZkU0Dx8REJj1v0wGMKB97ippVA52+hftBzO3U48f0YxQx8IByu
TH22Px/WHsC8pApOWczFSmupfVHgtsAz2STW8ZBUgoLJaazV/FLLkwdFHP6CrF13kDvRbDuxWKFQ
iBnwV6GfAX0mN1DooqfDOm+TXA6idqxWR9RSgz+UavFz6ums0yyoQeD2XVhrjrZbekOy4vJIm+gw
qJ4UmdtkEOrxSLcomlaKmPYfx6gmX+Y11JVg6LdOHck4n5ZCr4HO1IkpFch+7kyduOhITp3izf+S
a2naXBsDfZ8tTSRp62ORoPKUAs0HsyPWJBUCTY9PaVxse1wYXDiHfAPw8FkUSMnC3UK9Tp4vDMbh
k3r6B6wxyqVHOfxafx5n9oQTRhD8f0ZNdBiUPsTONQxiVm4Jlzejta+nHPOelQ4w6aKOFJ0llY36
qcccbX0rAo9SA9AUHLIaaOkB89y3bwzW+SvON+HGs1IVN5Q5Mdi3nirGpkybS4aGDQqu/0BRXLWO
0CYVkUW99L59qv9/edsIX8nWajqqp5QgT9d0eA8RGAzVLwDqq9V2tVpgzOD2I9YOs5XaWAp6khXD
DdhlTZ2U00UopRfXJYFVezG3VPBpNOJu0V4+oDZDuFfBRmtQAmF4seGvKq9Rq0yrUYbE69aLnVEp
mel5lVqpiu2D9iHSXVeldkt5pTHvQDaLeQV/ksbft8U8QsHr7+G+5bhEcgBchZlzp18/c+b73j4C
9wJ139xXcCDN7e1iAZrkP/wm2MgNNiyYpsxdg2OGyAX79CTaboR2GCkRSG1NYRpSJ4SayWyQYbwX
xmtuMEXzwb5N729/hDaQL2URCJxdhzjq6HjZDCkvqHQx6DT3aqXbPBY9zRSQaw/rpuk8ffwO09ke
j/ULMci4O9Y1O0bvb9/XI/c49J6X3N3++fZHJq1pR2AixN1y+mFRY1ismIiz098LDvAhsa8vsde9
jeQ0C7b80MlZFZMtBrl9bzIoCv1Q278YW4Ly2ppGa1TXxN/KscKUNJ1dQeRkXFi50CyXovEecAOh
OxbpI/TT01zTOP+ukIvAqBhMGbvqUgVn7keGtWYesN3rFlaJ1nY0zjJ5EpgWEdXD9cT5pHXK21M6
ARFx+I7k8+iPP5VT7mkwtQMlH3O2zZc5i6pxrsgA59wA7mgLLR0zh5CvKWkPIPl2d9BPhVBHd4T+
WdS5y6Y/T5EV874hk4TSREFkuE/7v+YxqVAn8xXeBh52+07K+bR5LKWJkkiIlgyoAXuL0lHkZSwo
GkDYlhB3YrBc87ujsS54R2dqCVuh9fyRCn/fNvIWQkPQTV5TBck02yDLJOGjpgUDu6SNsTSVHvvT
pCIovYcf/S1VRerkQhLGEctiVph0gAdt3ISX961sH8qjvSkW5PBQmoa/xmS43znCo0b0D6fXhcjD
un5L5yLMlLblzvb7TtF7N7HVEief6FxXgtogJfEm0edugItC5HFrmF98IV7GLmeI9ex0W7bPk+W8
Q5nBKEB1Bq3ezAksZsNUWDObbojZTA4SYvRFr3NSocgjKIZ2Fdew1XymQ+LcF5j4xexsQ6Rnms1X
+oo1jVTEp0QEumOg4jPN055jIUJEJImPZVK6T9oXScTsenZ1n67FtjVR3yRKeyDtWu9IvDPFu2ir
GQdwLkRJpVlOQm/Rmla3gDNivquRtVOCmUO6JYbTcjcoIYRlwa2gPL8mSz3FRX15wE12TqwJAd7E
PgQonDp8wlT4t91FLFX/VqiJJh5BEf8hDeZisev6LfyFXroeOL466nrsuud55n/weJQmkhiW6Gya
CyRh2NnZ4ymdpP1Y6cnYQhKnAEco0/A2kT1NwXRA7FPeXZwmllp2vUHXhVwRvdlE9QMvEReEF2Ku
yDAA0Izqd8QWe1+HCggVDNxeZB+4pfPFHwbt+noiCWzuphH+D7H/sZb8Su2/4wezu/bfV3v+adCw
l31/9SX4/wbPf2JsbLf+90s/f/inJqH/LzL881nnPz42UP9t/HB29/xflv3/U23DQIFF7DvPiN3P
KS2oosAgbag9gp+LxdJyfWEBBYiBRBzs581md5KTe+r702/n35o6eW6aTAZdq1GD2Jy2qMHTHa3V
cfmbnsjXaDoXsxPpLzr4piPfoXpFrENbjaBMNJKuk+MUm9A9yK2iCiR8mRI9KIOq/idskCRrKQpO
aL3YDNpZ5HRgUAeERrJ0P9B1WiTP6Yn0JsONv799N2nZ6UiJ0A+SQizWtBh3NZ8/e3Lq9PzrU7PT
86dOnM6PZZ3rR6fO8uWJiayZ6i3j6nhXh/CaAxY1xUnz7rGsGxXl61YSAY1eK4V0Bes/7bGnc+L0
7NzMOYpwzUf5biq1hUYxmgatlHH6fwhsCiaVDNXAa1gVpNEuYcrKDZH8TY1yKUTOAiurax9xTaPQ
XvR77nTPzpw5dXYuD8AY7E+gvwdp8ACvHwNMmGiqiKHRLYHb40yUocdKsMspcVRQQPTQjBoBD9LC
BpLkpGUd1hxKBQpnx4kbjigQZFY+d+rcP5tOq3INA69PEiCNZ81FijeeP3ZiRo7Sv1Ki2uyZhXrD
q1+u+Y1dHeB/Bv9/keG/z6z/d+jwwYH4r+xu/u/L8//vTOu0DcGuwSaUVbtrpLYbWvSdGntY6u5o
wwfoSmrLtp1BSFFdyKGQAKJTgAm4KryGdtEjBYmy1bYiNpfWiiu+8pqFdKz/CfN+47hEw1jKMtYH
Znx0dXJNQeNYfMA8fvu97Q8scWbQ0yZGp8/FovuQcxfH0qqANXHNHLWh3/Vl3eINuSm7CZLJeJqd
l95R9VM3gIH8mcrzFhaolHMh8P4+RCFBZIsPLJMh2iDRBviJ7XLSTL2biymlPFXQVNqr+ZcLuiid
GOLR7CeylpaLcG+wvCDLYZ1IP3JCDNf7Ahawr8Cl5djw1bVNn72ggyu8vxEpcEyqr/9MXvbbtgeM
Oo7pOAmKa/h6Q+XFt2smSW1kdbDxJK/aCjqwFmb2IjM3Nft9j8GMPKauJVYGKTT81epVr1WXJ9EY
jwKdvXuOjX3nNSb1sCHuiS2WqxSDYJey46Zo9Lq1CLsbizgDAOjCteosgTxNVwryaerD0JGqkDTq
lr1TljtOJYLibykXy++lgmh8SQmLiqoHGEimYxNpPNlPNVDy+VkRIeLvioJIeIQdhfd1DL4p7Enu
UlMEkJwPTF2ee32ANh9Z+V12AL1g/K+lw7HBKB1bv30bSOLHA/UWYZGf9P/U/3X/X/ufGT3C+JCo
gmPP9jb3UnzJ2p7gC19vBHcHSjA9FV2No306X28ALbTqpeaYPEVpZT9uV/yWIQKODsNWYPzVNMeT
1sEhD+VToowd7aZQWEjVC9a1fWeSiFxA+wuI/w2/1G40KrXF/EKx2vRT4dfY9/nIdg10Uo5L0RL/
n63ApCmK2YQlbIpFfNjRdhVritsf0N6Rx9QKy9F0dysU8RW4XMU9RfQ9AjasmIOOR9vcdUAhcMaS
2sckhOhpVLQVUf3I8wUS3xxyvLTOR8SpKCswYOPrWlvtEro6J5cInVtStiHILmE/V/g0MRRgCGBH
1SodQBcC/iCmzMRTbYgxgFtOdTHTJHIjkOq1h2xFihxt6LQjD/q6pWQTbbOYudtHuhsJaENmAFRd
o1qg/+uYkgF/rol3cSwxObvmZsg8V9h1uOz+7P7s/uz+7P7s/uz+7P7s/uz+7P7s/uz+7P7s/jzX
z/8PJiso+AC4AQA=
