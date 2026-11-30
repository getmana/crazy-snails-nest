# 0003. Pooled URL for the API, direct URL for migrations, guarded by `migrate:deploy`

- **Date:** 2026-11-30
- **Status:** Accepted

## Context

- Production uses Neon, which offers two kinds of connection string: pooled (through PgBouncer
  in transaction mode) and direct. Neon recommends the pooled one by default and lists schema
  migrations among the uses that need a direct connection
  ([connection pooling](https://neon.com/docs/connect/connection-pooling)).
- Neon's Prisma guide says migrations use the direct URL "because PgBouncer runs in transaction
  mode and Prisma's CLI needs a single connection". A migration run through the pooler can leave
  an advisory lock held and fail with `P1002` ([Prisma guide](https://neon.com/docs/guides/prisma)).
- `prisma.config.ts` gives the Prisma CLI `DIRECT_DATABASE_URL ?? DATABASE_URL`, so local
  development needs only `DATABASE_URL`. In production that same fallback means a missing
  `DIRECT_DATABASE_URL` silently sends migrations through the pooler. You'd find out partway
  through a deploy, as an unclear error or a hang.
- The deploy order is: pull the new image, run migrations, then `docker compose up -d`.

## Decision

- The API connects through the pooled `DATABASE_URL`. The Prisma CLI uses the direct
  `DIRECT_DATABASE_URL`.
- Production migrations run only through `npm run migrate:deploy`. It runs
  `prisma migrate deploy`, but first fails with "DIRECT_DATABASE_URL must be set for migrations"
  if the variable is unset or empty. It stops before Prisma runs, so nothing connects.
- Local development keeps `npx prisma migrate dev` unchanged.

## Alternatives considered

- **One direct URL for everything.** Valid for a single long-running server, but it gives up
  Neon's recommended setup (pooled by default) and the room to grow. Not chosen.
- **A production rule in the Zod `envSchema`.** Rejected. The API starts after migrations in the
  deploy order, so the check runs too late. It would also make the API require a variable it
  never reads.
- **Throwing in `prisma.config.ts` when `NODE_ENV=production`.** Rejected. The config loads for
  every Prisma command, so it would also break `prisma generate`, which needs no database,
  wherever the build runs with `NODE_ENV=production`.
- **A check in the deploy script.** Rejected. Every deploy path (a manual runbook, GitHub
  Actions) would have to repeat it. The npm script lives in the repo, and every path calls it.

## Consequences

- Every deploy path runs migrations with `npm run migrate:deploy`, never `npx prisma migrate deploy`
  directly.
- The migrate step must get `DIRECT_DATABASE_URL` through the process environment, for example
  compose's `env_file:` or `--env-file`, or an exported variable. The guard is a shell check
  that runs before `prisma.config.ts` loads `.env`, so a value that exists only in a `.env` file
  fails the guard.
- Seeds and backfills keep using `DATABASE_URL`, which is fine for data-only work.
