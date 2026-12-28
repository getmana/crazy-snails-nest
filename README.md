# basimtuklet — Backend API

REST API for Basimtuklet — a traveller's platform for sharing photo stories and adventures.

**Frontend repo:** [crazy-snails-front](https://github.com/getmana/crazy-snails-front)

---

## What is Basimtuklet?

Basimtuklet is a multi-user platform where each user gets their own subdomain (e.g., `crazysnails.basimtuklet.com`) to publish travel photo-stories and albums.

The idea came from a real frustration with Google Photos: **photo order is unpredictable**, and when photos tell a sequential story — a motorcycle trip, a hiking route, a day in a city — order is everything. Basimtuklet gives users a drag-and-drop canvas to set the exact order, and builds richer formats on top of that foundation:

- **Albums** — viewed as a photo wall, in story mode (photos with comments), or on an interactive map of the journey
- **Stories** — narrative pieces that mix text and photos in flexible layouts
- **Custom section** — a per-user area to highlight whatever matters most to them (a themed album set, a single standout piece, anything)

## About this repo

This is the backend, built as a hands-on learning project to grow NestJS and API design skills through real product development. Active work in progress.

## Tech stack

- **NestJS** + TypeScript
- **Prisma** ORM + **PostgreSQL**
- **Zod** — request validation at the HTTP boundary
- **JWT** + **Passport** — access and refresh tokens, verified against the database on every request
- **argon2** — password hashing
- **pino** (`pino-nestjs`) — structured logging
- **Multer** — file upload (memory storage)
- **@nestjs/throttler** — rate limiting
- **Jest** — unit tests
- **GitHub Actions** — CI and deploys

## Architecture highlights

- **Layering**: Controller → Service → Prisma. Controllers handle routing, guards and validation, and never touch Prisma; services own the business rules and data access.
- **Domain errors**: services throw `DomainException` subclasses that carry an error `code` but no HTTP status. HTTP statuses are assigned in one place, in the error mapper, so services stay framework-agnostic.
- **Single error format**: one catch-all exception filter maps every error to `{ statusCode, code, message }`. That covers domain, validation, Prisma, Nest's own and unexpected errors, with unexpected ones logged and never leaked. `code` is a stable identifier, so the frontend handles i18n and the backend never decides what to show the user. See [Error responses](#error-responses).
- **Storage-agnostic file handling**: the database stores storage keys, never URLs or disk paths, and all file I/O goes through `StorageService` (`saveFile`, `deleteFile`, `getPublicFilePath`). Today files live on local disk and are served under `/uploads/`. Moving to S3, R2 or another object store means swapping the `StorageService` implementation and the static route. Stored keys stay valid, so no database migration is needed.
- **camelCase API over a snake_case schema**: services map request fields to columns, and a global interceptor converts response keys to camelCase.
- **Rate limiting** (`@nestjs/throttler`): 100 requests per minute per IP on every route, and 5 on sign-in to slow down password guessing. Over the limit, the API returns 429 `TOO_MANY_REQUESTS` with a `Retry-After` header. Behind a reverse proxy, `TRUST_PROXY` must be set. The frontend's server sends a shared secret (`FRONTEND_API_SECRET`) and skips these limits, because its visitors are rate-limited in front of it. See `.env.example`.
- **Security headers** (`helmet`): strict defaults on every route, including a content security policy, HSTS and `nosniff`. The public API docs page gets a looser script policy for Scalar's bundle, and uploaded photos may be embedded by other origins. CORS is deliberately off, because only the frontend's server calls the API.
- **Upload hardening**: an image must pass a magic-byte content check *and* an extension allowlist, so a valid image can't be stored or served as HTML.

## Current state

**Implemented**
- **Auth**: sign-in (validated body, argon2), token refresh issuing a new access + refresh pair, sign-out. Deactivated users can't sign in or use existing tokens.
- **Users**: registration (always as `editor`; closed unless `REGISTRATION_ENABLED=true`, otherwise 403 `REGISTRATION_CLOSED`), list, get, update (username, email, locale, admin theme), soft deactivation (admin only). Email and username uniqueness is checked with clear 409 messages.
- **Albums**:
  - create (activity types, countries, date range), public list of published albums, "my albums" (including drafts), get, delete;
  - update with an **ordered photo list** and a preview photo, inside one transaction with ownership checks;
  - published/draft visibility: drafts are visible only to their owner;
  - **per-photo notes** (title, rich-text description, country, date), which back the album story mode.
- **Stories**: create, public list of published stories, "my stories" (including drafts), get, delete, and update of the rich-text content and the hero, pair, gallery and captioned carousel photo sections. Each section keeps its own photo order.
- **Photos**: upload (jpg/jpeg/png/webp, max 10 MB). If the database insert fails, the stored file is cleaned up.
- **Countries**: seed data + list endpoint.
- **Per-user listings**: `GET /users/:id/albums` and `GET /users/:id/stories`, published items only, cursor-paginated.

**Planned / in progress**
- Photo processing pipeline (thumbnails, WebP). Uploads are currently stored as `pending`, with no thumbnails.
- Per-user upload quota (`MAX_PHOTOS_PER_USER`, `MAX_STORAGE_BYTES_PER_USER`), enforced once uploads go directly to S3. Each photo's size is already recorded.
- Interactive map per album
- Custom section
- Per-user subdomains
- Integration / e2e tests against a test database

## API Documentation

Interactive API docs are available at `http://localhost:4000/api-docs` when the server is running (powered by [Scalar](https://scalar.com/) on top of the OpenAPI spec generated by `@nestjs/swagger`).

Request body schemas are derived directly from the existing Zod schemas via `z.toJSONSchema()` — no duplicate type definitions.

## Error responses

Every error response has the same body, and its `statusCode` always matches the HTTP status:

```json
{
  "statusCode": 404,
  "code": "ALBUM_NOT_FOUND",
  "message": "Album with id 7 not found"
}
```

- **`code`** is the stable, machine-readable part, meant for frontend logic and translations. Every code a client can receive is listed in `PUBLIC_ERROR_CODES` (`src/constants/error-codes.ts`), and the response type allows no other. Errors without an application code, such as a malformed path parameter, malformed JSON or an unknown route, use the HTTP status name: `BAD_REQUEST`, `UNAUTHORIZED`, `NOT_FOUND`, `PAYLOAD_TOO_LARGE` (a photo over 10 MB) or `TOO_MANY_REQUESTS` (rate limit hit). Any other status the API doesn't expect keeps its HTTP status and returns `HTTP_ERROR`.
- **`message`** is a human-readable description. For validation errors (`400 VALIDATION_FAILED`), it joins every failed rule into one sentence list.
- **Unexpected errors** always return `500 INTERNAL_SERVER_ERROR` with a generic message; the details are logged on the server only.

The full mapping from each error type to its status and code is in [docs/ARCHITECTURE.md § Error handling](docs/ARCHITECTURE.md#6-error-handling).

## Running locally

Requires Node 24 (see `.nvmrc`) and a PostgreSQL database.

```bash
npm install
```

```bash
cp .env.example .env     # then fill in the values; each variable is described there
npx prisma generate      # generate the Prisma client (also after every schema change)
npx prisma migrate dev   # apply migrations
npx prisma db seed       # seed countries
npm run start:dev
```

## Testing

The suite contains **unit tests only**. They need no database or running server, because Prisma and other collaborators are mocked through Nest's testing module.

What's covered:
- **Services**: albums, stories, users, photos, countries, auth, shared users and storage. The tests cover business rules and their failure paths:
  - ownership checks, and published vs draft visibility;
  - PATCH semantics for photo sections, and stale-preview handling;
  - email/username uniqueness, and the default role;
  - cleanup of an uploaded file when the database insert fails.
- **Guards**: role checks, self-or-admin, and optional authentication.
- **Upload validation**: the image extension allowlist.
- **Security contracts**:
  - passwords are stored hashed and never returned or selected;
  - access and refresh tokens are signed with separate secrets and the right expiry;
  - deactivated users are rejected.

Where it adds confidence, the tests use the real library instead of a mock: argon2 hashing, JWT signing and verification, and Nest's real `ExecutionContext` for guards. The file system and clock are stubbed, so storage tests never touch the disk.

Specs live next to the code they test (`*.spec.ts`).

```bash
npm test                                   # run all tests
npm run test:watch                         # re-run on change
npm run test:cov                           # with coverage report (./coverage)
npx jest --testPathPatterns albums.service # run a single spec
npm run typecheck                          # type-check app code and specs
```

Jest only transpiles TypeScript and doesn't type-check, so `npm run typecheck` is the step that catches type errors in specs.

**Automation**
- **Pre-commit hook** (Husky + lint-staged): runs ESLint and only the tests related to the staged files. It then runs an optional AI code review of the staged diff (`scripts/ai-review.sh`), with read-only tool permissions and a confirm prompt. Skip the review for one commit with `SKIP_AI_REVIEW=1`.
- **CI** (GitHub Actions, on every pull request and push to `master`): lint, type-check, build and the full test suite. Passing CI is required before merging to `master`.

## License

The source code is licensed under the [MIT License](LICENSE).

The name **Basimtuklet**, the name and logo of **CrazySnails**, and any associated content (text, photographs, design assets) are the property of Anastasia Hetman © 2025. All rights reserved. The MIT license does not extend to these materials.
