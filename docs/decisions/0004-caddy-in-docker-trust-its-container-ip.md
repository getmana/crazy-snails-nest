# 0004. Caddy in Docker in front of the API, trusted by its fixed container address

- **Date:** 2026-11-30
- **Status:** Accepted
- **Supersedes:** [0001](0001-rate-limiting-trust-frontend-by-secret.md), the proxy / `TRUST_PROXY` part only
- **Flow:** [rate-limiting](../flows/rate-limiting.md)

## Context

- [0001](0001-rate-limiting-trust-frontend-by-secret.md) assumed nginx on the Lightsail host
  in front of the API, trusted with `TRUST_PROXY=loopback`.
- The API now ships as a Docker image and runs with Docker Compose on the instance
  (`compose.prod.yaml`). A proxy in another container reaches the API over the Compose
  network, not loopback, so `loopback` would trust nothing. Every caller would then share the
  proxy's address and one rate-limit counter.
- The API's per-IP limits (0001) need the real client address, which the proxy passes in
  `X-Forwarded-For`. The API must believe that header only when it comes from the proxy.
- The instance has 0.5 GB of RAM, and HTTPS certificates must renew without manual steps.

## Decision

- Caddy runs as a second service in `compose.prod.yaml` and terminates HTTPS for
  `api.crazy-snails.com.ua` with its automatic certificates. Certificates live in a named
  volume (`caddy_data`), so they survive container restarts and image updates.
- The Compose network has a fixed subnet, Caddy has a fixed address in it, and automatic
  addresses come from a separate range (`ip_range`), so no other container can take Caddy's.
  `TRUST_PROXY` is set to that address in `compose.prod.yaml`, next to Caddy's `ipv4_address`.
- Caddy ignores incoming `X-Forwarded-*` headers from clients (no `trusted_proxies`), so the
  address it forwards is the one it saw.
- Unchanged from 0001: visitors are limited at Vercel, the frontend server skips the API's
  limits with `X-Frontend-Secret`, and everyone else is limited per IP by the API.

## Alternatives considered

- **nginx + certbot, in containers or on the host.** Works, but needs a certbot renewal job
  and more config for the same result. Not chosen.
- **Caddy on the host, `TRUST_PROXY=loopback` kept.** Keeps 0001's value, but splits the stack
  between systemd and Compose, with two ways to deploy and update. Not chosen.
- **Trust the whole Compose subnet (CIDR).** No fixed address needed, but every container on
  the network could fake `X-Forwarded-For`, and that set grows silently when a service is
  added. Not chosen.

## Consequences

- Caddy's address and `TRUST_PROXY` are pinned in one file and must change together.
- The subnet `172.30.0.0/24` must not collide with another network on the server.
- The API publishes no port. It's reachable only through Caddy.
- `caddy_data` must never be deleted casually: losing it means requesting new certificates,
  which counts against the CA's rate limits.
- The ACME account email comes from a server-only `caddy.env`, so it isn't in the public repo.
  Caddy refuses to start if it's missing.
