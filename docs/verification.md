# Verification log

Date: 2026-12-10
Host: Fedora 44 Workstation, kernel 7.2.x, SELinux Enforcing
Podman: 6.2.1, rootless
Caddy: 2.10.2 (`docker.io/library/caddy:2.10-alpine`)
Backend: `docker.io/traefik/whoami:v1.10.3`

The lab used ports 18080/18443 because 8443 was already in use on this host. The repository examples use 8080/8443; only the port numbers differ.

## 1. Host prerequisites

```bash
$ podman info --format '{{.Host.Security.Rootless}}'
true

$ loginctl show-user "$USER" -p Linger --value
yes

$ getenforce
Enforcing
```

## 2. Caddyfile validation

```bash
$ podman run --rm \
    -v /tmp/opencode/caddy-test/Caddyfile:/etc/caddy/Caddyfile:ro,Z \
    docker.io/library/caddy:2.10-alpine \
    caddy validate --config /etc/caddy/Caddyfile
...
Valid configuration
```

## 3. Rootless pod and backend

```bash
$ podman pod create --name edge-test \
    -p 127.0.0.1:18080:18080 -p 127.0.0.1:18443:18443

$ podman run -d --pod edge-test --name whoami-test \
    docker.io/traefik/whoami:v1.10.3

$ podman run -d --pod edge-test --name caddy-test \
    -v /tmp/opencode/caddy-test/Caddyfile:/etc/caddy/Caddyfile:ro,Z \
    -v /tmp/opencode/caddy-test/data:/data:Z \
    -v /tmp/opencode/caddy-test/config:/config:Z \
    docker.io/library/caddy:2.10-alpine
```

## 4. HTTPS, redirect, and bind address

```bash
$ curl -k -s -o /dev/null -w '%{http_code}\n' https://localhost:18443/
200

$ curl -s -o /dev/null -w '%{http_code}\n' http://localhost:18080/
308

$ ss -tlnH 'sport = :18443'
LISTEN 0 128 127.0.0.1:18443 0.0.0.0:*

$ curl -k -s https://localhost:18443/ | head -3
Hostname: edge-test
IP: 127.0.0.1
IP: ::1
```

The listener is on loopback, not `0.0.0.0`.

## 5. Container security flags

```bash
$ podman inspect caddy-test \
    --format 'privileged={{.HostConfig.Privileged}} network={{.HostConfig.NetworkMode}}'
privileged=false network=container:<infra-id>

$ podman inspect whoami-test \
    --format 'privileged={{.HostConfig.Privileged}} network={{.HostConfig.NetworkMode}}'
privileged=false network=container:<infra-id>
```

Both containers share the pod network namespace. Neither is privileged and neither uses host networking.

## 6. TLS certificate

```bash
$ echo | openssl s_client -connect 127.0.0.1:18443 -servername localhost 2>/dev/null \
    | openssl x509 -noout -subject -issuer -dates
subject=
issuer=CN=Caddy Local Authority - ECC Intermediate
notBefore=Dec 10 18:05:50 2026 GMT
notAfter=Dec 11 06:05:50 2026 GMT
```

This is the expected short-lived certificate from Caddy's internal CA. It is not a public certificate.

## 7. Scripts

```bash
$ HTTP_PORT=18080 HTTPS_PORT=18443 POD_NAME=edge-test CADDY_CONTAINER=caddy-test \
    ./scripts/verify.sh
== podman-caddy-edge verify ==
URL: https://localhost:18443/
OK    HTTP status: 200
OK    port 18443 is bound to: 127.0.0.1:18443
OK    pod 'edge-test' exists
OK    container 'caddy-test' is running
OK    HTTP to HTTPS redirect: 308

Verification passed.
```

After removing the pod:

```bash
$ HTTP_PORT=18080 HTTPS_PORT=18443 ./scripts/preflight.sh /tmp/opencode/caddy-test/Caddyfile
== podman-caddy-edge preflight ==
OK    podman: podman version 6.2.1
OK    Podman is rootless
OK    systemd user session is available
OK    linger is enabled for <user>
OK    port 18080 is free
OK    port 18443 is free
OK    Caddyfile found: /tmp/opencode/caddy-test/Caddyfile
OK    Caddyfile syntax is valid
INFO  SELinux: Enforcing

Preflight passed.
```

## 8. Quadlet generation

The Quadlet units were parsed by the Podman systemd generator in dry-run mode:

```bash
$ QUADLET_UNIT_DIRS="$PWD/examples/quadlet" \
    /usr/lib/systemd/system-generators/podman-system-generator --user --dryrun
```

Result: `exit=0`, three source units loaded (`app.container`, `caddy.container`, `edge.pod`), and generated `app.service`, `caddy.service`, and `edge-pod.service`. The generated pod publishes `127.0.0.1:8080` and `127.0.0.1:8443`.

## Not verified

- Public ACME certificate issuance and renewal. The lab used `tls internal`.
- The rootful host Caddy pattern on ports 80/443.
- A full `systemctl --user start caddy.service` cycle from the Quadlet files. The generator output was validated, and the equivalent `podman run` path was executed.
- Load, soak, or large-file tests.
- IPv6-only clients.
- SELinux denials. SELinux was Enforcing and no denial was observed, but no negative test was run.
- A public DNS record, CDN, or cloud tunnel in front of the edge.

## Cleanup

```bash
$ podman pod rm -f edge-test
cce6560687c682fa340d61b5c082d532df435750cdda56391267b3bb70eb975b
```

The test directory stays under `/tmp/opencode/caddy-test` and is not part of the repository.
