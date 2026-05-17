#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$SCRIPT_DIR/.env" ] && set -a && . "$SCRIPT_DIR/.env" && set +a

[ "${NETWORK_MODE:-public}" = "tailscale" ] && exit 0

: "${CF_API_TOKEN:?CF_API_TOKEN not set}"
: "${CF_ZONE_NAME:?CF_ZONE_NAME not set}"
: "${CF_RECORD_NAME:?CF_RECORD_NAME not set}"

STATE_FILE="$SCRIPT_DIR/.cf-ddns-last-ip"
LOG_PREFIX="[cf-ddns $(date -Iseconds)]"

CURRENT_IP="$(curl -fsS --max-time 10 https://api.ipify.org || curl -fsS --max-time 10 https://ifconfig.me)"
[[ "$CURRENT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "$LOG_PREFIX could not detect public IP" >&2; exit 1; }

if [ -f "$STATE_FILE" ] && [ "$(cat "$STATE_FILE")" = "$CURRENT_IP" ]; then
  echo "$LOG_PREFIX no change ($CURRENT_IP)"
  exit 0
fi

api() { curl -fsS -H "Authorization: Bearer $CF_API_TOKEN" -H "Content-Type: application/json" "$@"; }

ZONE_ID="$(api "https://api.cloudflare.com/client/v4/zones?name=$CF_ZONE_NAME" | jq -r '.result[0].id')"
[ -n "$ZONE_ID" ] && [ "$ZONE_ID" != "null" ] || { echo "$LOG_PREFIX zone $CF_ZONE_NAME not found" >&2; exit 1; }

RECORD_JSON="$(api "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records?type=A&name=$CF_RECORD_NAME")"
RECORD_ID="$(echo "$RECORD_JSON" | jq -r '.result[0].id // empty')"
EXISTING_IP="$(echo "$RECORD_JSON" | jq -r '.result[0].content // empty')"

PAYLOAD="$(jq -nc --arg name "$CF_RECORD_NAME" --arg ip "$CURRENT_IP" \
  '{type:"A", name:$name, content:$ip, ttl:120, proxied:false}')"

if [ -z "$RECORD_ID" ]; then
  echo "$LOG_PREFIX creating $CF_RECORD_NAME -> $CURRENT_IP"
  api -X POST "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records" --data "$PAYLOAD" >/dev/null
elif [ "$EXISTING_IP" != "$CURRENT_IP" ]; then
  echo "$LOG_PREFIX updating $CF_RECORD_NAME $EXISTING_IP -> $CURRENT_IP"
  api -X PUT "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records/$RECORD_ID" --data "$PAYLOAD" >/dev/null
else
  echo "$LOG_PREFIX record already $CURRENT_IP (sync state)"
fi

echo "$CURRENT_IP" > "$STATE_FILE"
