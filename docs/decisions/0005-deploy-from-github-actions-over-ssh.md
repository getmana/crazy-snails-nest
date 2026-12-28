# 0005. Deploy from GitHub Actions over SSH, on every merge to `master`

- **Date:** 2026-12-28
- **Status:** Accepted

## Context

- The API runs with Docker Compose on one Lightsail instance ([0004](0004-caddy-in-docker-trust-its-container-ip.md)).
  Deploys were done by hand: build on a laptop, push to GHCR, copy the config, migrate, restart.
- Migrations must run with the direct database URL, before the new API starts
  ([0003](0003-production-migrations-direct-url-guard.md)). The running API doesn't need that URL.
- The repo and the image are public, so neither may contain secrets.
- The instance has 0.5 GB of RAM, so it can't build the image and shouldn't run extra services.

## Decision

- A push to `master` that changes more than docs deploys automatically, with no manual approval:
  CI, then build and push the image, then deploy.
- GitHub Actions connects to the server over SSH with its own key, stored as a secret of the
  `production` environment, which only `master` can use. The server's host key is pinned.
- The deploy steps live in `deploy/deploy.sh`, which runs on the server. The workflow and a person
  deploying by hand use the same script.
- Images are tagged with the commit's short SHA, and the server records the deployed tag in `.env`.
- Migrations run in a one-off `migrate` Compose service. `DIRECT_DATABASE_URL` is only in its
  `migrate.env`, on the server. GitHub never gets the production env values.

## Alternatives considered

- **The server pulls new images itself (a cron job or a watcher container).** No inbound SSH from
  GitHub and no deploy key. But it needs its own way to run migrations first, to update the Compose
  file and to report failures, and a watcher uses memory on a small server. Not chosen.
- **A self-hosted GitHub runner on the server.** No inbound SSH either, but it uses memory all the
  time, and on a public repo a pull request from a fork could run code on the server. Rejected.
- **A third-party SSH action.** Shorter workflow, but someone else's code would handle the deploy
  key. Plain `ssh` and `scp` do the same. Not chosen.
- **Manual approval before each deploy.** Safer for a team, but here the same person merges and
  approves. It can be added later as a required reviewer on the environment. Not chosen.

## Consequences

- Merging means deploying. Unfinished work stays on a branch.
- The deploy key is as powerful as root on the server, because `ubuntu` is in the `docker` group.
  If it leaks, remove it from `authorized_keys` and create a new one.
- Port 22 stays open to all addresses, because GitHub's runners have no fixed IP. Access depends on
  SSH keys only.
- The old API serves while migrations run, so each migration must work with the previous version of
  the code.
- Each deploy restarts the single API container, so there's a short interruption.
- Rolling back means starting an older tag. The database schema isn't rolled back.
