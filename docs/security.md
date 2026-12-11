# Security notes

This is a threat model for a small single-host edge. It is not a compliance document. The goal is to make the important boundaries explicit and to avoid controls that look impressive but do not reduce risk.

## Assets

- The Caddyfile and the routing policy.
- TLS private keys and the internal CA key in `edge/data`.
- Basic auth hashes and any upstream credentials.
- Availability of the public routes.
- Access logs, which can contain URLs, client IPs, and user agents.
- The host's loopback services, which the edge can reach.

## Trust boundaries

```
untrusted client
      |
      v
   Caddy (HTTP parser, TLS, auth)
      |
      v
   backend (application)
      |
      v
   rootless Podman / host kernel
```

There are four boundaries that matter:

1. **Client to Caddy.** Caddy parses untrusted HTTP and TLS. It must run with the smallest privilege that still binds its ports.
2. **Caddy to backend.** The backend must not be reachable directly from the network. Loopback or a private Podman network only.
3. **Container to host.** Rootless Podman maps container root to a subuid. No socket, no privileged mode, no host network.
4. **Operator to configuration.** A bad Caddyfile can expose an internal service or disable auth. Configuration changes need review and validation.

## Threats and controls

### Direct backend exposure

Threat: an app publishes `0.0.0.0:8090`, bypassing Caddy, TLS, auth, and logs.

Controls:

- Publish only `127.0.0.1:<port>` for Pattern B.
- In Pattern A, publish only the pod's edge ports, not the app ports.
- Verify with `ss -tlnH` that no backend listens on a public address.
- Firewall the host so only 80/443 are reachable from untrusted networks.

### Container escape

Threat: a compromised Caddy or app escapes to the host.

Controls:

- Rootless Podman, no `--privileged`, no `--network=host`.
- No `/var/run/docker.sock` or Podman socket mount.
- Drop capabilities that are not needed. If Caddy listens on 8080/8443 inside the container, it does not need `CAP_NET_BIND_SERVICE`.
- Keep the image minimal and pinned.
- Run the container as a non-root user if the image supports it. The official Caddy image can run as root inside a rootless container; the host mapping is still unprivileged.

Residual risk: the host kernel and Podman are part of the attack surface. Keep them patched.

### Malicious or mistaken Caddyfile

Threat: a route exposes an internal admin panel, disables auth, or proxies to the wrong backend.

Controls:

- Caddyfile in version control, reviewed before deploy.
- `caddy validate` before restart.
- Keep the previous file as `Caddyfile.bak`.
- One route per change when possible.
- No wildcard proxy to `127.0.0.1` or an entire subnet.

### Credential attacks

Threat: brute force or credential stuffing against basic auth.

Controls:

- Strong, unique passwords; bcrypt hashes generated with `caddy hash-password`.
- Do not reuse a password from another service.
- Put a network access layer (VPN, Tailscale, allowlist) in front of admin routes when possible.
- Basic auth is a coarse control. For user-facing login, use the application's auth, not Caddy basic auth.

Residual risk: Caddy's standard distribution has no rate limiting. A public basic-auth endpoint can be brute-forced slowly. Use a WAF, a reverse proxy with rate limiting, or fail2ban on logs if this matters.

### TLS misconfiguration

Threat: expired certificate, wrong hostname, weak trust, or an internal CA trusted too broadly.

Controls:

- Automatic ACME for public domains; monitor renewal.
- `tls internal` only for labs and internal names.
- Do not install the internal CA system-wide on shared machines.
- Do not enable HSTS until HTTPS is guaranteed for the domain and its subdomains.
- Keep the system clock correct; ACME depends on it.

### Supply chain

Threat: a compromised image tag or a malicious update.

Controls:

- Pin a specific tag, not `latest`.
- Pull from the official image or a registry you control.
- Review release notes before updating.
- Keep the previous image locally for rollback.
- Optionally verify the image digest and sign images in your registry.

### Log leakage

Threat: access logs contain tokens in query strings, auth headers, or personal data.

Controls:

- Caddy redacts `Cookie`, `Set-Cookie`, `Authorization`, and `Proxy-Authorization` in access logs by default. Do not enable `log_credentials` unless you have a reason.
- Prefer stdout + journald over world-readable files.
- Redact query strings at the collector if the app puts secrets in URLs.
- Restrict journal access to the service user and administrators.

### Denial of service

Threat: a flood of requests or large uploads exhausts the edge.

Controls:

- Put the edge behind a provider with DDoS protection if it is public.
- Set request body limits at Caddy or the upstream.
- Monitor 5xx rate, latency, and file descriptors.
- Do not assume a reverse proxy is a DDoS mitigation.

## Hardening checklist

- [ ] Caddy publishes only `127.0.0.1` in the rootless pattern.
- [ ] Backends publish only loopback, or nothing at all.
- [ ] No `--privileged`, no `--network=host`, no container socket.
- [ ] `admin off`, or the admin endpoint is on a Unix socket/loopback.
- [ ] Caddy image pinned to a specific tag.
- [ ] Caddyfile validated before every restart.
- [ ] Basic auth hashes are not committed.
- [ ] TLS certificates monitored for expiry.
- [ ] Access logs go to stdout/journald, with rotation.
- [ ] `edge/data` backed up and encrypted off-host.
- [ ] Host firewall allows only 80/443 from untrusted networks.
- [ ] Rootless Podman and the host kernel are patched.
- [ ] A rollback Caddyfile exists and has been tested.

## Secrets

- A Caddyfile should contain no plaintext passwords. Use a bcrypt hash for basic auth.
- Upstream credentials, if any, belong in a file with mode `0600` or a Podman secret, not in the Caddyfile in git.
- The internal CA key in `edge/data` is a secret. Treat backups as sensitive.
- Do not paste real tokens into issues, logs, or screenshots.
- If a secret is exposed, rotate it first, then clean up the history. History cleanup alone is not enough.

## SELinux

On Fedora with SELinux enforcing:

- Use `:Z` on bind mounts that Caddy must read/write.
- Check denials with `sudo ausearch -m avc -ts recent`.
- Do not disable SELinux to make a mount work. Fix the label.

## Residual risks

- Pattern B uses a rootful Caddy. It is a small service, but it is privileged. Patch it and keep its config minimal.
- A pod shares a network namespace. A compromised app can reach Caddy on `127.0.0.1`, but not other pods or the host.
- Basic auth has no MFA and no rate limiting in the standard distribution.
- Caddy is not a WAF. It does not inspect request bodies for attacks.
- The examples use `curl -k` for the lab. Do not copy that into production checks.
- The examples do not include a VPN or network ACL. Add one for admin routes.

## Incident response

1. Preserve evidence: do not delete logs or containers.
2. Remove the route or stop the pod if the edge is actively exposing something.
3. Rotate credentials and TLS keys if exposure is suspected.
4. Check `podman ps`, `ss -tlnH`, `journalctl`, and the access logs for unexpected listeners or routes.
5. Restore from a known-good Caddyfile and image tag.
6. Write down what changed, what was observed, and what remains uncertain.

## References

- Caddy security: https://caddyserver.com/docs/
- Podman rootless: https://github.com/containers/podman/blob/main/docs/tutorials/rootless_tutorial.md
- OWASP ASVS: https://owasp.org/www-project-application-security-verification-standard/
- OWASP Secure Headers: https://owasp.org/www-project-secure-headers/
- SELinux: use `ausearch` and `semanage fcontext`; do not disable enforcement.
