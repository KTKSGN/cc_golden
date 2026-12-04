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
