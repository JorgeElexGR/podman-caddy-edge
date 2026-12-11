# podman-caddy-edge

Caddy as the edge of a rootless Podman stack: TLS, host routing, basic auth, access logs, and a rollout path that can be rolled back.

This repo is a field guide, not a framework. It documents a small pattern that works well on a single Linux host:

- applications run as rootless Podman containers or inside a rootless pod;
- Caddy is the only process that speaks to the outside;
- backends never publish ports on `0.0.0.0`;
- configuration is a file, not a control plane;
- every change has a verification command and a rollback command.

The examples use placeholder domains and paths. Replace `<DOMAIN>`, `<HOST_IP>`, `<LAN_CIDR>`, and `<BCRYPT_HASH>` before using them.

## What this is

- A reproducible pattern for a single-host edge with Caddy and rootless Podman.
- Two deployment modes: a fully rootless pod for labs and small stacks, and a rootful Caddy with rootless backends for production ports 80/443.
- Quadlet units, a Caddyfile, health checks, logs, SELinux notes, and a runbook.
- Commands that were executed on Fedora 44 with Podman 6.2.1 and Caddy 2.10.

## What this is not

- Not a WAF. Caddy is a reverse proxy, not a request-inspection firewall. Put a WAF or a filtering proxy in front if you need one.
- Not a Kubernetes ingress controller. If you need multi-node scheduling, use a real ingress.
- Not a replacement for a network firewall. Caddy terminates HTTP(S); it does not filter arbitrary traffic.
- Not a secret manager. Credentials belong in a file with mode `0600`, a Podman secret, or an external store.
- Not a rate limiter out of the box. Basic auth and headers are included; rate limiting needs a Caddy plugin or an upstream control.

## Architecture

### Pattern A: one rootless pod (lab, small stacks)

```
client
  |
  | 127.0.0.1:8080 / 127.0.0.1:8443
  v
+------------------------------- rootless pod: edge -------------------------------+
|  caddy :8080/:8443  --->  127.0.0.1:8090  app                                   |
|  (publishes only loopback)                                                       |
+----------------------------------------------------------------------------------+
```

All containers share the pod network namespace, so Caddy reaches the app over `127.0.0.1`. Only the pod publishes ports, and only on loopback. This is the simplest pattern and the one used by the Quick Start.

### Pattern B: rootful Caddy, rootless backends (production)

```
client ---> :80/:443  Caddy (host service, rootful)
                         |
                         +--> 127.0.0.1:18100  rootless app A
                         +--> 127.0.0.1:18101  rootless app B
                         +--> 127.0.0.1:18102  rootless registry
```

Caddy is the only rootful service because binding ports below 1024 is a privileged operation. Each app runs as a different rootless user and publishes on loopback. This is the pattern to use when the host must answer on real ports 80/443 and you do not want to lower `net.ipv4.ip_unprivileged_port_start`.

Do not mix the two patterns in the same stack without a reason. Pick one, document it, and keep the data path simple.

### Why Caddy

- Automatic HTTPS with Let's Encrypt or an internal CA.
- A small, declarative configuration file.
- HTTP/3, compression, access logs, and active health checks.
- No database, no control plane, no agent.
- A container image that is easy to pin and replace.

### Why rootless Podman

- A compromised app does not become host root.
- No Docker socket is mounted anywhere.
- Each user or tenant can have its own storage and network namespace.
- The edge can be tested with the same Podman version that runs the apps.

## Quick start: rootless pod

Tested on Fedora 44, Podman 6.2.1, Caddy 2.10-alpine.

### 1. Prerequisites

```bash
podman --version
podman info --format '{{.Host.Security.Rootless}}'
# expected: true
loginctl show-user "$USER" -p Linger --value
# expected: yes (enable it with: loginctl enable-linger "$USER")
```

You need a user systemd session for Quadlet. Rootless Podman and `systemctl --user` must work without `sudo`.

### 2. Create the working directory

```bash
install -d -m 700 "$HOME/edge"
install -d -m 700 "$HOME/edge/data" "$HOME/edge/config"
install -d -m 755 "$HOME/.config/containers/systemd"
```

### 3. Write the lab Caddyfile

Copy `examples/Caddyfile.lab` to `$HOME/edge/Caddyfile`:

```caddyfile
{
	http_port 8080
	https_port 8443
	admin off
}

https://localhost {
	tls internal
	encode zstd gzip

	reverse_proxy 127.0.0.1:80 {
		health_uri /
		health_interval 30s
	}

	header {
		-Server
		X-Content-Type-Options nosniff
		Referrer-Policy no-referrer
	}

	log {
		output stdout
		format json
	}
}
```

`tls internal` is for the lab. For a public domain, remove it and let Caddy obtain a certificate, or terminate TLS at the upstream proxy.

### 4. Install the Quadlet units

```bash
cp examples/quadlet/edge.pod      "$HOME/.config/containers/systemd/"
cp examples/quadlet/caddy.container "$HOME/.config/containers/systemd/"
cp examples/quadlet/app.container   "$HOME/.config/containers/systemd/"
```

The units expect `$HOME/edge/Caddyfile`. If your path is different, edit the `Volume=` lines.

### 5. Start the stack

```bash
systemctl --user daemon-reload
systemctl --user start caddy.service
systemctl --user status caddy.service --no-pager
podman pod ps
podman ps --pod
```

Quadlet creates `edge-pod.service`, `caddy.service`, and `app.service`. Starting `caddy.service` pulls in the pod and the app because of the `Pod=` reference.

### 6. Verify

```bash
curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:8443/
# expected: 200

curl -k -s https://localhost:8443/ | head
# expected: the whoami response

ss -tlnH 'sport = :8443'
# expected: 127.0.0.1:8443, not 0.0.0.0:8443
```

Use `scripts/verify.sh` to run the same checks with a pass/fail summary. The scripts accept `HTTP_PORT`, `HTTPS_PORT`, `POD_NAME`, and `CADDY_CONTAINER` overrides, which is useful when the lab uses non-default ports. `verify.sh` uses `-k` for the internal CA by default; set `CURL_INSECURE=0` when testing a public certificate.

### 7. Stop and clean up

```bash
systemctl --user stop caddy.service app.service
podman pod rm -f edge
```

This removes the pod but not the Caddy data directory. Delete `$HOME/edge` only after you have a backup.

## Caddyfile patterns

### Public domain with automatic HTTPS

```caddyfile
{
	http_port 8080
	https_port 8443
	admin off
}

app.<DOMAIN> {
	encode zstd gzip
	reverse_proxy 127.0.0.1:8090
	log {
		output stdout
		format json
	}
}
```

If the rootless pod publishes `8080` and `8443`, forward public `80` to `8080` and public `443` to `8443` on the router or the rootful edge. Caddy's HTTP-01 challenge uses `http_port`, and TLS-ALPN uses `https_port`.

### Internal CA for a lab

```caddyfile
https://app.lab.<DOMAIN> {
	tls internal
	reverse_proxy 127.0.0.1:8090
}
```

Add `app.lab.<DOMAIN>` to `/etc/hosts` on the client, or use `curl --resolve`. Do not install the internal CA system-wide on a shared workstation unless you understand the trust implications.

### Basic auth

```bash
podman run --rm docker.io/library/caddy:2.10-alpine \
  caddy hash-password --plaintext 'change-me'
```

```caddyfile
auth.<DOMAIN> {
	basic_auth {
		admin <BCRYPT_HASH>
	}
	reverse_proxy 127.0.0.1:8091
}
```

The hash is not the password, but treat it as sensitive. Do not commit a real hash or username.

### Several apps in one pod

A pod has one network namespace, so every container must use a different port:

```caddyfile
app.<DOMAIN> {
	reverse_proxy 127.0.0.1:8090
}

registry.<DOMAIN> {
	reverse_proxy 127.0.0.1:8092
}
```

For more than a few apps, use a Podman network instead of a pod: each container gets its own IP and DNS name, and Caddy can use `reverse_proxy app:8090`. See `docs/design.md` for the tradeoff.

## Operations

### Update Caddy

```bash
podman pull docker.io/library/caddy:2.10-alpine
systemctl --user restart caddy.service
curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:8443/
```

Pin a tag in the Quadlet file. Do not use `latest` in production.

### Reload the Caddyfile

The admin API is disabled in the examples. Reload by restarting the user service:

```bash
systemctl --user restart caddy.service
podman logs --tail 50 caddy
```

If you need zero-downtime reloads, enable the admin API on a Unix socket or loopback and use `caddy reload`. That is a deliberate tradeoff, not the default.

### Logs

```bash
podman logs -f caddy
journalctl --user -u caddy.service -n 100 --no-pager
```

The Caddyfile writes JSON access logs to stdout. Ship them with journald or a log collector. Do not write access logs to a bind mount unless you have rotation.

### Backup and restore

Back up:

```bash
tar -C "$HOME" -czf "caddy-edge-$(date +%F).tar.gz" \
  edge/Caddyfile edge/data edge/config
```

Restore into a fresh host:

```bash
tar -C "$HOME" -xzf caddy-edge-<date>.tar.gz
systemctl --user daemon-reload
systemctl --user start caddy.service
```

The `data` directory contains certificates and the internal CA. Treat it as a secret. The `config` directory contains Caddy's autosaved configuration; it is useful for recovery but not required if the Caddyfile is in version control.

### Rollback

Keep the previous Caddyfile:

```bash
cp "$HOME/edge/Caddyfile" "$HOME/edge/Caddyfile.bak"
# edit, validate, restart
systemctl --user restart caddy.service
# if the new configuration fails:
cp "$HOME/edge/Caddyfile.bak" "$HOME/edge/Caddyfile"
systemctl --user restart caddy.service
```

For an image rollback, change the tag in the Quadlet unit, run `systemctl --user daemon-reload`, and restart. Podman keeps the previous image locally until you prune it.

## Troubleshooting

### 502 Bad Gateway

Caddy reached the listener but the backend did not answer. Inside a pod, `127.0.0.1` is correct. Across containers, use a Podman network and the container name, or `host.containers.internal` with `allow_host_loopback=true` if the backend is on the host loopback.

### 404 from Caddy

The `Host` header does not match any site block. Test with the exact domain:

```bash
curl -k -I --resolve app.<DOMAIN>:8443:127.0.0.1 https://app.<DOMAIN>:8443/
```

### TLS certificate errors

`tls internal` uses Caddy's local CA. Use `curl -k` for the lab or trust the CA only in a dedicated profile. For a public domain, check that ports 80/443 (or the forwarded ports) are reachable and that DNS points to the edge.

### Permission denied on a bind mount

Rootless Podman maps the container user to a subuid. Add `:U` to the volume so Podman fixes ownership, or set the host directory owner to the mapped UID. On SELinux systems, add `:Z` for a private label.

### `bind: permission denied` on port 80 or 443

A rootless container cannot publish privileged host ports by default. Use 8080/8443 and forward from a rootful edge or firewall. Do not lower `net.ipv4.ip_unprivileged_port_start` just to avoid the forward.

### Caddy starts, then exits

Run the config validation:

```bash
podman run --rm \
  -v "$HOME/edge/Caddyfile:/etc/caddy/Caddyfile:ro,Z" \
  docker.io/library/caddy:2.10-alpine \
  caddy validate --config /etc/caddy/Caddyfile
```

Read the first error, not the last line.

### `systemctl --user` says the service does not exist

Quadlet units are generated after `daemon-reload`. Check the file name ends in `.container` or `.pod`, then:

```bash
systemctl --user daemon-reload
systemctl --user list-unit-files | grep -E 'caddy|edge'
```

## Security notes

- Publish on `127.0.0.1`, not `0.0.0.0`. The examples do this.
- Do not mount `/var/run/docker.sock` or the Podman socket into Caddy.
- Do not use `--privileged` or `--network=host`.
- Keep `admin off` unless you need the API. If you enable it, bind it to a Unix socket or loopback.
- Use a pinned image tag and review the Caddy release notes before updating.
- Put secrets in a file with mode `0600` or a Podman secret. The Caddyfile in this repo has no secrets.
- Basic auth is not a substitute for a WAF, MFA, or network access control.
- HSTS is intentionally not included. Enable it only when HTTPS is guaranteed for the domain and all subdomains.
- Back up `edge/data`: it contains the internal CA private key when `tls internal` is used.

See `docs/security.md` for the threat model and the decisions behind these defaults.

## Repository layout

```
README.md                 this guide
docs/design.md            patterns, tradeoffs, and failure modes
docs/runbook.md           deploy, update, backup, restore, incidents
docs/security.md          threat model and hardening checklist
docs/verification.md      commands and output from the lab run
examples/Caddyfile        public-domain example
examples/Caddyfile.lab    localhost example with internal CA
examples/quadlet/         edge.pod, caddy.container, app.container
scripts/preflight.sh      host and port checks
scripts/verify.sh         HTTP, TLS, and bind-address checks
```

## Verified on

- Fedora 44 Workstation, kernel 7.2.x
- Podman 6.2.1, rootless
- Caddy 2.10.2 (`caddy:2.10-alpine`)
- 2026-12-10

The exact commands and observed output are in `docs/verification.md`. If you change the image tag or the host, re-run the verification before trusting the result.

## References

- Caddy documentation: https://caddyserver.com/docs/
- Caddy Docker image: https://hub.docker.com/_/caddy
- Podman Quadlet: https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html
- Podman rootless: https://github.com/containers/podman/blob/main/docs/tutorials/rootless_tutorial.md
- OWASP Secure Headers Project: https://owasp.org/www-project-secure-headers/

## License

Code and examples: MIT. Prose and diagrams: CC BY 4.0. See `LICENSE` and `LICENSE-docs`.
