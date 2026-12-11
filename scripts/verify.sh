#!/usr/bin/env bash
set -euo pipefail

HTTP_PORT="${HTTP_PORT:-8080}"
HTTPS_PORT="${HTTPS_PORT:-8443}"
POD_NAME="${POD_NAME:-edge}"
CADDY_CONTAINER="${CADDY_CONTAINER:-caddy}"
URL="${1:-https://localhost:${HTTPS_PORT}/}"
PORT="${2:-${HTTPS_PORT}}"
CURL_INSECURE="${CURL_INSECURE:-1}"
fail=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }

printf '== podman-caddy-edge verify ==\n'
printf 'URL: %s\n' "$URL"

CURL_OPTS=(-sS --max-time 10)
if [[ "$CURL_INSECURE" == "1" ]]; then
  CURL_OPTS+=(-k)
fi

code="$(curl "${CURL_OPTS[@]}" -o /dev/null -w '%{http_code}' "$URL" 2>/dev/null || echo 000)"
if [[ "$code" =~ ^2|^3 ]]; then
  ok "HTTP status: $code"
else
  bad "HTTP status: $code (expected 2xx or 3xx)"
fi

bind="$(ss -tlnH "sport = :$PORT" | awk '{print $4}' | tr '\n' ' ')"
if [[ -z "$bind" ]]; then
  bad "nothing is listening on port $PORT"
elif grep -qE '(^| )0\.0\.0\.0:' <<<"$bind" || grep -qE '(^| )\[::\]:' <<<"$bind"; then
  bad "port $PORT is published on a public address: $bind"
else
  ok "port $PORT is bound to: $bind"
fi

if command -v podman >/dev/null 2>&1; then
  if podman pod ps --format '{{.Name}}' 2>/dev/null | grep -qx "$POD_NAME"; then
    ok "pod '$POD_NAME' exists"
  else
    bad "pod '$POD_NAME' not found"
  fi

  if podman ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CADDY_CONTAINER"; then
    ok "container '$CADDY_CONTAINER' is running"
  else
    bad "container '$CADDY_CONTAINER' is not running"
  fi
fi

redirect="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "http://localhost:${HTTP_PORT}/" 2>/dev/null || echo 000)"
if [[ "$redirect" == "308" || "$redirect" == "301" ]]; then
  ok "HTTP to HTTPS redirect: $redirect"
else
  bad "HTTP to HTTPS redirect: $redirect (expected 308)"
fi

if (( fail )); then
  printf '\nVerification failed.\n'
  exit 1
fi

printf '\nVerification passed.\n'
