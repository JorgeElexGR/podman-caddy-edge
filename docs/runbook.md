# Runbook

Operational procedures for the edge. Replace placeholders before use. Every command is written to be copy-pasteable, but read it first.

## Scope

This runbook covers:

- a rootless Caddy pod on 8080/8443;
- a rootful host Caddy on 80/443 with rootless backends;
- adding and removing routes;
- updates, backups, restores, and rollback;
- the first five minutes of an incident.

It does not cover application deployment. That belongs to each app's repo.

## Pre-flight

Run this before the first deployment and after a host rebuild.

```bash
# 1. Rootless Podman
podman info --format '{{.Host.Security.Rootless}}'
# expected: true

# 2. User systemd and linger
loginctl show-user "$USER" -p Linger --value
# expected: yes
systemctl --user is-system-running
# expected: running or degraded

# 3. Ports
ss -tlnH 'sport = :8080'
ss -tlnH 'sport = :8443'
# expected: no output if free

# 4. SELinux (Fedora)
getenforce
# expected: Enforcing or Permissive

# 5. Caddyfile syntax
podman run --rm \
  -v "$HOME/edge/Caddyfile:/etc/caddy/Caddyfile:ro,Z" \
  docker.io/library/caddy:2.10-alpine \
  caddy validate --config /etc/caddy/Caddyfile
# expected: Valid configuration
```

`scripts/preflight.sh` runs the host-side checks. It does not start containers.

## Deploy: rootless pod

### 1. Prepare directories

```bash
install -d -m 700 "$HOME/edge" "$HOME/edge/data" "$HOME/edge/config"
install -d -m 755 "$HOME/.config/containers/systemd"
```

### 2. Install the Caddyfile

```bash
install -m 600 examples/Caddyfile.lab "$HOME/edge/Caddyfile"
```

### 3. Install Quadlet units

```bash
install -m 644 examples/quadlet/edge.pod "$HOME/.config/containers/systemd/"
install -m 644 examples/quadlet/caddy.container "$HOME/.config/containers/systemd/"
install -m 644 examples/quadlet/app.container "$HOME/.config/containers/systemd/"
```

### 4. Start

```bash
systemctl --user daemon-reload
systemctl --user start caddy.service
systemctl --user status caddy.service --no-pager
```

### 5. Verify

```bash
curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:8443/
ss -tlnH 'sport = :8443'
podman pod ps
podman ps --pod
```

Expected: HTTP 200, listener on `127.0.0.1:8443`, pod `edge` running.

## Deploy: rootful host Caddy

Use this when the host must answer on 80/443.

### 1. Install Caddy from the distribution

```bash
sudo dnf install caddy
caddy version
```

### 2. Write a minimal Caddyfile

```caddyfile
{
	admin off
}

app.<DOMAIN> {
	encode zstd gzip
	reverse_proxy 127.0.0.1:18100
	log {
		output stdout
		format json
	}
}
```

### 3. Validate and start

```bash
sudo caddy validate --config /etc/caddy/Caddyfile
sudo systemctl enable --now caddy
sudo systemctl status caddy --no-pager
```

### 4. Verify

```bash
curl -sI https://app.<DOMAIN>/ | head -1
# expected: HTTP/2 200 or HTTP/1.1 200

curl -sI http://app.<DOMAIN>/ | head -1
# expected: 308 redirect to https
```

### 5. Firewall

Open only 80 and 443:

```bash
sudo firewall-cmd --permanent --add-service=http
sudo firewall-cmd --permanent --add-service=https
sudo firewall-cmd --reload
```

Do not open the backend ports. They stay on loopback.

## Add a route

1. Confirm the backend answers on loopback:

   ```bash
   curl -sI http://127.0.0.1:18100/health | head -1
   ```

2. Add a site block to the Caddyfile.

3. Validate:

   ```bash
   podman run --rm -v "$HOME/edge/Caddyfile:/etc/caddy/Caddyfile:ro,Z" \
     docker.io/library/caddy:2.10-alpine caddy validate --config /etc/caddy/Caddyfile
   ```

4. Restart and verify:

   ```bash
   systemctl --user restart caddy.service
   curl -k -s -o /dev/null -w '%{http_code}\n' https://app.<DOMAIN>/
   ```

5. Keep the previous Caddyfile as `Caddyfile.bak` until the new route has been stable for a day.

## Remove a route

1. Comment out or delete the site block.
2. Validate.
3. Restart.
4. Confirm the old hostname no longer resolves to a 200 from the edge.
5. Remove the backend only after the route is gone.

## Update Caddy

```bash
podman pull docker.io/library/caddy:2.10-alpine
systemctl --user restart caddy.service
curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:8443/
podman logs --tail 50 caddy
```

For the rootful host service:

```bash
sudo dnf upgrade caddy
sudo systemctl restart caddy
curl -sI https://app.<DOMAIN>/ | head -1
```

Read the release notes before a major version jump. Pin the image tag in Quadlet; do not use `latest`.

## Rotate basic auth

```bash
podman run --rm docker.io/library/caddy:2.10-alpine \
  caddy hash-password --plaintext 'new-password'
```

Replace the hash in the Caddyfile, validate, restart, and test with the new credential. Remove the old hash in the same change. Do not keep both unless you are doing a deliberate overlap.

## Certificate checks

### Rootless pod with internal CA

```bash
openssl s_client -connect 127.0.0.1:8443 -servername localhost </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -dates
```

### Public domain with ACME

```bash
echo | openssl s_client -connect app.<DOMAIN>:443 -servername app.<DOMAIN> 2>/dev/null \
  | openssl x509 -noout -issuer -dates
```

Check the Caddy logs for ACME errors:

```bash
podman logs caddy 2>&1 | grep -iE 'acme|tls|certificate' | tail -30
```

## Backup

```bash
BACKUP="caddy-edge-$(date +%F-%H%M).tar.gz"
tar -C "$HOME" -czf "$BACKUP" edge/Caddyfile edge/data edge/config
sha256sum "$BACKUP"
```

Store the backup off-host. The `data` directory contains the internal CA private key and any ACME account keys. Encrypt the backup if it leaves the host.

For the rootful host service, back up `/etc/caddy` and `/var/lib/caddy`:

```bash
sudo tar -C / -czf "/root/caddy-host-$(date +%F).tar.gz" etc/caddy var/lib/caddy
```

## Restore

```bash
tar -C "$HOME" -xzf caddy-edge-<date>.tar.gz
systemctl --user daemon-reload
systemctl --user start caddy.service
curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:8443/
```

For the host service:

```bash
sudo tar -C / -xzf /root/caddy-host-<date>.tar.gz
sudo systemctl restart caddy
```

Restoring `data` from another host is safe only if you also restore the matching configuration and DNS. A certificate for `old.example.com` does not help `new.example.com`.

## Rollback

### Configuration rollback

```bash
cp "$HOME/edge/Caddyfile.bak" "$HOME/edge/Caddyfile"
systemctl --user restart caddy.service
curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:8443/
```

### Image rollback

1. Edit the Quadlet unit and set the previous tag.
2. `systemctl --user daemon-reload`
3. `systemctl --user restart caddy.service`
4. Verify with `curl` and `podman logs`.

Podman keeps the old image until `podman image prune`. Do not prune during an incident.

### Full stack rollback

```bash
systemctl --user stop caddy.service app.service
podman pod rm -f edge
# restore the previous Caddyfile and units, then start again
```

## Incident: first five minutes

### 1. Is the edge up?

```bash
systemctl --user status caddy.service --no-pager
podman ps --filter name=caddy
ss -tlnH 'sport = :8443'
```

### 2. Is the backend up?

```bash
curl -sI http://127.0.0.1:8090/health | head -1
podman logs --tail 50 app
```

### 3. Is it DNS, TLS, or the proxy?

```bash
dig +short app.<DOMAIN>
curl -k -v --resolve app.<DOMAIN>:8443:127.0.0.1 https://app.<DOMAIN>:8443/ 2>&1 | head -40
```

- DNS wrong: fix the record.
- TLS wrong: check certificate dates and ACME logs.
- 502: backend down or wrong address.
- 404: `Host` header does not match a site block.
- 403: basic auth or upstream policy.

### 4. Did a recent change cause it?

```bash
ls -lt "$HOME/edge" | head
journalctl --user -u caddy.service --since '30 min ago' --no-pager
```

If the last change is the cause, roll back the Caddyfile first. Do not debug a bad configuration in production.

### 5. Is the host healthy?

```bash
df -h /
free -h
podman system df
journalctl -p err --since '30 min ago' --no-pager | tail -50
```

Disk full and inode exhaustion are common causes of a sudden edge failure.

## Monitoring

Minimum checks:

- HTTP status of each public route every minute;
- TLS certificate expiry (warn at 21 days);
- Caddy process and container status;
- 5xx rate from access logs;
- disk usage of `/` and the Podman storage;
- certificate issuance errors in the logs.

A simple external check:

```bash
curl -fsS -o /dev/null -w '%{http_code} %{time_total}\n' https://app.<DOMAIN>/health
```

Do not monitor only the port. A listener can be up while every route returns 502.

## Change log template

```
Date:
Change:
Reason:
Caddyfile backup:
Validation command:
Verification command:
Rollback command:
Observed result:
```

Keep the last entry in the repo or in the operations journal. A change without a rollback line is incomplete.
