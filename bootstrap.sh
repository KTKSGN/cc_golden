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
