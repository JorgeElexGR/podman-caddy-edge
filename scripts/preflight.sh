#!/usr/bin/env bash
set -euo pipefail

CADDYFILE="${1:-$HOME/edge/Caddyfile}"
HTTP_PORT="${HTTP_PORT:-8080}"
HTTPS_PORT="${HTTPS_PORT:-8443}"
fail=0

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
info() { printf 'INFO  %s\n' "$*"; }

printf '== podman-caddy-edge preflight ==\n'

if command -v podman >/dev/null 2>&1; then
  ok "podman: $(podman --version)"
  if [[ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" == "true" ]]; then
    ok "Podman is rootless"
  else
    bad "Podman is not rootless (or podman info failed)"
  fi
else
  bad "podman is not installed"
fi

if command -v systemctl >/dev/null 2>&1; then
  if systemctl --user is-system-running >/dev/null 2>&1; then
    ok "systemd user session is available"
  else
    bad "systemd user session is not running"
  fi
else
  bad "systemctl is not installed"
fi

if command -v loginctl >/dev/null 2>&1; then
  linger="$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || true)"
  if [[ "$linger" == "yes" ]]; then
    ok "linger is enabled for $USER"
  else
    info "linger is '$linger'; enable it with: loginctl enable-linger $USER"
  fi
fi

for port in "$HTTP_PORT" "$HTTPS_PORT"; do
  if ss -tlnH "sport = :$port" | grep -q .; then
    bad "port $port is already in use"
  else
    ok "port $port is free"
  fi
done

if [[ -f "$CADDYFILE" ]]; then
  ok "Caddyfile found: $CADDYFILE"
  if podman run --rm \
      -v "$CADDYFILE:/etc/caddy/Caddyfile:ro,Z" \
      docker.io/library/caddy:2.10-alpine \
      caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    ok "Caddyfile syntax is valid"
  else
    bad "Caddyfile validation failed (run caddy validate manually for the error)"
  fi
else
  info "Caddyfile not found at $CADDYFILE (expected before the first deploy)"
fi

if command -v getenforce >/dev/null 2>&1; then
  info "SELinux: $(getenforce)"
fi

if (( fail )); then
  printf '\nPreflight found problems. Fix them before deploying.\n'
  exit 1
fi

printf '\nPreflight passed.\n'
