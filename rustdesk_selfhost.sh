#!/usr/bin/env bash
# rustdesk_selfhost.sh — self-hosted RustDesk server management
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── config ───────────────────────────────────────────────────────────────────
# source .env so CF_RECORD_NAME and friends are available throughout
[ -f .env ] && { set -a; . .env; set +a; }

# backward compat: existing public-mode installs lack these vars
export RUSTDESK_RELAY_HOST="${RUSTDESK_RELAY_HOST:-${CF_RECORD_NAME:-}}"
export NETWORK_MODE="${NETWORK_MODE:-public}"
export BIND_ADDR="${BIND_ADDR:-}"   # empty = 0.0.0.0 (all interfaces) via docker-compose default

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
section() { printf "\n${BOLD}%s${R}\n"     "$*"; }

# ── docker ───────────────────────────────────────────────────────────────────
DC=(docker compose)
DK=(docker)
id -nG 2>/dev/null | tr ' ' '\n' | grep -qx docker || { DC=(sudo docker compose); DK=(sudo docker); }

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
  # 21116/udp is essential (ID registration + heartbeat) — TCP-only check would miss a squatter
  ss -ulnH "sport = :21116" 2>/dev/null | grep -q . && return 0
  return 1
}

wait_for_key() {
  local i=0
  while [ ! -f data/id_ed25519.pub ] && [ "$i" -lt 15 ]; do
    sleep 1; ((i++))
  done
}

# the container writes id_ed25519 as root with a default umask (world-readable 644).
# it's the server's identity — lock it to 600 so other local users can't read it.
secure_key() {
  [ -f data/id_ed25519 ] || return 0
  [ "$(stat -c '%a' data/id_ed25519 2>/dev/null || echo)" = "600" ] && return 0
  chmod 600 data/id_ed25519 2>/dev/null || sudo chmod 600 data/id_ed25519 2>/dev/null || true
}

# upsert KEY=VALUE in .env (used by reconcile to refresh BIND_ADDR)
set_env_var() {
  local key="$1" val="$2"
  if grep -q "^${key}=" .env 2>/dev/null; then
    sed -i "s|^${key}=.*|${key}=${val}|" .env
  else
    printf '%s=%s\n' "$key" "$val" >> .env
  fi
}

# ── setup ─────────────────────────────────────────────────────────────────────
cmd_setup() {
  section "RustDesk — first-time setup"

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

  # network mode — always ask; show current value as default
  local cur_mode
  cur_mode="$(grep '^NETWORK_MODE=' .env 2>/dev/null | cut -d= -f2 || true)"
  local default_choice=1
  [ "$cur_mode" = "tailscale" ] && default_choice=2
  echo
  printf "  How should clients connect to this server?\n"
  printf "    ${BOLD}1${R}  Public IP + Cloudflare DDNS  (accessible from the internet)\n"
  printf "    ${BOLD}2${R}  Tailscale                    (private VPN — no port forwarding needed)\n"
  printf "  Choice [${default_choice}]: "
  read -r _choice
  local mode
  case "${_choice:-$default_choice}" in
    2) mode=tailscale ;;
    *) mode=public ;;
  esac

  if [ "$mode" = "public" ]; then
    # cloudflare credentials
    if [ "$mode" != "$cur_mode" ] || [ ! -f .env ] || grep -q "replace_with" .env 2>/dev/null || [ -z "${CF_API_TOKEN:-}" ]; then
      local token zone record
      if [ -z "${CF_ZONE_NAME:-}" ] || echo "${CF_ZONE_NAME:-}" | grep -q "replace_with\|example"; then
        printf "  Domain (e.g. yourdomain.com): "
        read -r zone
        [ -n "$zone" ] || { err "Domain required"; exit 1; }
      else
        zone="$CF_ZONE_NAME"
      fi
      if [ -z "${CF_RECORD_NAME:-}" ] || echo "${CF_RECORD_NAME:-}" | grep -q "replace_with\|yoursubdomain"; then
        printf "  Record hostname (e.g. rustdesk.${zone}): "
        read -r record
        [ -n "$record" ] || { err "Hostname required"; exit 1; }
      else
        record="$CF_RECORD_NAME"
      fi
      printf "  Cloudflare API token: "
      read -rs token; echo
      [ -n "$token" ] || { err "Token required"; exit 1; }
      cat > .env <<ENVEOF
NETWORK_MODE=public
RUSTDESK_RELAY_HOST=${record}
CF_API_TOKEN=${token}
CF_ZONE_NAME=${zone}
CF_RECORD_NAME=${record}
ENVEOF
      chmod 600 .env
      unset token
      set -a; . .env; set +a
      export RUSTDESK_RELAY_HOST NETWORK_MODE
      ok "Config saved"
    else
      ok "Config"
    fi

    # dns
    info "Syncing DNS..."
    "$SCRIPT_DIR/cf-ddns.sh"
    ok "DNS — ${CF_RECORD_NAME} → $(cat .cf-ddns-last-ip)"

    # ddns timer — service file is generated here so user/path are always correct
    # re-installs automatically if this folder was moved
    if ! systemctl is-active cf-ddns.timer >/dev/null 2>&1; then
      info "Installing DDNS timer..."
      sudo tee /etc/systemd/system/cf-ddns.service > /dev/null <<SVCEOF
[Unit]
Description=Cloudflare DDNS updater — ${CF_RECORD_NAME}
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
User=$USER
WorkingDirectory=$SCRIPT_DIR
ExecStart=$SCRIPT_DIR/cf-ddns.sh
SVCEOF
      sudo cp "$SCRIPT_DIR/systemd/cf-ddns.timer" /etc/systemd/system/
      sudo systemctl daemon-reload
      sudo systemctl enable --now cf-ddns.timer
      ok "DDNS timer (every 5 min)"
    else
      ok "DDNS timer"
    fi

  else  # tailscale
    # install tailscale if missing
    if ! command -v tailscale >/dev/null 2>&1; then
      info "Installing Tailscale..."
      curl -fsSL https://tailscale.com/install.sh | sudo sh
      ok "Tailscale installed"
    else
      ok "Tailscale"
    fi
    # ensure the daemon comes back on reboot (so containers can rebind to the Tailscale IP)
    sudo systemctl enable --now tailscaled >/dev/null 2>&1 || true

    # authenticate / bring up if not connected
    if ! tailscale status >/dev/null 2>&1; then
      info "Connecting to Tailscale — a login URL will appear, open it in your browser..."
      sudo tailscale up
    fi
    ok "Tailscale connected"

    local ts_host="${RUSTDESK_RELAY_HOST:-}"
    # prompt when switching modes, or when no valid tailscale host exists yet
    local need_hostname_prompt=false
    [ "$mode" != "$cur_mode" ] && need_hostname_prompt=true
    { [ -z "$ts_host" ] || echo "$ts_host" | grep -q "replace_with"; } && need_hostname_prompt=true
    if $need_hostname_prompt; then
      echo
      # auto-detect hostname from tailscale (now guaranteed to be running)
      local detected
      detected="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' 2>/dev/null || true)"
      detected="${detected%.}"
      [ -n "$detected" ] && ts_host="$detected"
      local prompt="  Tailscale hostname or IP"
      [ -n "$ts_host" ] && prompt="${prompt} [${ts_host}]"
      printf "%s: " "$prompt"
      read -r _input
      ts_host="${_input:-$ts_host}"
      [ -n "$ts_host" ] || { err "Hostname required"; exit 1; }
      ts_host="${ts_host%.}"
    fi

    # always refresh .env so BIND_ADDR stays current (even on re-runs)
    local ts_ip
    ts_ip="$(tailscale ip -4 2>/dev/null || true)"
    cat > .env <<ENVEOF
NETWORK_MODE=tailscale
RUSTDESK_RELAY_HOST=${ts_host}
BIND_ADDR=${ts_ip}
ENVEOF
    chmod 600 .env
    set -a; . .env; set +a
    export RUSTDESK_RELAY_HOST NETWORK_MODE BIND_ADDR
    if [ -n "$ts_ip" ]; then
      ok "Ports locked to Tailscale IP (${ts_ip})"
    else
      warn "Could not detect Tailscale IP — ports will bind to all interfaces"
    fi

    # self-heal timer — rebinds containers if the Tailscale IP ever changes,
    # and brings them back up if they're down. Mirrors the DDNS timer pattern.
    if ! systemctl is-active rustdesk-reconcile.timer >/dev/null 2>&1; then
      info "Installing self-heal timer..."
      sudo tee /etc/systemd/system/rustdesk-reconcile.service > /dev/null <<SVCEOF
[Unit]
Description=RustDesk self-host reconcile — ${RUSTDESK_RELAY_HOST}
Wants=network-online.target
After=network-online.target tailscaled.service docker.service

[Service]
Type=oneshot
User=$USER
WorkingDirectory=$SCRIPT_DIR
ExecStart=$SCRIPT_DIR/rustdesk_selfhost.sh reconcile
SVCEOF
      sudo cp "$SCRIPT_DIR/systemd/rustdesk-reconcile.timer" /etc/systemd/system/
      sudo systemctl daemon-reload
      sudo systemctl enable --now rustdesk-reconcile.timer
      ok "Self-heal timer (every 5 min)"
    else
      ok "Self-heal timer"
    fi
    info "Tip: disable key expiry for this node in the Tailscale admin console —"
    info "     otherwise the node deauthenticates after ~180 days and needs re-login."
  fi

  # containers
  info "Starting containers..."
  prune_stale_containers
  "${DC[@]}" up -d --remove-orphans
  wait_for_key
  secure_key
  ok "Containers running"

  # summary
  cmd_status
  local key
  key="$(cat data/id_ed25519.pub 2>/dev/null || echo '<run again in a moment>')"
  printf "  Configure every RustDesk client:\n\n"
  printf "    ID Server  ${BOLD}${RUSTDESK_RELAY_HOST}${R}\n"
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
  "${DC[@]}" up -d --remove-orphans
  wait_for_key
  secure_key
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
  "${DC[@]}" up -d --remove-orphans
  wait_for_key
  secure_key
  cmd_status
}

# ── update ────────────────────────────────────────────────────────────────────
cmd_update() {
  require_env
  info "Pulling latest image..."
  "${DC[@]}" pull
  "${DC[@]}" up -d --remove-orphans
  secure_key
  info "Pruning superseded images..."
  "${DK[@]}" image prune -f >/dev/null 2>&1 || true
  ok "Updated and restarted"
}

# ── status ────────────────────────────────────────────────────────────────────
cmd_status() {
  section "Status"

  # containers — running state + healthcheck (catches a wedged-but-"Up" container)
  local c state health
  for c in hbbs hbbr; do
    state="$("${DK[@]}" inspect -f '{{.State.Status}}' "$c" 2>/dev/null || echo absent)"
    health="$("${DK[@]}" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null || true)"
    if [ "$state" = "running" ] && { [ -z "$health" ] || [ "$health" = "healthy" ]; }; then
      ok "$c  ${health:-running}"
    elif [ "$state" = "running" ]; then
      warn "$c  running but ${health}"
    elif [ "$state" = "absent" ]; then
      warn "$c  not created"
    else
      warn "$c  $state"
    fi
  done

  # port conflict — ports occupied but not by our containers
  if port_conflict; then
    warn "Port conflict — ports 21115/21116/21117 are in use by another process"
    warn "Likely: RustDesk desktop app running as a service (systemctl status rustdesk)"
    warn "Fix:   sudo systemctl stop rustdesk && sudo systemctl disable rustdesk"
  fi

  # network-mode-specific checks
  if [ "${NETWORK_MODE:-public}" = "tailscale" ]; then
    local ts_host="${RUSTDESK_RELAY_HOST:-<not set>}"
    if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
      ok "Tailscale  ${ts_host}"
    elif command -v tailscale >/dev/null 2>&1; then
      warn "Tailscale  not connected — relay: ${ts_host}"
    else
      warn "Tailscale  not installed — clients cannot reach ${ts_host}"
    fi
  else
    # ddns timer
    systemctl is-active cf-ddns.timer >/dev/null 2>&1 && ok "DDNS timer" || warn "DDNS timer  not installed"

    # ip vs dns
    local ip dns host
    host="${RUSTDESK_RELAY_HOST:-<no .env>}"
    ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo '?')"
    dns="$(dig +short A "$host" @1.1.1.1 2>/dev/null | tail -1)"
    if [ "$ip" = "$dns" ] && [ "$ip" != "?" ]; then
      ok "DNS  ${host} → $ip"
    else
      warn "DNS  mismatch — public IP: ${ip}  DNS: ${dns:-unresolved}"
    fi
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

# ── backup ──────────────────────────────────────────────────────────────────────
# Saves the keypair + database. Losing id_ed25519 forces every client to be
# reconfigured, so this is the one thing worth keeping off-box.
cmd_backup() {
  require_env
  [ -f data/id_ed25519 ] || { err "Nothing to back up — run: ./rustdesk_selfhost.sh up"; exit 1; }
  mkdir -p backups
  local dest
  dest="backups/rustdesk-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  # data files are root-owned (written by the container) → fall back to sudo.
  # the whole data dir is captured so the SQLite WAL stays consistent with the db.
  tar czf "$dest" -C data . 2>/dev/null || sudo tar czf "$dest" -C data .
  sudo chown "$USER:$USER" "$dest" 2>/dev/null || true
  chmod 600 "$dest"
  ok "Backup → $dest  ($(du -h "$dest" | cut -f1))"
  info "Keep a copy off this machine — it contains the server private key."
}

# ── restore ─────────────────────────────────────────────────────────────────────
cmd_restore() {
  require_env
  local archive="${1:-}"
  [ -n "$archive" ] || archive="$(ls -1t backups/rustdesk-backup-*.tar.gz 2>/dev/null | head -1 || true)"
  [ -n "$archive" ] && [ -f "$archive" ] || { err "No backup found. Usage: ./rustdesk_selfhost.sh restore [file.tar.gz]"; exit 1; }
  warn "Restores $archive — current keypair + database will be replaced."
  printf "  Type 'restore' to confirm: "
  read -r ans
  [ "$ans" = "restore" ] || { info "Aborted"; return; }
  "${DC[@]}" down || true
  sudo rm -rf data && mkdir -p data
  sudo tar xzf "$archive" -C data
  secure_key
  "${DC[@]}" up -d --remove-orphans
  wait_for_key
  ok "Restored from $archive"
  cmd_status
}

# ── reconcile ─────────────────────────────────────────────────────────────────
# Idempotent self-heal, run by the systemd timer (Tailscale mode) and safe to run
# by hand. Runs as the invoking user with no sudo, so it works as a oneshot service.
cmd_reconcile() {
  require_env
  local ts
  ts="$(date -Iseconds)"
  if [ "${NETWORK_MODE:-public}" = "tailscale" ]; then
    if ! tailscale status >/dev/null 2>&1; then
      # can't be auto-fixed: re-auth is interactive (likely key expiry)
      echo "[reconcile $ts] Tailscale not connected — run 'sudo tailscale up' to re-authenticate" >&2
      return 0
    fi
    local ip
    ip="$(tailscale ip -4 2>/dev/null || true)"
    if [ -n "$ip" ] && [ "$ip" != "${BIND_ADDR:-}" ]; then
      echo "[reconcile $ts] Tailscale IP changed ${BIND_ADDR:-<none>} -> $ip — rebinding"
      set_env_var BIND_ADDR "$ip"
      export BIND_ADDR="$ip"
      "${DC[@]}" up -d --remove-orphans
      return 0
    fi
    is_running || { echo "[reconcile $ts] containers down — restarting"; "${DC[@]}" up -d --remove-orphans; }
  else
    "$SCRIPT_DIR/cf-ddns.sh"
  fi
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
  ${BOLD}./rustdesk_selfhost.sh backup${R}             save keypair + database to ./backups
  ${BOLD}./rustdesk_selfhost.sh restore [file]${R}     restore from a backup (latest if omitted)
  ${BOLD}./rustdesk_selfhost.sh reconcile${R}          self-heal: refresh DNS / rebind Tailscale IP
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
  backup)          cmd_backup ;;
  restore)         shift; cmd_restore "${1:-}" ;;
  reconcile)       cmd_reconcile ;;
  logs)            shift; cmd_logs "${1:-}" ;;
  nuke)            cmd_nuke ;;
  help|-h|--help)  cmd_help ;;
  *)               err "Unknown: $1"; cmd_help; exit 1 ;;
esac
