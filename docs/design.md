# Design notes

This document explains why the repo looks the way it does. It is deliberately opinionated: the goal is a small, auditable edge on one Linux host, not a general-purpose platform.

## Goals

1. One public entry point for HTTP(S).
2. Backends run rootless and never publish on `0.0.0.0`.
3. Configuration lives in a file that can be reviewed and versioned.
4. Every change can be verified with `curl` and rolled back with a file copy.
5. No Docker socket, no privileged container, no host network for application containers.

## Non-goals

- Multi-node scheduling.
- A web application firewall.
- A control plane with a database.
- Zero-downtime configuration reloads by default.
- Automatic rate limiting. Caddy's standard distribution does not include a rate-limit directive.

## Pattern A: one rootless pod

```
pod edge (shared network namespace)
  caddy  :8080/:8443
  app    :8090
  app2   :8091
```

Properties:

- All containers share `127.0.0.1`, so backend addresses are simple.
- Only the pod publishes ports, and only on loopback.
- A port collision between containers is a configuration error: all listeners share one namespace.
- The pod is a single systemd unit boundary. Stopping the pod stops the stack.

Use it when:

- the stack has one to three containers;
- the containers belong to the same application;
- you want the smallest possible mental model.

Do not use it when:

- two containers need to bind the same port;
- you need per-container network isolation;
- you want to scale a backend independently.

## Pattern B: rootful Caddy, rootless backends

```
Caddy (systemd, rootful, :80/:443)
  -> 127.0.0.1:18100 app A (user deploy)
  -> 127.0.0.1:18101 app B (user deploy)
  -> 127.0.0.1:18102 registry (user deploy)
```

Properties:

- Caddy binds privileged ports as a host service, not as a container.
- Each backend publishes on loopback on a port above 1024.
- Caddy can reach host loopback directly, so no `host.containers.internal` tricks are needed.
- The rootless boundary is preserved for the applications; only the edge is privileged.

Use it when:

- the host must answer on 80/443;
- you have several independent apps owned by different users;
- you want a stable edge that survives application restarts.

The cost is one rootful service. That service is small, has no application code, and can be audited. It is a better tradeoff than lowering the unprivileged port range for every user on the host.

## Why not run Caddy rootless on 80/443

Rootless Podman cannot publish host ports below 1024 by default. The options are:

1. Lower `net.ipv4.ip_unprivileged_port_start` to 0. This weakens a host-wide security boundary for every unprivileged process.
2. Give the container `CAP_NET_BIND_SERVICE`. This gives a capability to a container that also parses untrusted HTTP.
3. Forward from a rootful edge or firewall to 8080/8443.
4. Use Caddy as a rootful host service.

Options 1 and 2 trade a host-wide privilege for convenience. Option 3 keeps the edge rootless but adds a forwarding layer. Option 4 concentrates privilege in one small service. This repo uses option 4 for production and option 3 for labs.

## Pod vs network

A Podman network gives each container its own IP and a DNS name. A pod gives all containers one IP and one namespace.

| Need | Pod | Network |
|---|---|---|
| Simple localhost proxy | yes | no, use container name |
| Same port in two containers | no | yes |
| Per-container network isolation | no | yes |
| One systemd boundary | yes | no, one unit per container |
| DNS-based service discovery | no | yes |

For a single app + edge, a pod is simpler. For a registry, a database, and several apps, a network is the better boundary.

## Rootless constraints that shape the design

### Subuid and subgid

Rootless Podman maps the container's root to a range in `/etc/subuid` and `/etc/subgid`. Bind mounts need one of:

- `:U` so Podman chowns the host path to the mapped UID;
- a host directory owned by the mapped UID;
- a named volume managed by Podman.

The examples use `:U` and `:Z`. `:Z` is an SELinux private label; it is harmless on systems without SELinux and required on Fedora when the policy is enforcing.

### Host loopback is not container loopback

Inside a container, `127.0.0.1` is the container itself. A backend on the host's `127.0.0.1` is not reachable from a container through `host.containers.internal` unless the container network allows host loopback. Options:

- put the edge and the backend in the same pod;
- attach both to a Podman network and use the container name;
- run Caddy as a host service (Pattern B);
- use `--network=slirp4netns:allow_host_loopback=true` and proxy to `10.0.2.2`, accepting the weaker isolation.

Do not "fix" a 502 by publishing the backend on `0.0.0.0`. That exposes the app directly and defeats the edge.

### Low ports

As above: use 8080/8443 inside the rootless edge and forward from a rootful layer. Keep the public contract on 80/443.

### SELinux

On Fedora, a bind mount without a label can be denied even when Unix permissions look correct. Use `:Z` for a private label. Check the audit log if Caddy cannot read the Caddyfile:

```bash
sudo ausearch -m avc -ts recent
```

## TLS modes

### Automatic HTTPS with ACME

Use a real domain and let Caddy obtain a certificate. Requirements:

- DNS points to the edge;
- port 80 (HTTP-01) or 443 (TLS-ALPN) reaches Caddy;
- the domain is not behind a proxy that terminates TLS without forwarding the challenge.

With `http_port 8080` and `https_port 8443`, forward public 80 to 8080 and public 443 to 8443. The challenge follows the configured ports.

### Internal CA

`tls internal` creates a local CA and a certificate for the site. It is useful for labs and internal names. The CA private key lives in Caddy's `data` directory. Do not install the CA system-wide on a shared workstation unless you accept the risk: a trusted local CA can sign certificates for any domain.

### TLS terminated upstream

If a cloud tunnel or a rootful load balancer terminates TLS, Caddy can speak HTTP internally:

```caddyfile
:8080 {
	reverse_proxy 127.0.0.1:8090
}
```

In this mode, do not enable HSTS at Caddy unless you know the upstream always uses HTTPS. Trust the `X-Forwarded-*` headers only from known proxies.

## Caddy admin API

The examples set `admin off`. This means:

- no local API to mutate configuration;
- no `caddy reload`;
- a restart applies changes.

That is a deliberate tradeoff: a smaller attack surface and a configuration that is always the file on disk. If you need zero-downtime reloads, enable the admin endpoint on a Unix socket or `127.0.0.1:2019`, protect it with file permissions, and document the reload procedure.

## Logging

- Access logs go to stdout as JSON.
- Container logs are collected by journald.
- Do not bind-mount an access log without rotation.
- Do not log authorization headers, cookies, or query strings with secrets. Caddy's JSON log includes the request URI; redact at the collector if needed.

## Failure modes

### Backend down

Caddy returns 502. The edge stays up. This is the desired behavior: a failed app does not take down the edge.

### Caddy down

All routes fail. Keep the Caddy unit simple and pinned; do not co-locate a database or an application in the same container.

### Bad Caddyfile

Caddy exits at startup. Validate before restart:

```bash
podman run --rm -v "$PWD/Caddyfile:/etc/caddy/Caddyfile:ro,Z" \
  docker.io/library/caddy:2.10-alpine caddy validate --config /etc/caddy/Caddyfile
```

### Certificate expiration

Caddy renews automatically. Monitor the `caddy` logs for ACME errors and keep port 80 reachable for HTTP-01. A certificate that cannot renew is a DNS or firewall problem, not a Caddy problem.

### Disk full

Caddy's `data` and `config` directories grow slowly, but access logs can grow fast if written to a file. Keep logs on stdout and let journald rotate them.

## Decision log

- 2026-12-10: default to `admin off`; restart to reload.
- 2026-12-10: default to loopback publishing; no `0.0.0.0` in examples.
- 2026-12-10: use `caddy:2.10-alpine` and pin it in Quadlet.
- 2026-12-10: use a pod for the lab and a rootful host Caddy for production ports.
- 2026-12-10: no HSTS by default; document the conditions instead.
