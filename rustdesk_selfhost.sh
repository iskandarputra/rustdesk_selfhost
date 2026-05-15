#!/usr/bin/env bash
# rustdesk_selfhost.sh — self-hosted RustDesk server management
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── config ───────────────────────────────────────────────────────────────────
# source .env so CF_RECORD_NAME and friends are available throughout
[ -f .env ] && { set -a; . .env; set +a; }

# docker compose project name is derived from the folder — never hardcoded
COMPOSE_PROJECT="$(basename "$SCRIPT_DIR")"

# ── colour ───────────────────────────────────────────────────────────────────
if [ -t 1 ]; then
  R=$'\e[0m' BOLD=$'\e[1m' DIM=$'\e[2m'
  GRN=$'\e[32m' YLW=$'\e[33m' RED=$'\e[31m'
else
  R= BOLD= DIM= GRN= YLW= RED=
fi

ok()   { printf "  ${GRN}✓${R}  %s\n"     "$*"; }
warn() { printf "  ${YLW}!${R}  %s\n"     "$*"; }
err()  { printf "  ${RED}✗${R}  %s\n"     "$*" >&2; }
info() { printf "  ${DIM}→${R}  %s\n"     "$*"; }
head() { printf "\n${BOLD}%s${R}\n"        "$*"; }

# ── docker ───────────────────────────────────────────────────────────────────
DC=(docker compose)
id -nG 2>/dev/null | tr ' ' '\n' | grep -qx docker || DC=(sudo docker compose)

# ── helpers ──────────────────────────────────────────────────────────────────
require_env() {
  [ -f .env ] || { err ".env missing — run: ./rustdesk_selfhost.sh setup"; exit 1; }
}

is_running() {
  "${DC[@]}" ps 2>/dev/null | grep -q "hbbs.*Up"
}

# returns true if RustDesk ports are occupied but our Docker containers are NOT running
port_conflict() {
  is_running && return 1   # containers own the ports — no conflict
  for port in 21115 21116 21117; do
    ss -tlnH "sport = :$port" 2>/dev/null | grep -q . && return 0
  done
  return 1
}

wait_for_key() {
  local i=0
  while [ ! -f data/id_ed25519.pub ] && [ "$i" -lt 15 ]; do
    sleep 1; ((i++))
  done
}

# ── setup ─────────────────────────────────────────────────────────────────────
cmd_setup() {
  head "RustDesk — first-time setup"

  # dependencies
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    info "Installing Docker..."
    sudo apt-get update -qq
    sudo apt-get install -y docker.io docker-compose-v2 jq curl
    sudo systemctl enable --now docker
    sudo usermod -aG docker "$USER"
    ok "Docker installed"
  else
    ok "Docker"
  fi

  # cloudflare token
  if [ ! -f .env ] || grep -q "replace_with" .env 2>/dev/null; then
    echo
    printf "  Cloudflare API token: "
    read -rs token; echo
    [ -n "$token" ] || { err "Token required"; exit 1; }
    { printf 'CF_API_TOKEN=%s\n' "$token"; grep -v '^CF_API_TOKEN=' .env.example; } > .env
    chmod 600 .env
    unset token
    # reload now that .env exists — makes CF_RECORD_NAME available for the rest of setup
    set -a; . .env; set +a
    ok "Token saved"
  else
    ok "Token"
  fi

  # dns
  info "Syncing DNS..."
  "$SCRIPT_DIR/cf-ddns.sh"
  ok "DNS — ${CF_RECORD_NAME} → $(cat .cf-ddns-last-ip)"

  # ddns timer — service file is generated here so user/path are always correct
  # re-installs automatically if this folder was moved
  if ! systemctl is-active cf-ddns.timer >/dev/null 2>&1; then
    info "Installing DDNS timer..."
    sudo tee /etc/systemd/system/cf-ddns.service > /dev/null <<EOF
[Unit]
Description=Cloudflare DDNS updater — ${CF_RECORD_NAME}
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
User=$USER
WorkingDirectory=$SCRIPT_DIR
ExecStart=$SCRIPT_DIR/cf-ddns.sh
EOF
    sudo cp "$SCRIPT_DIR/systemd/cf-ddns.timer" /etc/systemd/system/
    sudo systemctl daemon-reload
    sudo systemctl enable --now cf-ddns.timer
    ok "DDNS timer (every 5 min)"
  else
    ok "DDNS timer"
  fi

  # containers
  info "Starting containers..."
  prune_stale_containers
  "${DC[@]}" up -d
  wait_for_key
  ok "Containers running"

  # summary
  cmd_status
  local key
  key="$(cat data/id_ed25519.pub 2>/dev/null || echo '<run again in a moment>')"
  printf "  Configure every RustDesk client:\n\n"
  printf "    ID Server  ${BOLD}${CF_RECORD_NAME}${R}\n"
  printf "    Key        ${BOLD}%s${R}\n\n" "$key"
}

# ── up ────────────────────────────────────────────────────────────────────────
prune_stale_containers() {
  for name in hbbs hbbr; do
    if docker inspect "$name" >/dev/null 2>&1; then
      local proj
      proj="$(docker inspect --format '{{ index .Config.Labels "com.docker.compose.project" }}' "$name" 2>/dev/null || true)"
      if [ "$proj" != "$COMPOSE_PROJECT" ]; then
        info "Removing stale container: $name (from old project '$proj')"
        docker rm -f "$name" >/dev/null 2>&1 || sudo docker rm -f "$name" >/dev/null 2>&1 || true
      fi
    fi
  done
}

cmd_up() {
  require_env
  if port_conflict; then
    err "Ports 21115/21116/21117 are occupied by another process"
    warn "Likely cause: RustDesk desktop app running as a service"
    info "Fix: sudo systemctl stop rustdesk && sudo systemctl disable rustdesk"
    info "Then re-run: ./rustdesk_selfhost.sh up"
    exit 1
  fi
  prune_stale_containers
  "${DC[@]}" up -d
  wait_for_key
  cmd_status
}

# ── down ──────────────────────────────────────────────────────────────────────
cmd_down() {
  require_env
  "${DC[@]}" down
  ok "Stopped"
}

# ── restart ───────────────────────────────────────────────────────────────────
cmd_restart() {
  require_env
  "${DC[@]}" down
  "${DC[@]}" up -d
  wait_for_key
  cmd_status
}

# ── update ────────────────────────────────────────────────────────────────────
cmd_update() {
  require_env
  info "Pulling latest image..."
  "${DC[@]}" pull
  "${DC[@]}" up -d
  ok "Updated and restarted"
}

# ── status ────────────────────────────────────────────────────────────────────
cmd_status() {
  head "Status"

  # containers
  "${DC[@]}" ps 2>/dev/null | grep -q "hbbs.*Up" && ok "hbbs" || warn "hbbs  stopped"
  "${DC[@]}" ps 2>/dev/null | grep -q "hbbr.*Up" && ok "hbbr" || warn "hbbr  stopped"

  # port conflict — ports occupied but not by our containers
  if port_conflict; then
    warn "Port conflict — ports 21115/21116/21117 are in use by another process"
    warn "Likely: RustDesk desktop app running as a service (systemctl status rustdesk)"
    warn "Fix:   sudo systemctl stop rustdesk && sudo systemctl disable rustdesk"
  fi

  # ddns timer
  systemctl is-active cf-ddns.timer >/dev/null 2>&1 && ok "DDNS timer" || warn "DDNS timer  not installed"

  # ip vs dns
  local ip dns host
  host="${CF_RECORD_NAME:-<no .env>}"
  ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo '?')"
  dns="$(dig +short A "$host" @1.1.1.1 2>/dev/null | tail -1)"
  if [ "$ip" = "$dns" ] && [ "$ip" != "?" ]; then
    ok "DNS  ${host} → $ip"
  else
    warn "DNS  mismatch — public IP: ${ip}  DNS: ${dns:-unresolved}"
  fi

  # key
  if [ -f data/id_ed25519.pub ]; then
    ok "Key  $(cat data/id_ed25519.pub)"
  else
    warn "Key  not generated — run: ./rustdesk_selfhost.sh up"
  fi

  echo
}

# ── key ───────────────────────────────────────────────────────────────────────
cmd_key() {
  [ -f data/id_ed25519.pub ] || { err "No key yet — run: ./rustdesk_selfhost.sh up"; exit 1; }
  cat data/id_ed25519.pub
}

# ── logs ──────────────────────────────────────────────────────────────────────
cmd_logs() {
  case "${1:-all}" in
    hbbs|hbbr) "${DC[@]}" logs -f --tail 100 "$1" ;;
    ddns)      journalctl -u cf-ddns.service -f -n 50 ;;
    *)         "${DC[@]}" logs -f --tail 100 ;;
  esac
}

# ── nuke ──────────────────────────────────────────────────────────────────────
cmd_nuke() {
  warn "Deletes keypair + database. All clients must be reconfigured."
  printf "  Type 'nuke' to confirm: "
  read -r ans
  [ "$ans" = "nuke" ] || { info "Aborted"; return; }
  "${DC[@]}" down || true
  rm -rf data && mkdir -p data
  ok "Wiped — run './rustdesk_selfhost.sh up' to generate fresh keys"
}

# ── default (no args) ─────────────────────────────────────────────────────────
cmd_default() {
  if [ ! -f .env ] || grep -q "replace_with" .env 2>/dev/null; then
    cmd_setup
  elif ! is_running; then
    info "Server is stopped — starting..."
    cmd_up
  else
    cmd_status
  fi
}

# ── help ──────────────────────────────────────────────────────────────────────
cmd_help() {
  cat <<EOF

  ${BOLD}./rustdesk_selfhost.sh${R}                    auto-detect: setup / start / status
  ${BOLD}./rustdesk_selfhost.sh setup${R}              first-time setup wizard
  ${BOLD}./rustdesk_selfhost.sh up${R}                 start containers
  ${BOLD}./rustdesk_selfhost.sh down${R}               stop containers
  ${BOLD}./rustdesk_selfhost.sh restart${R}            restart containers
  ${BOLD}./rustdesk_selfhost.sh update${R}             pull latest image + restart
  ${BOLD}./rustdesk_selfhost.sh status${R}             health check
  ${BOLD}./rustdesk_selfhost.sh key${R}                print server public key
  ${BOLD}./rustdesk_selfhost.sh logs [hbbs|hbbr|ddns]${R}   tail logs
  ${BOLD}./rustdesk_selfhost.sh nuke${R}               wipe keypair + data ⚠️

EOF
}

# ── dispatch ──────────────────────────────────────────────────────────────────
case "${1:-}" in
  "")              cmd_default ;;
  setup)           cmd_setup ;;
  up|start)        cmd_up ;;
  down|stop)       cmd_down ;;
  restart)         cmd_restart ;;
  update)          cmd_update ;;
  status)          cmd_status ;;
  key)             cmd_key ;;
  logs)            shift; cmd_logs "${1:-}" ;;
  nuke)            cmd_nuke ;;
  help|-h|--help)  cmd_help ;;
  *)               err "Unknown: $1"; cmd_help; exit 1 ;;
esac
