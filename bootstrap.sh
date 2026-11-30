#!/usr/bin/env bash
# Установщик окружения Claude Code на Debian 13 / Ubuntu Server 26.04 LTS. Вопросов не задаёт. Сеть не
# трогает: на машине она должна быть готова.
#
#   sudo bash bootstrap.sh [--dry-run] [--os debian|ubuntu]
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
TARGET_OS=""
STAMP="$(date +%Y%m%d-%H%M%S)"
RESULTS=()
FAILS=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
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
  local reply
  while printf '%s [да/нет]: ' "$1" >&2 && IFS= read -r reply; do
    case "${reply,,}" in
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
