#!/usr/bin/env bash
#
# ilrkn installer
#
#   srvbot  - Telegram bot that reports server state and RKN blocking status
#   xray    - VLESS + xhttp inbound (127.0.0.1, meant to sit behind a tunnel
#             or the bundled nginx TLS endpoint)
#   tunnel  - cloudflared tunnel
#   nginx   - decoy site, /health, ACME webroot and optional TLS termination
#   ufw     - firewall (SSH allowed first, then enabled)
#   fail2ban- sshd jail
#   mtg     - Telegram MTProto proxy (optional, experimental)
#
# Ubuntu 20.04 / 22.04 / 24.04, systemd, root.
# Idempotent, keeps backups of replaced files in /root/backup-*.
#
# Repository: https://github.com/Halvek/ilrkn
#
set -euo pipefail

APP="ilrkn"
APP_VERSION="1.1.0"
REPO_URL="${REPO_URL:-https://github.com/Halvek/ilrkn.git}"

INSTALL_DIR="${INSTALL_DIR:-/opt/srvbot}"
DEPLOY_DIR="${DEPLOY_DIR:-/opt/srvbot-deploy}"
CONF_DIR="${CONF_DIR:-/etc/srvbot}"
CACHE_DIR="${CACHE_DIR:-/var/cache/srvbot}"
STATE_DIR="${STATE_DIR:-/var/lib/srvbot}"
DECOY_DIR="${DECOY_DIR:-/var/www/decoy}"
ACME_DIR="${ACME_DIR:-/var/www/acme}"
DECOY_PORT="${DECOY_PORT:-8081}"
XRAY_PORT="${XRAY_PORT:-8080}"
XRAY_DIR="${XRAY_DIR:-/usr/local/etc/xray}"
SSH_PORT="${SSH_PORT:-22}"
RUN_USER="${RUN_USER:-srvbot}"
LOG_FILE="${LOG_FILE:-/var/log/ilrkn-deploy-$(date +%Y%m%d-%H%M%S).log}"

# Module switches.
DO_BOT=0
DO_XRAY=0
DO_TUNNEL=0
DO_NGINX=0
DO_TLS=0
DO_UFW=0
DO_FAIL2BAN=0
DO_MTG=0
UPDATE_ONLY=0
UNINSTALL=0
DRY_RUN=0
FORCE=0
ASSUME_YES=0
SHOW_HELP=0
WIZARD=0
CHOICE=0

# Parameters (flags or environment).
BOT_TOKEN="${BOT_TOKEN:-}"
BOT_CHAT_ID="${BOT_CHAT_ID:-}"
SERVICES="${SERVICES:-xray,cloudflared,nginx,sshd}"
SERVICES_SET="${SERVICES_SET:-0}"
DOMAIN="${DOMAIN:-}"
EMAIL="${EMAIL:-}"
XRAY_UUID="${XRAY_UUID:-}"
XRAY_PATH="${XRAY_PATH:-}"
CF_TUNNEL_TOKEN="${CF_TUNNEL_TOKEN:-}"
CF_TUNNEL_ID="${CF_TUNNEL_ID:-}"
CF_CREDENTIALS="${CF_CREDENTIALS:-}"
RKN_DOMAIN="${RKN_DOMAIN:-}"
RKN_ORIGIN_IP="${RKN_ORIGIN_IP:-}"
RKN_NODES="${RKN_NODES:-ru2.node.check-host.net,ru3.node.check-host.net,ru4.node.check-host.net,ru5.node.check-host.net}"
MTG_PORT="${MTG_PORT:-443}"

IFS=$' \t\n'

# --------------------------------------------------------------------------- #
# Logging and helpers
# --------------------------------------------------------------------------- #
redact() {
  local line="$*"
  if [ -n "${BOT_TOKEN:-}" ]; then
    line="${line//$BOT_TOKEN/<hidden>}"
  fi
  if [ -n "${CF_TUNNEL_TOKEN:-}" ]; then
    line="${line//$CF_TUNNEL_TOKEN/<hidden>}"
  fi
  printf '%s' "$line"
}

log() {
  local line
  line="$(redact "$*")"
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s %s\n' "$(date '+%H:%M:%S')" "$line" >&2
  else
    printf '%s %s\n' "$(date '+%H:%M:%S')" "$line" | tee -a "$LOG_FILE" >&2
  fi
}

warn() { log "WARN: $*"; }
die() { log "ERROR: $*"; exit 1; }

run() {
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] $*"
    return 0
  fi
  log "+ $*"
  "$@"
}

# Like run(), but never writes the actual argument (a secret) to the log.
run_secret() {
  local label="$1"
  shift
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] $label"
    return 0
  fi
  log "+ $label"
  "$@"
}

need_root() {
  [ "$(id -u)" -eq 0 ] || die "запустите от root (sudo $0 ...)"
}

check_os() {
  [ -r /etc/os-release ] || die "не найден /etc/os-release"
  # shellcheck disable=SC1091
  . /etc/os-release
  [ "${ID:-}" = "ubuntu" ] || die "поддерживается только Ubuntu (найдено: ${ID:-unknown})"
  command -v systemctl >/dev/null 2>&1 || die "требуется systemd"
  case "${VERSION_ID:-}" in
    20.04|22.04|24.04) : ;;
    *) warn "проверено на 20.04/22.04/24.04, у вас ${VERSION_ID:-?} — продолжаю" ;;
  esac
  log "ОС: ${PRETTY_NAME:-Ubuntu} ($(uname -m))"
}

APT_UPDATED=0
apt_install() {
  [ "$#" -gt 0 ] || return 0
  if [ "$APT_UPDATED" = "0" ]; then
    run env DEBIAN_FRONTEND=noninteractive apt-get update -qq
    APT_UPDATED=1
  fi
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
}

backup_file() {
  local path="$1"
  [ -e "$path" ] || return 0
  local dir
  dir="/root/backup-$(date +%Y%m%d-%H%M%S)"
  run mkdir -p "$dir"
  run cp -a "$path" "$dir/"
  log "бэкап: $path -> $dir/"
}

# put_file PATH MODE < content
# Copies stdin to PATH with the given mode, backing up an existing file.
put_file() {
  local path="$1" mode="$2"
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] запись $path (mode $mode)"
    cat >/dev/null
    return 0
  fi
  backup_file "$path"
  local tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  install -D -m "$mode" "$tmp" "$path"
  rm -f "$tmp"
}

gen_uuid() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import uuid; print(uuid.uuid4())'
  else
    cat /proc/sys/kernel/random/uuid
  fi
}

gen_hex() {
  openssl rand -hex "${1:-12}"
}

port_busy() {
  local port="$1"
  ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
}

ask_secret() {
  local var="$1" prompt="$2"
  local current="${!var:-}"
  if [ -n "$current" ]; then
    return 0
  fi
  if [ "$ASSUME_YES" = "1" ] || [ ! -t 0 ]; then
    die "$prompt (передайте флагом или переменной окружения)"
  fi
  local value=""
  read -r -s -p "$prompt: " value
  echo >&2
  printf -v "$var" '%s' "$value"
}

confirm() {
  local prompt="$1"
  if [ "$ASSUME_YES" = "1" ] || [ "$DRY_RUN" = "1" ]; then
    return 0
  fi
  [ -t 0 ] || return 0
  local answer=""
  read -r -p "$prompt [y/N]: " answer
  case "$answer" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

# --------------------------------------------------------------------------- #
# Interactive wizard helpers
# --------------------------------------------------------------------------- #
mask() {
  local value="$1"
  if [ -z "$value" ]; then
    printf ''
    return 0
  fi
  if [ "${#value}" -le 10 ]; then
    printf '********'
  else
    printf '%s…%s' "${value:0:4}" "${value: -4}"
  fi
}

choose() {
  local prompt="$1"
  shift
  local total="$#"
  local index=1 option answer
  printf '\n%s\n' "$prompt" >&2
  for option in "$@"; do
    printf '  %d) %s\n' "$index" "$option" >&2
    index=$((index + 1))
  done
  while :; do
    read -r -p "Выбор [1-$total]: " answer || die "отменено"
    if printf '%s' "$answer" | grep -qE '^[0-9]+$' \
      && [ "$answer" -ge 1 ] && [ "$answer" -le "$total" ]; then
      CHOICE="$answer"
      return 0
    fi
    printf '  введите число от 1 до %s\n' "$total" >&2
  done
}

ask_value() {
  local var="$1" prompt="$2" default="${3:-}"
  local current="${!var:-}"
  if [ -n "$current" ]; then
    return 0
  fi
  local value=""
  if [ -n "$default" ]; then
    read -r -p "$prompt [$default]: " value || die "отменено"
    value="${value:-$default}"
  else
    while :; do
      read -r -p "$prompt: " value || die "отменено"
      if [ -n "$value" ]; then
        break
      fi
      printf '  значение обязательно\n' >&2
    done
  fi
  printf -v "$var" '%s' "$value"
}

ask_optional() {
  local var="$1" prompt="$2"
  if [ -n "${!var:-}" ]; then
    return 0
  fi
  local value=""
  read -r -p "$prompt: " value || die "отменено"
  printf -v "$var" '%s' "$value"
}

ask_port() {
  local var="$1" prompt="$2" default="${3:-22}"
  if [ -n "${!var:-}" ] && [ "${!var}" != "$default" ]; then
    return 0
  fi
  local value=""
  while :; do
    read -r -p "$prompt [$default]: " value || die "отменено"
    value="${value:-$default}"
    if printf '%s' "$value" | grep -qE '^[0-9]+$' \
      && [ "$value" -ge 1 ] && [ "$value" -le 65535 ]; then
      printf -v "$var" '%s' "$value"
      return 0
    fi
    printf '  нужен порт 1-65535\n' >&2
  done
}

ask_domain() {
  if [ -n "$DOMAIN" ]; then
    return 0
  fi
  local value=""
  while :; do
    read -r -p "Домен: " value || die "отменено"
    if printf '%s' "$value" | grep -qE '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$'; then
      DOMAIN="$value"
      return 0
    fi
    printf '  это не похоже на домен\n' >&2
  done
}

ask_token() {
  while :; do
    ask_secret BOT_TOKEN "Токен бота от @BotFather"
    if printf '%s' "$BOT_TOKEN" | grep -qE '^[0-9]{5,}:[A-Za-z0-9_-]{20,}$'; then
      return 0
    fi
    warn "токен не похож на настоящий (ожидается 123456:AA...)"
    BOT_TOKEN=""
  done
}

ask_bot_credentials() {
  ask_token
  ask_optional BOT_CHAT_ID "Chat ID (Enter — пропустить, узнаете через /id)"
}

ask_tunnel() {
  choose "Как подключить туннель?" \
    "Токен (ingress в дашборде Cloudflare)" \
    "tunnel-id + credentials.json (ingress локально)"
  if [ "$CHOICE" = "1" ]; then
    ask_secret CF_TUNNEL_TOKEN "Токен cloudflared"
  else
    ask_value CF_TUNNEL_ID "Tunnel ID"
    ask_value CF_CREDENTIALS "Путь к credentials.json" "/root/credentials.json"
  fi
}

run_wizard() {
  printf '\n' >&2
  log "=== Мастер настройки ==="
  if [ -f "$CONF_DIR/bot.env" ]; then
    log "найдена установка: $CONF_DIR/bot.env"
  fi

  choose "Что делаем?" \
    "Установить бота" \
    "Edge-узел через Cloudflare Tunnel" \
    "Edge-узел с прямым TLS" \
    "Выбрать модули вручную" \
    "Обновить бота" \
    "Удалить приложение"

  case "$CHOICE" in
    1)
      DO_BOT=1
      ask_bot_credentials
      ;;
    2)
      DO_BOT=1; DO_XRAY=1; DO_TUNNEL=1; DO_NGINX=1; DO_UFW=1; DO_FAIL2BAN=1
      ask_domain
      ask_port SSH_PORT "SSH-порт" "22"
      ask_tunnel
      ask_value XRAY_PATH "xhttp path" "/api/v2/$(gen_hex 8)"
      if [ -z "$RKN_DOMAIN" ]; then RKN_DOMAIN="$DOMAIN"; fi
      ask_bot_credentials
      ;;
    3)
      DO_BOT=1; DO_XRAY=1; DO_NGINX=1; DO_TLS=1; DO_UFW=1; DO_FAIL2BAN=1
      ask_domain
      ask_value EMAIL "Email для Let's Encrypt"
      ask_port SSH_PORT "SSH-порт" "22"
      ask_value XRAY_PATH "xhttp path" "/api/v2/$(gen_hex 8)"
      if [ -z "$RKN_DOMAIN" ]; then RKN_DOMAIN="$DOMAIN"; fi
      ask_bot_credentials
      ;;
    4)
      choose "Включить бота?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_BOT=1; fi
      choose "Xray (VLESS+xhttp)?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_XRAY=1; fi
      choose "cloudflared tunnel?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_TUNNEL=1; fi
      choose "nginx (decoy/ACME)?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_NGINX=1; fi
      choose "TLS (Let's Encrypt)?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_TLS=1; fi
      choose "ufw?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_UFW=1; fi
      choose "fail2ban?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_FAIL2BAN=1; fi
      choose "mtg (MTProto)?" "Да" "Нет"; if [ "$CHOICE" = "1" ]; then DO_MTG=1; fi
      if [ "$DO_TLS" = "1" ]; then
        DO_NGINX=1
        ask_domain
        ask_value EMAIL "Email для Let's Encrypt"
      fi
      if [ "$DO_TUNNEL" = "1" ]; then
        ask_domain
        ask_tunnel
      fi
      if [ "$DO_XRAY" = "1" ] && [ "$DO_TLS" != "1" ]; then
        ask_value XRAY_PATH "xhttp path" "/api/v2/$(gen_hex 8)"
      fi
      if [ -z "$RKN_DOMAIN" ]; then RKN_DOMAIN="$DOMAIN"; fi
      if [ "$DO_BOT" = "1" ]; then ask_bot_credentials; fi
      if [ "$DO_UFW" = "1" ]; then ask_port SSH_PORT "SSH-порт" "22"; fi
      ;;
    5)
      UPDATE_ONLY=1
      DO_BOT=1
      ;;
    6)
      UNINSTALL=1
      ;;
  esac

  if [ "$UPDATE_ONLY" = "0" ] && [ "$UNINSTALL" = "0" ]; then
    wizard_summary
  fi
}

wizard_summary() {
  local modules=""
  if [ "$DO_BOT" = "1" ]; then modules="$modules bot"; fi
  if [ "$DO_XRAY" = "1" ]; then modules="$modules xray"; fi
  if [ "$DO_TUNNEL" = "1" ]; then modules="$modules tunnel"; fi
  if [ "$DO_NGINX" = "1" ]; then modules="$modules nginx"; fi
  if [ "$DO_TLS" = "1" ]; then modules="$modules tls"; fi
  if [ "$DO_UFW" = "1" ]; then modules="$modules ufw"; fi
  if [ "$DO_FAIL2BAN" = "1" ]; then modules="$modules fail2ban"; fi
  if [ "$DO_MTG" = "1" ]; then modules="$modules mtg"; fi

  log "--- Сводка ---"
  log "модули:$modules"
  if [ -n "$DOMAIN" ]; then log "домен: $DOMAIN"; fi
  if [ -n "$RKN_DOMAIN" ]; then log "RKN домен: $RKN_DOMAIN"; fi
  if [ -n "$EMAIL" ]; then log "email: $EMAIL"; fi
  log "SSH-порт: $SSH_PORT"
  if [ -n "$BOT_TOKEN" ]; then log "токен бота: $(mask "$BOT_TOKEN")"; fi
  if [ -n "$BOT_CHAT_ID" ]; then log "chat_id: $BOT_CHAT_ID"; fi
  if [ -n "$CF_TUNNEL_TOKEN" ]; then log "tunnel token: $(mask "$CF_TUNNEL_TOKEN")"; fi
  if [ -n "$CF_TUNNEL_ID" ]; then log "tunnel id: $CF_TUNNEL_ID"; fi
  if [ -n "$XRAY_PATH" ]; then log "xray path: $XRAY_PATH"; fi
  confirm "Продолжить?" || die "отменено"
}

usage() {
  cat <<EOF
$APP $APP_VERSION — установка srvbot и edge-стека (Ubuntu)

Использование:
  sudo ./install.sh [модули] [параметры]

Модули (без флагов на терминале запускается мастер настройки):
  --bot              Telegram-бот (server state + /rkn)
  --xray             Xray VLESS+xhttp inbound на 127.0.0.1:$XRAY_PORT
  --tunnel           cloudflared tunnel
  --nginx            decoy-сайт, /health, ACME webroot
  --tls              TLS-сертификат (требует --domain и --nginx)
  --ufw              файрвол (SSH разрешается до включения)
  --fail2ban         jail для sshd
  --mtg              Telegram MTProto proxy (опционально)
  --all              bot + xray + tunnel + nginx + ufw + fail2ban
  --update           обновить файлы бота и перезапустить (без пакетов)
  --uninstall        удалить файлы приложения (пакеты остаются)

Параметры:
  --token=TOKEN        токен бота от @BotFather
  --chat=ID[,ID...]    разрешённые chat_id
  --domain=NAME        домен (для xray/tunnel/nginx/tls/mtg)
  --email=ADDR         email для Let's Encrypt
  --ssh-port=PORT      порт SSH (по умолчанию $SSH_PORT)
  --uuid=UUID          UUID для xray (иначе генерируется)
  --path=/PATH         xhttp path (иначе генерируется)
  --tunnel-token=TOK   токен cloudflared (ingress в дашборде)
  --tunnel-id=ID       id туннеля вместе с --credentials=FILE
  --credentials=FILE   credentials.json для cloudflared
  --rkn-domain=NAME    домен для проверки РКН (по умолчанию = --domain)
  --rkn-ip=IP          origin IP для проверки РКН (иначе определяется сам)
  --services=a,b       список служб для /status
  --decoy-port=PORT    внутренний порт decoy (по умолчанию $DECOY_PORT)
  --xray-port=PORT     внутренний порт xray (по умолчанию $XRAY_PORT)
  --mtg-port=PORT      порт mtg (по умолчанию $MTG_PORT)

Прочее:
  --wizard, -w         мастер настройки (по умолчанию без флагов на TTY)
  --dry-run            показать действия, ничего не менять
  --force, -f          перезаписать существующий bot.env
  --yes, -y            без подтверждений
  -h, --help           эта справка

Примеры:
  sudo ./install.sh --bot --token=123:AAA --chat=123456
  sudo ./install.sh --all --domain=edge.example.com --tunnel-token=... \\
       --token=123:AAA --chat=123456 --rkn-ip=203.0.113.10
  sudo ./install.sh --bot --update
  sudo ./install.sh --tls --domain=example.com --email=me@example.com
EOF
}

# --------------------------------------------------------------------------- #
# Argument parsing
# --------------------------------------------------------------------------- #
while [ "$#" -gt 0 ]; do
  case "$1" in
    --bot) DO_BOT=1 ;;
    --xray) DO_XRAY=1 ;;
    --tunnel) DO_TUNNEL=1 ;;
    --nginx) DO_NGINX=1 ;;
    --tls) DO_TLS=1 ;;
    --ufw) DO_UFW=1 ;;
    --fail2ban) DO_FAIL2BAN=1 ;;
    --mtg) DO_MTG=1 ;;
    --all) DO_BOT=1; DO_XRAY=1; DO_TUNNEL=1; DO_NGINX=1; DO_UFW=1; DO_FAIL2BAN=1 ;;
    --update) UPDATE_ONLY=1 ;;
    --uninstall) UNINSTALL=1 ;;
    --wizard|-w) WIZARD=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --force|-f) FORCE=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    -h|--help) SHOW_HELP=1 ;;
    --token=*) BOT_TOKEN="${1#*=}" ;;
    --chat=*) BOT_CHAT_ID="${1#*=}" ;;
    --domain=*) DOMAIN="${1#*=}" ;;
    --email=*) EMAIL="${1#*=}" ;;
    --ssh-port=*) SSH_PORT="${1#*=}" ;;
    --uuid=*) XRAY_UUID="${1#*=}" ;;
    --path=*) XRAY_PATH="${1#*=}" ;;
    --tunnel-token=*) CF_TUNNEL_TOKEN="${1#*=}" ;;
    --tunnel-id=*) CF_TUNNEL_ID="${1#*=}" ;;
    --credentials=*) CF_CREDENTIALS="${1#*=}" ;;
    --rkn-domain=*) RKN_DOMAIN="${1#*=}" ;;
    --rkn-ip=*) RKN_ORIGIN_IP="${1#*=}" ;;
    --nodes=*) RKN_NODES="${1#*=}" ;;
    --services=*) SERVICES="${1#*=}"; SERVICES_SET=1 ;;
    --decoy-port=*) DECOY_PORT="${1#*=}" ;;
    --xray-port=*) XRAY_PORT="${1#*=}" ;;
    --mtg-port=*) MTG_PORT="${1#*=}" ;;
    *) die "неизвестный параметр: $1 (см. --help)" ;;
  esac
  shift
done

# --------------------------------------------------------------------------- #
# Embedded bot sources
# --------------------------------------------------------------------------- #
write_bot_py() {
  put_file "$INSTALL_DIR/bot.py" 0644 <<'SRVBOT_BOT_PY'
#!/usr/bin/env python3
"""srvbot - Telegram bot that reports server state and RKN blocking status.

Pure Python 3 standard library. Reads its configuration from
/etc/srvbot/bot.env (override with SRVBOT_ENV). Runs in long-polling mode,
so it needs no inbound ports and works behind NAT.

Modes:
  bot.py                run the bot (default)
  bot.py --rkn-check    run one RKN check, log it, notify only on change
  bot.py --selftest     print all report screens to stdout (no Telegram)
"""

import html
import json
import os
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

ENV_FILE = os.environ.get("SRVBOT_ENV", "/etc/srvbot/bot.env")


def load_env(path):
    cfg = {}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for raw in fh:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, val = line.split("=", 1)
                cfg[key.strip()] = val.strip().strip('"').strip("'")
    except OSError:
        pass
    return cfg


CFG = load_env(ENV_FILE)


def cfg(name, default=""):
    return os.environ.get(name) or CFG.get(name) or default


TOKEN = cfg("BOT_TOKEN")
ALLOWED = {x.strip() for x in cfg("ALLOWED_CHAT_IDS").replace(";", ",").split(",") if x.strip()}
SERVICES = [x.strip() for x in cfg("SERVICES", "xray,cloudflared,nginx,sshd").split(",") if x.strip()]
RKN_NOTIFY_ALWAYS = cfg("RKN_NOTIFY_ALWAYS", "0") == "1"

API = "https://api.telegram.org/bot%s/" % TOKEN


# --------------------------------------------------------------------------- #
# Telegram transport
# --------------------------------------------------------------------------- #
def tg(method, **params):
    if not TOKEN:
        raise RuntimeError("BOT_TOKEN is not set")
    data = json.dumps(params).encode("utf-8")
    req = urllib.request.Request(
        API + method, data=data, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=65) as resp:
        return json.loads(resp.read().decode("utf-8"))


def get_updates(offset=None):
    params = {"timeout": 25, "allowed_updates": ["message", "callback_query"]}
    if offset is not None:
        params["offset"] = offset
    return tg("getUpdates", **params).get("result", [])


def send(chat_id, text, keyboard=None):
    params = {
        "chat_id": chat_id,
        "text": text,
        "parse_mode": "HTML",
        "disable_web_page_preview": True,
    }
    if keyboard:
        params["reply_markup"] = keyboard
    try:
        return tg("sendMessage", **params)
    except urllib.error.HTTPError:
        # Never leave the user without an answer if HTML parsing fails.
        params.pop("parse_mode", None)
        params["text"] = _strip_tags(text)
        return tg("sendMessage", **params)


def edit(chat_id, message_id, text, keyboard=None):
    params = {
        "chat_id": chat_id,
        "message_id": message_id,
        "text": text,
        "parse_mode": "HTML",
        "disable_web_page_preview": True,
    }
    if keyboard:
        params["reply_markup"] = keyboard
    try:
        return tg("editMessageText", **params)
    except urllib.error.HTTPError:
        params.pop("parse_mode", None)
        params["text"] = _strip_tags(text)
        return tg("editMessageText", **params)


def _strip_tags(text):
    out = []
    inside = False
    for ch in text:
        if ch == "<":
            inside = True
        elif ch == ">":
            inside = False
        elif not inside:
            out.append(ch)
    return "".join(out)


MENU = [
    [("🖥 Статус", "status"), ("⚙️ CPU", "cpu"), ("🧠 Память", "mem")],
    [("💾 Диск", "disk"), ("🌐 Сеть", "net"), ("🔧 Сервисы", "services")],
    [("⏱ Аптайм", "uptime"), ("📋 Всё", "all"), ("🇷🇺 РКН", "rkn")],
    [("ℹ️ Помощь", "help")],
]

COMMANDS = [
    ("menu", "меню"),
    ("status", "сводка"),
    ("cpu", "процессор"),
    ("mem", "память"),
    ("disk", "диски"),
    ("net", "сеть"),
    ("services", "службы"),
    ("uptime", "аптайм"),
    ("all", "всё сразу"),
    ("rkn", "проверка РКН"),
    ("id", "мой chat_id"),
    ("help", "справка"),
]


def menu_keyboard():
    return {
        "inline_keyboard": [
            [{"text": text, "callback_data": action} for text, action in row]
            for row in MENU
        ]
    }


def screen_keyboard(action):
    return {
        "inline_keyboard": [
            [
                {"text": "🔄 Обновить", "callback_data": action},
                {"text": "⬅️ Меню", "callback_data": "menu"},
            ]
        ]
    }


def set_commands():
    """Register the native Telegram command menu (the "/" button)."""
    try:
        tg("setMyCommands", commands=[
            {"command": name, "description": desc} for name, desc in COMMANDS
        ])
    except Exception as exc:  # noqa: BLE001 - cosmetic, must not block startup
        print("setMyCommands failed: %s" % exc, file=sys.stderr)


# --------------------------------------------------------------------------- #
# System metrics (stdlib only, reads /proc and /sys)
# --------------------------------------------------------------------------- #
def _read(path):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        return fh.read()


def h(value):
    return html.escape(str(value))


def fmt_bytes(num):
    num = float(num)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(num) < 1024 or unit == "TiB":
            if unit == "B":
                return "%d %s" % (num, unit)
            return "%.1f %s" % (num, unit)
        num /= 1024.0
    return "%.1f TiB" % num


def fmt_dur(seconds):
    seconds = int(seconds)
    days, seconds = divmod(seconds, 86400)
    hours, seconds = divmod(seconds, 3600)
    minutes, seconds = divmod(seconds, 60)
    parts = []
    if days:
        parts.append("%dd" % days)
    if hours:
        parts.append("%dh" % hours)
    if minutes:
        parts.append("%dm" % minutes)
    if not parts:
        parts.append("%ds" % seconds)
    return " ".join(parts)


def meminfo():
    info = {}
    for line in _read("/proc/meminfo").splitlines():
        key, _, rest = line.partition(":")
        try:
            info[key] = int(rest.strip().split()[0]) * 1024
        except (IndexError, ValueError):
            continue
    return info


def disk_usage(path="/"):
    st = os.statvfs(path)
    total = st.f_blocks * st.f_frsize
    free = st.f_bavail * st.f_frsize
    used = total - st.f_bfree * st.f_frsize
    return total, used, free


def uptime_seconds():
    try:
        return float(_read("/proc/uptime").split()[0])
    except (OSError, IndexError, ValueError):
        return 0.0


def local_ip():
    sock = None
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.connect(("1.1.1.1", 80))
        return sock.getsockname()[0]
    except OSError:
        return "?"
    finally:
        if sock is not None:
            sock.close()


def default_iface():
    try:
        for line in _read("/proc/net/route").splitlines()[1:]:
            fields = line.split()
            if len(fields) > 2 and fields[1] == "00000000":
                return fields[0]
    except OSError:
        pass
    return None


def net_counters(iface):
    try:
        for line in _read("/proc/net/dev").splitlines()[2:]:
            name, _, data = line.partition(":")
            if name.strip() == iface:
                fields = data.split()
                return int(fields[0]), int(fields[8])
    except (OSError, IndexError, ValueError):
        pass
    return 0, 0


def service_state(name):
    try:
        res = subprocess.run(
            ["systemctl", "is-active", name],
            capture_output=True,
            text=True,
            timeout=5,
        )
        return res.stdout.strip() or "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def top_procs(by="cpu", count=3):
    sort = "-%cpu" if by == "cpu" else "-%mem"
    try:
        res = subprocess.run(
            ["ps", "-eo", "pid=,comm=,%cpu=,%mem=", "--sort=" + sort, "--no-headers"],
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    rows = []
    for line in res.stdout.splitlines()[:count]:
        parts = line.split()
        if len(parts) >= 4:
            rows.append((parts[0], " ".join(parts[1:-2]), parts[-2], parts[-1]))
    return rows


def cpu_model():
    try:
        for line in _read("/proc/cpuinfo").splitlines():
            if line.lower().startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return "CPU"


# --------------------------------------------------------------------------- #
# Report screens
# --------------------------------------------------------------------------- #
def status_text():
    load = os.getloadavg()
    mem = meminfo()
    total = mem.get("MemTotal", 0)
    avail = mem.get("MemAvailable", 0)
    used = total - avail
    swap_total = mem.get("SwapTotal", 0)
    swap_used = swap_total - mem.get("SwapFree", 0)
    disk_total, disk_used, _ = disk_usage("/")
    disk_pct = (disk_used / disk_total * 100) if disk_total else 0
    services = "  ".join(
        "%s %s" % (s, "✅" if service_state(s) == "active" else "❌") for s in SERVICES
    )
    return (
        "🖥 <b>{host}</b> ({ip})\n"
        "Load:   <code>{l1:.2f} {l5:.2f} {l15:.2f}</code>  ({cores} яд.)\n"
        "RAM:    <code>{used} / {total}</code>  swap <code>{swap}</code>\n"
        "Disk:   <code>{du} / {dt}</code>  ({pct:.0f}%)\n"
        "Uptime: <code>{up}</code>\n"
        "Сервисы: {svc}"
    ).format(
        host=h(socket.gethostname()),
        ip=h(local_ip()),
        l1=load[0],
        l5=load[1],
        l15=load[2],
        cores=os.cpu_count() or 1,
        used=fmt_bytes(used),
        total=fmt_bytes(total),
        swap=fmt_bytes(swap_used),
        du=fmt_bytes(disk_used),
        dt=fmt_bytes(disk_total),
        pct=disk_pct,
        up=fmt_dur(uptime_seconds()),
        svc=services,
    )


def cpu_text():
    load = os.getloadavg()
    rows = top_procs("cpu", 3)
    lines = [
        "⚙️ <b>CPU</b>",
        h(cpu_model()),
        "Load: <code>%.2f %.2f %.2f</code> (%d яд.)"
        % (load[0], load[1], load[2], os.cpu_count() or 1),
        "",
        "<b>Топ по CPU:</b>",
    ]
    if not rows:
        lines.append("  нет данных")
    for pid, comm, cpu, mem in rows:
        lines.append(
            "  <code>%s</code> %s — <b>%s%%</b> (mem %s%%)"
            % (h(pid), h(comm[:24]), h(cpu), h(mem))
        )
    return "\n".join(lines)


def mem_text():
    mem = meminfo()
    total = mem.get("MemTotal", 0)
    avail = mem.get("MemAvailable", 0)
    used = total - avail
    pct = (used / total * 100) if total else 0
    swap_total = mem.get("SwapTotal", 0)
    swap_used = swap_total - mem.get("SwapFree", 0)
    rows = top_procs("mem", 3)
    lines = [
        "🧠 <b>Память</b>",
        "Использовано: <code>%s / %s</code> (%.0f%%)"
        % (fmt_bytes(used), fmt_bytes(total), pct),
        "Доступно: <code>%s</code>" % fmt_bytes(avail),
        "Swap: <code>%s / %s</code>" % (fmt_bytes(swap_used), fmt_bytes(swap_total)),
        "",
        "<b>Топ по памяти:</b>",
    ]
    if not rows:
        lines.append("  нет данных")
    for pid, comm, cpu, memp in rows:
        lines.append(
            "  <code>%s</code> %s — <b>%s%%</b> (cpu %s%%)"
            % (h(pid), h(comm[:24]), h(memp), h(cpu))
        )
    return "\n".join(lines)


def disk_text():
    lines = ["💾 <b>Диск</b>"]
    seen = set()
    for mount in ("/", "/var", "/home"):
        try:
            total, used, free = disk_usage(mount)
        except OSError:
            continue
        if mount != "/" and total == 0:
            continue
        key = (total, used)
        if key in seen:
            continue
        seen.add(key)
        pct = (used / total * 100) if total else 0
        lines.append(
            "<code>%s</code> — %s / %s (%.0f%%), свободно %s"
            % (h(mount), fmt_bytes(used), fmt_bytes(total), pct, fmt_bytes(free))
        )
    return "\n".join(lines)


def net_text():
    iface = default_iface() or "?"
    rx, tx = net_counters(iface)
    lines = [
        "🌐 <b>Сеть</b>",
        "IP: <code>%s</code>" % h(local_ip()),
        "Интерфейс: <code>%s</code>" % h(iface),
        "Принято: <code>%s</code>" % fmt_bytes(rx),
        "Отправлено: <code>%s</code>" % fmt_bytes(tx),
    ]
    return "\n".join(lines)


def services_text():
    lines = ["🔧 <b>Сервисы</b>"]
    for name in SERVICES:
        state = service_state(name)
        icon = "✅" if state == "active" else "❌"
        lines.append("%s <code>%s</code> — %s" % (icon, h(name), h(state)))
    return "\n".join(lines)


def uptime_text():
    up = uptime_seconds()
    boot = time.time() - up
    return (
        "⏱ <b>Uptime</b>\n"
        "Работает: <code>%s</code>\n"
        "Загрузка: <code>%s</code>"
        % (fmt_dur(up), time.strftime("%d.%m.%Y %H:%M", time.localtime(boot)))
    )


def help_text():
    return (
        "🤖 <b>srvbot</b> — состояние сервера\n\n"
        "/menu — кнопочное меню\n"
        "/status — сводка\n"
        "/cpu — процессор и топ процессов\n"
        "/mem — память\n"
        "/disk — диски\n"
        "/net — сеть\n"
        "/services — службы\n"
        "/uptime — аптайм\n"
        "/all — всё сразу\n"
        "/rkn — проверка блокировки РКН\n"
        "/id — ваш chat_id\n"
        "/help — эта справка"
    )


def welcome_text():
    return (
        "🤖 <b>srvbot</b>\n"
        "Состояние сервера под рукой.\n\n"
        "Выберите действие кнопкой ниже — или откройте меню команд "
        "кнопкой <b>/</b>."
    )


def all_text():
    return "\n\n".join(
        [status_text(), cpu_text(), mem_text(), disk_text(), net_text(), uptime_text()]
    )


def id_text(chat_id, user):
    return (
        "🪪 <b>Идентификаторы</b>\n"
        "chat_id: <code>%s</code>\n"
        "user_id: <code>%s</code>\n"
        "username: @%s\n\n"
        "Добавьте chat_id в <code>ALLOWED_CHAT_IDS</code> в /etc/srvbot/bot.env"
        % (h(chat_id), h(user.get("id", "?")), h(user.get("username", "—")))
    )


def rkn_screen(use_cache=True):
    try:
        import rkn
    except ImportError:
        return "⚠️ Модуль rkn.py не найден рядом с bot.py"
    try:
        result = rkn.check(use_cache=use_cache)
        return rkn.format_result(result)
    except Exception as exc:  # noqa: BLE001 - report any failure to the user
        return "⚠️ Не удалось проверить РКН: <code>%s</code>" % h(exc)


SCREEN_MAP = {
    "status": status_text,
    "cpu": cpu_text,
    "mem": mem_text,
    "disk": disk_text,
    "net": net_text,
    "services": services_text,
    "uptime": uptime_text,
    "all": all_text,
    "help": help_text,
}


def render(action, use_cache=True):
    if action == "rkn":
        return rkn_screen(use_cache=use_cache)
    func = SCREEN_MAP.get(action)
    if func is None:
        return help_text()
    return func()


# --------------------------------------------------------------------------- #
# Update handling
# --------------------------------------------------------------------------- #
def is_allowed(chat_id):
    return not ALLOWED or str(chat_id) in ALLOWED


def handle_command(chat_id, text, message, user):
    cmd = text.split()[0].split("@")[0].lower().lstrip("/")
    if cmd == "start":
        send(chat_id, welcome_text(), menu_keyboard())
    elif cmd == "menu":
        send(chat_id, "📋 <b>Меню</b>\nВыберите действие:", menu_keyboard())
    elif cmd == "help":
        send(chat_id, help_text(), menu_keyboard())
    elif cmd == "id":
        send(chat_id, id_text(chat_id, user))
    elif cmd == "rkn" or cmd in SCREEN_MAP:
        send(chat_id, render(cmd), screen_keyboard(cmd))
    else:
        send(chat_id, "Неизвестная команда. /menu", menu_keyboard())


def handle_callback(callback):
    callback_id = callback.get("id")
    data = callback.get("data", "")
    message = callback.get("message") or {}
    chat_id = (message.get("chat") or {}).get("id")
    message_id = message.get("message_id")
    try:
        params = {"callback_query_id": callback_id}
        if data == "rkn":
            params["text"] = "Проверяю РКН…"
        tg("answerCallbackQuery", **params)
    except Exception:  # noqa: BLE001 - a stale callback must not kill the loop
        pass
    if chat_id is None or not is_allowed(chat_id):
        return
    if data == "menu":
        edit(chat_id, message_id, "📋 <b>Меню</b>\nВыберите действие:", menu_keyboard())
    elif data == "rkn" or data in SCREEN_MAP:
        edit(chat_id, message_id, render(data), screen_keyboard(data))


def handle_update(update):
    if "callback_query" in update:
        handle_callback(update["callback_query"])
        return
    message = update.get("message") or {}
    chat_id = (message.get("chat") or {}).get("id")
    text = message.get("text") or ""
    user = message.get("from") or {}
    if chat_id is None or not text:
        return
    if not is_allowed(chat_id):
        try:
            send(
                chat_id,
                "⛔ Доступ запрещён.\nВаш chat_id: <code>%s</code>" % h(chat_id),
            )
        except Exception:  # noqa: BLE001
            pass
        return
    if text.startswith("/"):
        handle_command(chat_id, text, message, user)


def rkn_auto():
    for key, value in CFG.items():
        if key.startswith("RKN_"):
            os.environ.setdefault(key, value)
    try:
        import rkn
    except ImportError:
        print("rkn.py not found", file=sys.stderr)
        return 2

    result = rkn.check(use_cache=False)
    rkn.log_result(result)
    verdict = result.get("verdict", "unknown")

    # A failed probe (no data at all) must not trigger a false alarm.
    if verdict == "unknown":
        print("rkn: unknown, skipped notification")
        return 0

    previous = rkn.load_state()
    if previous is None:
        rkn.save_state(result)
        print("rkn: first run, state saved")
        return 0

    changed = previous.get("verdict") != verdict
    if not changed and not RKN_NOTIFY_ALWAYS:
        print("rkn: %s (unchanged)" % verdict)
        return 0

    text = "🔔 <b>Смена статуса РКН</b>\n\n" + rkn.format_result(result)
    targets = ALLOWED if ALLOWED else set()
    if not targets:
        print("rkn: no ALLOWED_CHAT_IDS to notify", file=sys.stderr)
    for chat_id in targets:
        try:
            send(chat_id, text)
        except Exception as exc:  # noqa: BLE001
            print("rkn: failed to notify %s: %s" % (chat_id, exc), file=sys.stderr)
    rkn.save_state(result)
    print("rkn: %s (changed from %s)" % (verdict, previous.get("verdict")))
    return 0


def selftest():
    print("===== STATUS =====")
    print(status_text())
    print("\n===== CPU =====")
    print(cpu_text())
    print("\n===== MEM =====")
    print(mem_text())
    print("\n===== DISK =====")
    print(disk_text())
    print("\n===== NET =====")
    print(net_text())
    print("\n===== SERVICES =====")
    print(services_text())
    print("\n===== UPTIME =====")
    print(uptime_text())
    print("\n===== RKN =====")
    print(rkn_screen(use_cache=False))
    return 0


def main():
    if "--rkn-check" in sys.argv:
        return rkn_auto()
    if "--selftest" in sys.argv:
        return selftest()
    if not TOKEN:
        print("BOT_TOKEN is not set (see /etc/srvbot/bot.env)", file=sys.stderr)
        return 2
    if not ALLOWED:
        print("warning: ALLOWED_CHAT_IDS is empty, bot is open to everyone", file=sys.stderr)

    set_commands()
    offset = None
    backoff = 1
    while True:
        try:
            for update in get_updates(offset):
                offset = update["update_id"] + 1
                try:
                    handle_update(update)
                except Exception as exc:  # noqa: BLE001 - keep serving
                    print("update error: %s" % exc, file=sys.stderr)
            backoff = 1
        except KeyboardInterrupt:
            return 0
        except Exception as exc:  # noqa: BLE001 - network hiccups are normal
            print("poll error: %s (retry in %ss)" % (exc, backoff), file=sys.stderr)
            time.sleep(backoff)
            backoff = min(backoff * 2, 30)


if __name__ == "__main__":
    sys.exit(main())
SRVBOT_BOT_PY
}

write_rkn_py() {
  put_file "$INSTALL_DIR/rkn.py" 0644 <<'SRVBOT_RKN_PY'
#!/usr/bin/env python3
"""RKN blocking check for srvbot.

Two independent signals:
  1. Registry membership via the community mirror antifilter.download
     (domains.lst, ip.lst, allyouneed.lst).
  2. A live request from Russian vantage points through check-host.net.

Pure Python 3 standard library.

Modes:
  rkn.py --refresh   force refresh of the cached registry lists
  rkn.py --check     run a check and print JSON
"""

import ipaddress
import json
import os
import shutil
import sys
import time
import urllib.parse
import urllib.request

ENV_FILE = os.environ.get("SRVBOT_ENV", "/etc/srvbot/bot.env")


def load_env(path):
    cfg = {}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for raw in fh:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, val = line.split("=", 1)
                cfg[key.strip()] = val.strip().strip('"').strip("'")
    except OSError:
        pass
    return cfg


CFG = load_env(ENV_FILE)


def cfg(name, default=""):
    return os.environ.get(name) or CFG.get(name) or default


DOMAIN = cfg("RKN_DOMAIN", "").lower().strip(".")
ORIGIN_IP = cfg("RKN_ORIGIN_IP", "").strip()
NODES = [
    item.strip()
    for item in cfg(
        "RKN_NODES",
        "ru2.node.check-host.net,ru3.node.check-host.net,"
        "ru4.node.check-host.net,ru5.node.check-host.net",
    ).split(",")
    if item.strip()
]
CHECK_HOST = cfg("RKN_CHECK_HOST", "https://check-host.net").rstrip("/")
TCP_HOST = cfg("RKN_TCP_HOST", "").strip()

CACHE_DIR = cfg("SRVBOT_CACHE", "/var/cache/srvbot")
STATE_DIR = cfg("SRVBOT_STATE", "/var/lib/srvbot")
LOG_FILE = cfg("SRVBOT_RKN_LOG", os.path.join(STATE_DIR, "rkn.jsonl"))
CACHE_FILE = os.path.join(CACHE_DIR, "rkn_cache.json")
STATE_FILE = os.path.join(STATE_DIR, "rkn_state.json")
CACHE_TTL = int(cfg("RKN_CACHE_TTL", "60"))
LISTS_TTL = int(cfg("RKN_LISTS_TTL", "86400"))

LISTS = {
    "domains": ("https://antifilter.download/list/domains.lst", "domains.lst"),
    "ips": ("https://antifilter.download/list/ip.lst", "ip.lst"),
    "subnets": ("https://antifilter.download/list/allyouneed.lst", "subnets.lst"),
}

USER_AGENT = "srvbot/1.0 (+https://github.com/Halvek/ilrkn)"


# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
def _ensure_dirs():
    for path in (CACHE_DIR, STATE_DIR):
        try:
            os.makedirs(path, exist_ok=True)
        except OSError:
            pass


def _list_path(name):
    return os.path.join(CACHE_DIR, LISTS[name][1])


def _age(path):
    try:
        return time.time() - os.path.getmtime(path)
    except OSError:
        return float("inf")


def _atomic_write(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(data)
    os.replace(tmp, path)


def _download(url, dest):
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    tmp = dest + ".tmp"
    with urllib.request.urlopen(req, timeout=180) as resp, open(tmp, "wb") as fh:
        shutil.copyfileobj(resp, fh)
    os.replace(tmp, dest)


def refresh_lists(force=False):
    """Download registry lists if missing or older than LISTS_TTL."""
    _ensure_dirs()
    status = {}
    for name, (url, _filename) in LISTS.items():
        dest = _list_path(name)
        fresh = os.path.exists(dest) and _age(dest) < LISTS_TTL
        if fresh and not force:
            status[name] = "cached"
            continue
        try:
            _download(url, dest)
            status[name] = "updated"
        except Exception as exc:  # noqa: BLE001 - keep the old copy on failure
            status[name] = "failed: %s" % exc
    return status


# --------------------------------------------------------------------------- #
# Registry checks
# --------------------------------------------------------------------------- #
def _normalize_domain(value):
    value = value.strip().lower().strip(".")
    if value.startswith("*."):
        value = value[2:]
    if value.startswith("http://") or value.startswith("https://"):
        value = value.split("//", 1)[1]
        value = value.split("/", 1)[0]
    return value.strip(".")


def find_domain(domain):
    path = _list_path("domains")
    if not domain or not os.path.exists(path):
        return None
    target = _normalize_domain(domain)
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                item = _normalize_domain(line)
                if not item or item.startswith("#"):
                    continue
                if item == target or target.endswith("." + item):
                    return item
    except OSError:
        return None
    return None


def find_ip(address):
    if not address:
        return None
    path = _list_path("ips")
    if os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if line.strip() == address:
                        return address
        except OSError:
            pass
    return find_subnet(address)


def find_subnet(address):
    path = _list_path("subnets")
    if not address or not os.path.exists(path):
        return None
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        return None
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                item = line.strip()
                if not item or item.startswith("#"):
                    continue
                try:
                    network = ipaddress.ip_network(item, strict=False)
                except ValueError:
                    continue
                if ip in network:
                    return str(network)
    except OSError:
        return None
    return None


def registry_state():
    hit_domain = find_domain(DOMAIN) if DOMAIN else None
    hit_ip = find_ip(ORIGIN_IP) if ORIGIN_IP else None
    hit_subnet = find_subnet(ORIGIN_IP) if ORIGIN_IP else None
    ages = {}
    for name in LISTS:
        path = _list_path(name)
        ages[name] = int(_age(path)) if os.path.exists(path) else None
    return {
        "domain": hit_domain,
        "ip": hit_ip,
        "subnet": hit_subnet,
        "ages": ages,
    }


# --------------------------------------------------------------------------- #
# Live probe via check-host.net
# --------------------------------------------------------------------------- #
def _probe_url(rid):
    return "%s/check-result/%s" % (CHECK_HOST, rid)


def _start_probe(kind, target):
    query = [("host", target), ("max_nodes", len(NODES))]
    query += [("node", node) for node in NODES]
    url = "%s/%s?%s" % (CHECK_HOST, kind, urllib.parse.urlencode(query))
    req = urllib.request.Request(
        url, headers={"Accept": "application/json", "User-Agent": USER_AGENT}
    )
    with urllib.request.urlopen(req, timeout=20) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    rid = data.get("request_id")
    if not rid:
        raise RuntimeError("check-host did not return request_id")
    return rid


def _collect_probe(rid, timeout=30):
    deadline = time.time() + timeout
    last = {}
    while time.time() < deadline:
        time.sleep(2)
        req = urllib.request.Request(
            _probe_url(rid),
            headers={"Accept": "application/json", "User-Agent": USER_AGENT},
        )
        with urllib.request.urlopen(req, timeout=20) as resp:
            last = json.loads(resp.read().decode("utf-8"))
        if any(value is not None for value in last.values()):
            break
    return last


def _parse_http(value):
    if value is None:
        return {"ok": None, "error": "нет ответа"}
    if not isinstance(value, list) or not value:
        return {"ok": None, "error": "нет ответа"}
    item = value[0]
    if not isinstance(item, list):
        return {"ok": False, "error": str(item)}
    ok = bool(item[0]) if len(item) > 0 else False
    elapsed = item[1] if len(item) > 1 else None
    status = item[2] if len(item) > 2 else ""
    code = item[3] if len(item) > 3 else ""
    if ok:
        return {"ok": True, "time": elapsed, "status": status, "code": code}
    if isinstance(status, dict):
        status = status.get("error", str(status))
    return {"ok": False, "time": elapsed, "error": status or str(item[-1])}


def _parse_tcp(value):
    if value is None:
        return {"ok": None, "error": "нет ответа"}
    if isinstance(value, dict):
        value = [value]
    if not isinstance(value, list) or not value:
        return {"ok": None, "error": "нет ответа"}
    item = value[0]
    # check-host returns {"address": "...", "time": ...} on success and
    # {"error": "..."} on failure.
    if isinstance(item, dict):
        if "error" in item:
            return {"ok": False, "time": item.get("time"), "error": item["error"]}
        return {"ok": True, "time": item.get("time"), "address": item.get("address")}
    if not isinstance(item, list):
        return {"ok": False, "error": str(item)}
    ok = bool(item[0]) if len(item) > 0 else False
    elapsed = item[1] if len(item) > 1 else None
    if ok:
        return {"ok": True, "time": elapsed}
    error = item[2] if len(item) > 2 else "ошибка"
    if isinstance(error, dict):
        error = error.get("error", str(error))
    return {"ok": False, "time": elapsed, "error": error}


def tcp_target():
    """Host:port for the raw TCP probe.

    The origin may not expose 443 at all when it is reachable only through a
    tunnel, so by default we probe the public domain. Set RKN_TCP_HOST to
    override (for example an origin IP with a directly exposed port).
    """
    if TCP_HOST:
        return TCP_HOST
    if DOMAIN:
        return "%s:443" % DOMAIN
    if ORIGIN_IP:
        return "%s:443" % ORIGIN_IP
    return None


def live_state():
    result = {"http": {}, "tcp": {}, "errors": {}}
    if DOMAIN:
        try:
            rid = _start_probe("check-http", "https://%s/health" % DOMAIN)
            for node, value in _collect_probe(rid).items():
                result["http"][node] = _parse_http(value)
        except Exception as exc:  # noqa: BLE001
            result["errors"]["http"] = str(exc)
    target = tcp_target()
    if target:
        try:
            rid = _start_probe("check-tcp", target)
            for node, value in _collect_probe(rid).items():
                result["tcp"][node] = _parse_tcp(value)
        except Exception as exc:  # noqa: BLE001
            result["errors"]["tcp"] = str(exc)
    return result


# --------------------------------------------------------------------------- #
# Verdict
# --------------------------------------------------------------------------- #
def probe_counts(probe):
    """Return (passed, failed) across all probe families."""
    good = 0
    bad = 0
    for family in ("http", "tcp"):
        for value in probe.get(family, {}).values():
            if value.get("ok") is True:
                good += 1
            elif value.get("ok") is False:
                bad += 1
    return good, bad


def compute_verdict(registry, probe):
    if registry.get("domain") or registry.get("ip") or registry.get("subnet"):
        return "registry"
    good, bad = probe_counts(probe)
    known = good + bad
    if known == 0:
        return "unknown"
    if bad == 0:
        return "ok"
    if good == 0:
        return "blocked"
    # A single failing vantage point out of three or more is treated as a
    # local routing anomaly, not a block: check-host nodes differ by network.
    if bad == 1 and known >= 3:
        return "ok"
    return "mixed"


VERDICT_LABELS = {
    "ok": "✅ Признаков блокировки нет",
    "registry": "❌ Есть в реестре РКН",
    "blocked": "❌ Проба из РФ не проходит — похоже на блокировку",
    "mixed": "⚠️ Неоднозначно: часть проверок не проходит",
    "unknown": "⚠️ Не удалось проверить",
}


def check(use_cache=True):
    _ensure_dirs()
    if use_cache and os.path.exists(CACHE_FILE):
        try:
            with open(CACHE_FILE, "r", encoding="utf-8") as fh:
                cached = json.load(fh)
            if time.time() - cached.get("_ts", 0) < CACHE_TTL:
                return cached
        except (OSError, ValueError):
            pass

    refresh_lists(force=False)
    registry = registry_state()
    probe = live_state()
    verdict = compute_verdict(registry, probe)
    result = {
        "ts": time.strftime("%d.%m.%Y %H:%M:%S"),
        "tz": time.strftime("%Z"),
        "domain": DOMAIN,
        "ip": ORIGIN_IP,
        "registry": registry,
        "probe": probe,
        "verdict": verdict,
        "_ts": time.time(),
    }
    try:
        _atomic_write(CACHE_FILE, json.dumps(result))
    except OSError:
        pass
    return result


# --------------------------------------------------------------------------- #
# Rendering / persistence
# --------------------------------------------------------------------------- #
def _short_node(node):
    name = node.replace(".node.check-host.net", "")
    labels = {"ru1": "RU-1", "ru2": "RU-2", "ru3": "RU-3", "ru4": "RU-4", "ru5": "RU-5"}
    return labels.get(name, name)


def _fmt_time(value):
    if value is None:
        return "—"
    try:
        return "%.2fs" % float(value)
    except (TypeError, ValueError):
        return "—"


def _age_text(seconds):
    if seconds is None:
        return "нет файла"
    if seconds < 3600:
        return "%d мин назад" % (seconds // 60)
    if seconds < 86400:
        return "%d ч назад" % (seconds // 3600)
    return "%d дн назад" % (seconds // 86400)


def format_result(result):
    registry = result.get("registry") or {}
    probe = result.get("probe") or {}
    lines = [
        "🇷🇺 <b>Проверка РКН</b> · %s %s"
        % (result.get("ts", "?"), result.get("tz", "")),
        "",
    ]

    ages = registry.get("ages") or {}
    ages_text = ", ".join(
        "%s: %s" % (name, _age_text(ages.get(name))) for name in ("domains", "ips", "subnets")
    )
    lines.append("<b>Реестр</b> (antifilter)")
    lines.append("<i>%s</i>" % ages_text)
    if result.get("domain"):
        hit = registry.get("domain")
        lines.append(
            "  домен <code>%s</code> %s"
            % (result["domain"], "❌ есть (%s)" % hit if hit else "✅ нет")
        )
    if result.get("ip"):
        hit = registry.get("ip") or registry.get("subnet")
        lines.append(
            "  IP <code>%s</code> %s"
            % (result["ip"], "❌ есть (%s)" % hit if hit else "✅ нет")
        )

    lines.append("")
    lines.append("<b>Проба из РФ</b> (check-host.net)")
    http = probe.get("http") or {}
    tcp = probe.get("tcp") or {}
    if http:
        for node in sorted(http):
            value = http[node]
            if value.get("ok") is None:
                lines.append("  %s ⚠️ нет ответа" % _short_node(node))
            elif value.get("ok"):
                lines.append(
                    "  %s ✅ HTTP %s · %s"
                    % (_short_node(node), value.get("code", "?"), _fmt_time(value.get("time")))
                )
            else:
                lines.append(
                    "  %s ❌ %s"
                    % (_short_node(node), value.get("error", "ошибка"))
                )
    if tcp:
        for node in sorted(tcp):
            value = tcp[node]
            if value.get("ok") is None:
                lines.append("  %s ⚠️ TCP нет ответа" % _short_node(node))
            elif value.get("ok"):
                lines.append("  %s ✅ TCP 443 · %s" % (_short_node(node), _fmt_time(value.get("time"))))
            else:
                lines.append("  %s ❌ TCP %s" % (_short_node(node), value.get("error", "ошибка")))
    if not http and not tcp:
        lines.append("  ⚠️ нет данных (check-host недоступен)")

    lines.append("")
    verdict = result.get("verdict", "unknown")
    lines.append("<b>Вердикт:</b> %s" % VERDICT_LABELS.get(verdict, verdict))
    good, bad = probe_counts(probe)
    if verdict == "ok" and bad:
        lines.append(
            "<i>⚠️ %d из %d проверок не прошли — единичная особенность узла, "
            "не блокировка.</i>" % (bad, good + bad)
        )
    elif verdict == "mixed":
        lines.append(
            "<i>Часть узлов не проходит — возможно, блокировка у отдельных "
            "операторов.</i>"
        )
    return "\n".join(lines)


def log_result(result):
    try:
        _ensure_dirs()
        record = {
            "ts": result.get("ts"),
            "verdict": result.get("verdict"),
            "domain": result.get("domain"),
            "ip": result.get("ip"),
            "registry": {
                "domain": (result.get("registry") or {}).get("domain"),
                "ip": (result.get("registry") or {}).get("ip"),
                "subnet": (result.get("registry") or {}).get("subnet"),
            },
        }
        with open(LOG_FILE, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(record, ensure_ascii=False) + "\n")
    except OSError:
        pass


def load_state():
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


def save_state(result):
    try:
        _ensure_dirs()
        _atomic_write(
            STATE_FILE,
            json.dumps({"verdict": result.get("verdict"), "ts": result.get("ts")}),
        )
    except OSError:
        pass


def main():
    if "--refresh" in sys.argv:
        for name, state in refresh_lists(force=True).items():
            print("%s: %s" % (name, state))
        return 0
    if "--check" in sys.argv:
        print(json.dumps(check(use_cache=False), ensure_ascii=False, indent=2))
        return 0
    print("usage: rkn.py [--refresh|--check]", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
SRVBOT_RKN_PY
}

# --------------------------------------------------------------------------- #
# Bot module
# --------------------------------------------------------------------------- #
write_bot_units() {
  put_file "/etc/systemd/system/srvbot.service" 0644 <<EOF
[Unit]
Description=srvbot Telegram server-state bot
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$RUN_USER
Group=$RUN_USER
ExecStart=/usr/bin/python3 $INSTALL_DIR/bot.py
Restart=always
RestartSec=5
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONDONTWRITEBYTECODE=1
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$CACHE_DIR $STATE_DIR

[Install]
WantedBy=multi-user.target
EOF

  put_file "/etc/systemd/system/srvbot-lists.service" 0644 <<EOF
[Unit]
Description=srvbot refresh RKN registry lists
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=$RUN_USER
Group=$RUN_USER
ExecStart=/usr/bin/python3 $INSTALL_DIR/rkn.py --refresh
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONDONTWRITEBYTECODE=1
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$CACHE_DIR
EOF

  put_file "/etc/systemd/system/srvbot-lists.timer" 0644 <<'EOF'
[Unit]
Description=Refresh RKN registry lists daily

[Timer]
OnCalendar=*-*-* 04:17:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF

  put_file "/etc/systemd/system/srvbot-rkn.service" 0644 <<EOF
[Unit]
Description=srvbot automatic RKN check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=$RUN_USER
Group=$RUN_USER
ExecStart=/usr/bin/python3 $INSTALL_DIR/bot.py --rkn-check
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONDONTWRITEBYTECODE=1
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$CACHE_DIR $STATE_DIR
EOF

  put_file "/etc/systemd/system/srvbot-rkn.timer" 0644 <<'EOF'
[Unit]
Description=Run RKN check every 6 hours

[Timer]
OnCalendar=*-*-* 00,06,12,18:07:00
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

write_bot_env() {
  local path="$CONF_DIR/bot.env"
  if [ -f "$path" ] && [ "$FORCE" != "1" ]; then
    log "сохраняю существующий $path (--force чтобы перезаписать)"
    return 0
  fi
  ask_secret BOT_TOKEN "Токен бота от @BotFather"
  if ! printf '%s' "$BOT_TOKEN" | grep -qE '^[0-9]{5,}:[A-Za-z0-9_-]{20,}$'; then
    warn "токен не похож на стандартный (продолжаю)"
  fi
  [ -n "$RKN_DOMAIN" ] || RKN_DOMAIN="$DOMAIN"
  if [ -z "$RKN_NODES" ]; then RKN_NODES="ru2.node.check-host.net,ru3.node.check-host.net,ru4.node.check-host.net,ru5.node.check-host.net"; fi

  put_file "$path" 0640 <<EOF
# srvbot configuration, generated by install.sh
# Do not commit this file.
BOT_TOKEN=$BOT_TOKEN
ALLOWED_CHAT_IDS=$BOT_CHAT_ID
SERVICES=$SERVICES
RKN_DOMAIN=$RKN_DOMAIN
RKN_ORIGIN_IP=$RKN_ORIGIN_IP
RKN_NODES=$RKN_NODES
RKN_NOTIFY_ALWAYS=0
EOF
  if [ "$DRY_RUN" = "0" ]; then
    chown "root:$RUN_USER" "$path"
    chmod 0640 "$path"
  fi
}

install_bot() {
  log "=== Telegram bot ==="
  if [ "$UPDATE_ONLY" = "1" ]; then
    id -u "$RUN_USER" >/dev/null 2>&1 || die "бот не установлен (нет пользователя $RUN_USER); запустите без --update"
    write_bot_py
    write_rkn_py
    write_bot_units
    run systemctl daemon-reload
    run systemctl restart srvbot.service
    log "бот обновлён: $( [ "$DRY_RUN" = 0 ] && systemctl is-active srvbot.service || echo dry-run )"
    return 0
  fi

  apt_install python3 curl ca-certificates
  if ! id -u "$RUN_USER" >/dev/null 2>&1; then
    run useradd --system --home-dir "$STATE_DIR" --shell /usr/sbin/nologin --user-group "$RUN_USER"
  fi
  run install -d -m 0755 "$INSTALL_DIR" "$CONF_DIR"
  run install -d -m 0750 -o "$RUN_USER" -g "$RUN_USER" "$CACHE_DIR" "$STATE_DIR"

  write_bot_py
  write_rkn_py
  write_bot_env
  write_bot_units

  if [ "$DRY_RUN" = "0" ]; then
    systemctl daemon-reload
    systemctl enable srvbot.service
    systemctl enable srvbot-lists.timer
    systemctl enable srvbot-rkn.timer
    systemctl restart srvbot.service
    systemctl start srvbot-lists.timer
    systemctl start srvbot-rkn.timer
    # Prime the registry cache in the background; failure is not fatal.
    systemctl start srvbot-lists.service || true
    log "bot: $(systemctl is-active srvbot.service)"
  fi
}

# --------------------------------------------------------------------------- #
# Xray module
# --------------------------------------------------------------------------- #
install_xray() {
  log "=== Xray ==="
  apt_install curl unzip ca-certificates
  if ! command -v xray >/dev/null 2>&1; then
    if [ "$DRY_RUN" = "1" ]; then
      log "[dry-run] установка xray-core"
    else
      bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
    fi
  fi
  [ -n "$XRAY_UUID" ] || XRAY_UUID="$(gen_uuid)"
  [ -n "$XRAY_PATH" ] || XRAY_PATH="/api/v2/$(gen_hex 12)"
  local host="${DOMAIN:-localhost}"

  run install -d -m 0755 "$XRAY_DIR"
  put_file "$XRAY_DIR/config.json" 0644 <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": $XRAY_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$XRAY_UUID", "flow": "" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "path": "$XRAY_PATH",
          "host": "$host",
          "mode": "auto"
        }
      },
      "sniffing": { "enabled": false }
    }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" } ]
}
EOF

  if [ "$DRY_RUN" = "0" ]; then
    xray -test -config "$XRAY_DIR/config.json" || die "xray: проверка конфига не прошла"
  fi
  run systemctl enable xray
  run systemctl restart xray
  log "xray: 127.0.0.1:$XRAY_PORT, path $XRAY_PATH"
}

# --------------------------------------------------------------------------- #
# cloudflared module
# --------------------------------------------------------------------------- #
install_tunnel() {
  log "=== cloudflared tunnel ==="
  apt_install curl gnupg ca-certificates
  if ! command -v cloudflared >/dev/null 2>&1; then
    if [ "$DRY_RUN" = "1" ]; then
      log "[dry-run] установка cloudflared"
    else
      install -d -m 0755 /usr/share/keyrings
      curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
        -o /usr/share/keyrings/cloudflare-main.gpg
      echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
        >/etc/apt/sources.list.d/cloudflared.list
      APT_UPDATED=0
      apt_install cloudflared
    fi
  fi

  if [ -n "$CF_TUNNEL_TOKEN" ]; then
    run_secret "cloudflared service install <token>" cloudflared service install "$CF_TUNNEL_TOKEN"
    log "cloudflared: сервис по токену; ingress настраивается в дашборде Cloudflare"
    log "  направьте $DOMAIN$XRAY_PATH -> http://127.0.0.1:$XRAY_PORT"
    log "  остальной $DOMAIN -> http://127.0.0.1:$DECOY_PORT"
  elif [ -n "$CF_TUNNEL_ID" ] && [ -n "$CF_CREDENTIALS" ]; then
    [ -r "$CF_CREDENTIALS" ] || die "нет файла credentials: $CF_CREDENTIALS"
    [ -n "$DOMAIN" ] || die "--tunnel-id требует --domain"
    run install -d -m 0700 /etc/cloudflared
    put_file /etc/cloudflared/config.yml 0644 <<EOF
tunnel: $CF_TUNNEL_ID
credentials-file: $CF_CREDENTIALS

ingress:
  - hostname: $DOMAIN
    path: ${XRAY_PATH:-/api/v2}
    service: http://127.0.0.1:$XRAY_PORT
  - hostname: $DOMAIN
    service: http://127.0.0.1:$DECOY_PORT
  - service: http_status:404
EOF
    put_file /etc/systemd/system/cloudflared-custom.service 0644 <<EOF
[Unit]
Description=cloudflared tunnel (custom ingress)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/cloudflared --no-autoupdate --config /etc/cloudflared/config.yml tunnel run
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF
    run systemctl daemon-reload
    run systemctl enable --now cloudflared-custom.service
  else
    die "--tunnel требует --tunnel-token, либо --tunnel-id вместе с --credentials"
  fi
}

# --------------------------------------------------------------------------- #
# nginx module
# --------------------------------------------------------------------------- #
write_decoy_site() {
  put_file "$DECOY_DIR/index.html" 0644 <<'EOF'
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>API</title>
<style>body{font-family:system-ui,sans-serif;max-width:40rem;margin:4rem auto;padding:0 1rem;color:#222}code{background:#f3f3f3;padding:.1rem .3rem;border-radius:3px}</style>
</head>
<body>
<h1>edge-api</h1>
<p>Service is running. Health endpoint: <code>/health</code>.</p>
</body>
</html>
EOF

  put_file "/etc/nginx/sites-available/decoy" 0644 <<EOF
server {
    listen 127.0.0.1:$DECOY_PORT;
    server_name _;
    root $DECOY_DIR;
    index index.html;
    charset utf-8;
    server_tokens off;

    location = /health {
        default_type application/json;
        return 200 '{"status":"ok","service":"ilrkn"}';
    }

    location / {
        try_files \$uri \$uri/ /index.html;
        error_page 405 =200 /index.html;
    }
}
EOF

  if [ "$DO_TLS" = "1" ]; then
    put_file "/etc/nginx/sites-available/ilrkn-http" 0644 <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN:-_};
    server_tokens off;

    location /.well-known/acme-challenge/ {
        root $ACME_DIR;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
  else
    put_file "/etc/nginx/sites-available/ilrkn-http" 0644 <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN:-_};
    server_tokens off;

    location /.well-known/acme-challenge/ {
        root $ACME_DIR;
    }

    location / {
        proxy_pass http://127.0.0.1:$DECOY_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
    }
}
EOF
  fi
}

write_https_site() {
  local cert="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  [ -f "$cert" ] || return 0
  local xray_loc=""
  if [ "$DO_XRAY" = "1" ] && [ -n "$XRAY_PATH" ]; then
    xray_loc="    location = $XRAY_PATH {
        proxy_pass http://127.0.0.1:$XRAY_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_buffering off;
        proxy_read_timeout 3600s;
    }"
  fi
  put_file "/etc/nginx/sites-available/ilrkn-tls" 0644 <<EOF
server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $DOMAIN;
    server_tokens off;

    ssl_certificate $cert;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    location = /health {
        default_type application/json;
        return 200 '{"status":"ok"}';
    }

$xray_loc

    location / {
        proxy_pass http://127.0.0.1:$DECOY_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
    }
}
EOF
}

install_nginx() {
  log "=== nginx ==="
  apt_install nginx
  run install -d -m 0755 "$DECOY_DIR" "$ACME_DIR"
  write_decoy_site
  if [ "$DRY_RUN" = "0" ]; then
    ln -sf /etc/nginx/sites-available/decoy /etc/nginx/sites-enabled/decoy
    ln -sf /etc/nginx/sites-available/ilrkn-http /etc/nginx/sites-enabled/ilrkn-http
    rm -f /etc/nginx/sites-enabled/default
    nginx -t || die "nginx: проверка конфига не прошла"
    systemctl enable nginx
    systemctl reload-or-restart nginx
  fi
}

install_tls() {
  [ -n "$DOMAIN" ] || die "--tls требует --domain"
  log "=== TLS (Let's Encrypt, $DOMAIN) ==="
  apt_install certbot
  [ -n "$EMAIL" ] || EMAIL="admin@$DOMAIN"
  if [ ! -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]; then
    run certbot certonly --webroot -w "$ACME_DIR" -d "$DOMAIN" \
      --non-interactive --agree-tos --email "$EMAIL" --keep-until-expiring
  else
    log "сертификат уже есть"
  fi
  write_https_site
  if [ "$DRY_RUN" = "0" ]; then
    ln -sf /etc/nginx/sites-available/ilrkn-tls /etc/nginx/sites-enabled/ilrkn-tls
    nginx -t || die "nginx: проверка конфига с TLS не прошла"
    systemctl reload nginx
  fi
}

# --------------------------------------------------------------------------- #
# ufw / fail2ban / mtg
# --------------------------------------------------------------------------- #
install_ufw() {
  log "=== ufw ==="
  apt_install ufw
  if ! confirm "Включить ufw? SSH-порт $SSH_PORT будет разрешён первым."; then
    warn "ufw: пропущено"
    return 0
  fi
  run ufw default deny incoming
  run ufw default allow outgoing
  run ufw allow "$SSH_PORT/tcp"
  if [ "$DO_TLS" = "1" ]; then
    run ufw allow 80/tcp
    run ufw allow 443/tcp
  elif [ "$DO_NGINX" = "1" ] && [ "$DO_TUNNEL" != "1" ]; then
    run ufw allow 80/tcp
  fi
  if [ "$DO_MTG" = "1" ]; then
    run ufw allow "$MTG_PORT/tcp"
  fi
  run ufw --force enable
  run ufw status verbose
}

install_fail2ban() {
  log "=== fail2ban ==="
  apt_install fail2ban
  put_file "/etc/fail2ban/jail.local" 0644 <<EOF
[DEFAULT]
backend = systemd
bantime = 1h
findtime = 10m
maxretry = 5
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
port = $SSH_PORT
EOF
  if [ "$DRY_RUN" = "0" ]; then
    fail2ban-client -t >/dev/null 2>&1 || warn "fail2ban: проверка конфига вернула ошибку"
    systemctl enable fail2ban
    systemctl restart fail2ban
  fi
}

install_mtg() {
  log "=== mtg (экспериментально) ==="
  apt_install curl tar
  local arch
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "mtg: неподдерживаемая архитектура $(uname -m)" ;;
  esac
  [ -n "$DOMAIN" ] || die "--mtg требует --domain"
  if ! command -v mtg >/dev/null 2>&1; then
    if [ "$DRY_RUN" = "1" ]; then
      log "[dry-run] установка mtg"
    else
      local url
      url="$(curl -fsSL https://api.github.com/repos/9seconds/mtg/releases/latest \
        | grep -oE "https://[^\"]*linux-${arch}[^\"]*\\.tar\\.gz" | head -1)"
      [ -n "$url" ] || die "mtg: не удалось найти релиз для $arch"
      local tmp
      tmp="$(mktemp -d)"
      curl -fsSL "$url" -o "$tmp/mtg.tar.gz"
      tar -xzf "$tmp/mtg.tar.gz" -C "$tmp"
      local bin
      bin="$(find "$tmp" -maxdepth 3 -type f -name mtg | head -1)"
      [ -n "$bin" ] || die "mtg: бинарник не найден в архиве"
      install -m 0755 "$bin" /usr/local/bin/mtg
      rm -rf "$tmp"
    fi
  fi
  local secret
  secret="$(gen_hex 16)"
  put_file "/etc/mtg.toml" 0644 <<EOF
secret = "$secret"
bind-to = "0.0.0.0:$MTG_PORT"
prefer-ip = "prefer-ipv4"
EOF
  if [ -n "$RKN_ORIGIN_IP" ]; then
    if [ "$DRY_RUN" = "0" ]; then
      printf 'public-ipv4 = "%s"\n' "$RKN_ORIGIN_IP" >>/etc/mtg.toml
    fi
  fi
  put_file "/etc/systemd/system/mtg.service" 0644 <<EOF
[Unit]
Description=mtg MTProto proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/mtg run /etc/mtg.toml
Restart=always
RestartSec=5
DynamicUser=yes
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
  run systemctl daemon-reload
  run systemctl enable --now mtg.service
  log "mtg: секрет $secret (порт $MTG_PORT)"
}

# --------------------------------------------------------------------------- #
# Uninstall
# --------------------------------------------------------------------------- #
uninstall() {
  log "=== удаление ==="
  if ! confirm "Удалить файлы $APP (пакеты останутся)?"; then
    die "отменено"
  fi
  local unit
  for unit in srvbot.service srvbot-lists.timer srvbot-rkn.timer \
              srvbot-lists.service srvbot-rkn.service mtg.service \
              cloudflared-custom.service; do
    if systemctl list-unit-files "$unit" >/dev/null 2>&1; then
      run systemctl disable --now "$unit" || true
    fi
  done
  run rm -f /etc/systemd/system/srvbot.service /etc/systemd/system/srvbot-lists.service \
    /etc/systemd/system/srvbot-lists.timer /etc/systemd/system/srvbot-rkn.service \
    /etc/systemd/system/srvbot-rkn.timer /etc/systemd/system/mtg.service \
    /etc/systemd/system/cloudflared-custom.service
  run rm -f /etc/nginx/sites-enabled/decoy /etc/nginx/sites-enabled/ilrkn-http \
    /etc/nginx/sites-enabled/ilrkn-tls /etc/nginx/sites-available/decoy \
    /etc/nginx/sites-available/ilrkn-http /etc/nginx/sites-available/ilrkn-tls
  run systemctl daemon-reload
  run rm -rf "$INSTALL_DIR" "$CONF_DIR" "$CACHE_DIR" "$STATE_DIR" "$DECOY_DIR"
  log "готово: файлы приложения удалены"
}

# --------------------------------------------------------------------------- #
# Summary
# --------------------------------------------------------------------------- #
summary() {
  log "=== Готово ==="
  if [ "$DRY_RUN" = "1" ]; then
    log "(dry-run: изменения не применялись)"
    return 0
  fi
  local unit
  for unit in srvbot.service xray.service cloudflared.service \
              cloudflared-custom.service nginx.service fail2ban.service mtg.service; do
    if systemctl list-unit-files "$unit" >/dev/null 2>&1; then
      log "$unit: $(systemctl is-active "$unit" 2>/dev/null || echo unknown)"
    fi
  done
  if [ "$DO_XRAY" = "1" ]; then
    log "xray uuid: $XRAY_UUID"
    log "xray path: $XRAY_PATH"
    if [ -n "$DOMAIN" ]; then
      local quoted
      quoted="$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1], safe=""))' "$XRAY_PATH" 2>/dev/null || echo "$XRAY_PATH")"
      log "VLESS: vless://$XRAY_UUID@$DOMAIN:443?encryption=none&security=tls&sni=$DOMAIN&type=xhttp&path=$quoted&mode=auto#ilrkn"
    fi
  fi
  log "лог установки: $LOG_FILE"
}

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #
main() {
  if [ "$SHOW_HELP" = "1" ]; then
    usage
    exit 0
  fi
  need_root
  check_os
  log "$APP $APP_VERSION | лог: $LOG_FILE"

  local interactive=0
  if [ -t 0 ] && [ -t 1 ]; then
    interactive=1
  fi
  local no_modules=0
  if [ "$DO_BOT$DO_XRAY$DO_TUNNEL$DO_NGINX$DO_TLS$DO_UFW$DO_FAIL2BAN$DO_MTG" = "00000000" ]; then
    no_modules=1
  fi

  # No module flags on a terminal: start the wizard. --wizard forces it.
  if [ "$WIZARD" = "0" ] && [ "$no_modules" = "1" ] && [ "$interactive" = "1" ] \
    && [ "$UPDATE_ONLY" = "0" ] && [ "$UNINSTALL" = "0" ]; then
    WIZARD=1
  fi
  if [ "$WIZARD" = "1" ] && [ "$UPDATE_ONLY" = "0" ] && [ "$UNINSTALL" = "0" ]; then
    run_wizard
  fi

  if [ "$UNINSTALL" = "1" ]; then
    uninstall
    exit 0
  fi

  if [ "$UPDATE_ONLY" = "1" ]; then
    install_bot
    summary
    exit 0
  fi

  if [ "$DO_BOT$DO_XRAY$DO_TUNNEL$DO_NGINX$DO_TLS$DO_UFW$DO_FAIL2BAN$DO_MTG" = "00000000" ]; then
    die "не выбрано ни одного модуля: запустите мастер (--wizard) или укажите --bot/--all"
  fi

  # --tls needs nginx; --all deliberately does not enable TLS (tunnel already
  # terminates TLS at the Cloudflare edge).
  if [ "$DO_TLS" = "1" ]; then
    DO_NGINX=1
    [ -n "$DOMAIN" ] || die "--tls требует --domain"
  fi
  if [ "$DO_TUNNEL" = "1" ]; then
    [ -n "$CF_TUNNEL_TOKEN" ] || { [ -n "$CF_TUNNEL_ID" ] && [ -n "$CF_CREDENTIALS" ]; } \
      || die "--tunnel требует --tunnel-token, либо --tunnel-id вместе с --credentials"
  fi

  # Secrets must exist before nginx renders the xhttp location.
  if [ "$DO_XRAY" = "1" ]; then
    [ -n "$XRAY_UUID" ] || XRAY_UUID="$(gen_uuid)"
    [ -n "$XRAY_PATH" ] || XRAY_PATH="/api/v2/$(gen_hex 12)"
  fi

  if [ "$DO_BOT" = "1" ] && [ -z "$RKN_ORIGIN_IP" ]; then
    RKN_ORIGIN_IP="$(curl -fsS -m 6 https://api.ipify.org 2>/dev/null || true)"
    [ -n "$RKN_ORIGIN_IP" ] && log "RKN: origin IP определён как $RKN_ORIGIN_IP"
  fi

  if [ "$DO_NGINX" = "1" ] && port_busy 80; then
    warn "порт 80 уже занят — nginx может не запуститься"
  fi
  if [ "$DO_XRAY" = "1" ] && port_busy "$XRAY_PORT"; then
    die "порт $XRAY_PORT уже занят (задайте --xray-port=...)"
  fi

  if [ "$DO_NGINX" = "1" ]; then install_nginx; fi
  if [ "$DO_TLS" = "1" ]; then install_tls; fi
  if [ "$DO_XRAY" = "1" ]; then install_xray; fi
  if [ "$DO_TUNNEL" = "1" ]; then install_tunnel; fi
  if [ "$DO_UFW" = "1" ]; then install_ufw; fi
  if [ "$DO_FAIL2BAN" = "1" ]; then install_fail2ban; fi
  if [ "$DO_MTG" = "1" ]; then install_mtg; fi
  if [ "$DO_BOT" = "1" ]; then install_bot; fi

  summary
}

main "$@"
