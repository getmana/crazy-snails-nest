# Architecture

**Status: reference, not rulebook.** This file explains how the API works and why. The rules
that must be followed, and the decisions behind them, live in `CLAUDE.md`. If this file and
`CLAUDE.md` disagree, `CLAUDE.md` wins.

**Changing the architecture:** discuss first, then record. A new rule or decision is agreed,
added to `CLAUDE.md` (decisions log), and applied to code and to this file in one commit.
Factual staleness (a renamed file, a moved function) can simply be fixed here.

Last verified against commit `4b20851`. Statements cite the file they were read from, plus the
function or symbol where that helps (`file` → `symbol`). Line numbers are left out on purpose:
they go stale with every edit. Where behaviour comes from a library rather than this code, it says so.

## 1. Stack and runtime

| Concern | Technology |
| --- | --- |
| Framework | NestJS on Express (`@nestjs/platform-express`) |
| Database / ORM | PostgreSQL via Prisma 7 (`prisma-client` generator, `moduleFormat = "cjs"`, output in `src/generated/prisma`, gitignored) with the `@prisma/adapter-pg` driver adapter. Prisma types and enums are imported from `src/generated/prisma/client` |
| Validation | Zod |
| Auth | Passport + `passport-jwt` and `@nestjs/jwt`; passwords hashed with argon2 |
| Logging | pino, through `pino-nestjs` |
| Rate limiting | `@nestjs/throttler`, in-memory storage |
| Security headers | `helmet` |
| API docs | OpenAPI document from `@nestjs/swagger`, rendered by Scalar |
| Tests | Jest + ts-jest |

Installed versions are in `package.json`, and the Node version is in `.nvmrc`. Where behaviour
depends on a major version, the sentence describing it names that version.

## 2. Bootstrap and request lifecycle

`src/main.ts` → `bootstrap` creates the app and configures, in order:

1. The pino logger replaces Nest's logger (`app.useLogger`).
2. `helmet()` is registered as the first middleware, so its headers apply to every route, static files included. See Security headers below.
3. If `TRUST_PROXY` is set, it's passed to Express's `trust proxy` setting, so `req.ip` is the client's IP behind a reverse proxy. Rate limiting depends on it. Unset, Express's default applies: no proxy is trusted.
4. Uploaded files are served statically from `<cwd>/uploads` under the `/uploads/` prefix (`app.useStaticAssets`, `FILE_UPLOAD_URL` in `src/constants/index.ts`).
5. One global exception filter, `AllExceptionsFilter`, is registered (`app.useGlobalFilters`). See [Error handling](#6-error-handling).
6. A global `CamelCaseInterceptor` is registered (`app.useGlobalInterceptors`).
7. The OpenAPI document is built from controller decorators and served by Scalar at `/api-docs`.
8. The server listens on `PORT`, falling back to `3000`.

A typical authenticated request passes through these stages:
- the global `ThrottlerGuard` (see Rate limiting below);
- the guard (`AuthGuard('jwt')`, which runs the JWT strategy);
- the parameter pipes (`ParseIntPipe` and `ZodValidationPipe`);
- the controller method, then the service method, then Prisma;
- on the way out, the `CamelCaseInterceptor`.

If anything throws along the way, `AllExceptionsFilter` produces the response.

**Rate limiting.** (How it fits with the frontend and Vercel, in plain language: [docs/flows/rate-limiting.md](flows/rate-limiting.md).) `ThrottlerModule.forRootAsync` (options from `createThrottlerOptions` in `src/config/throttler.config.ts`) and `ThrottlerGuard`, registered as `APP_GUARD` in `src/app.module.ts`, limit every route to `DEFAULT_RATE_LIMIT` requests per IP per `RATE_LIMIT_WINDOW_MS`. `POST /auth/sign-in` overrides it with `@Throttle` to `SIGN_IN_RATE_LIMIT` (`auth.controller.ts` → `signin`). The constants are in `src/constants/index.ts`.
- Over the limit, the guard throws a `ThrottlerException` (an `HttpException`), sent as 429 `TOO_MANY_REQUESTS` with a `Retry-After` header in seconds. The header is set by the guard and survives the filter.
- Counters are kept in memory: they reset on restart and aren't shared between instances. That's fine for one instance; several instances would need a shared store such as Redis.
- The client is identified by `req.ip` (library behaviour: `ThrottlerGuard.getTracker` in `node_modules/@nestjs/throttler/dist/throttler.guard.js`), so behind a proxy `TRUST_PROXY` must be set, or all clients share the proxy's counter.
- **The frontend server skips every limit, the sign-in one included.** It calls the API from shared hosting IPs (Vercel), so per-IP counting would put all visitors on one counter; visitors are rate-limited in front of it by a Vercel firewall rule instead. A request skips when its `X-Frontend-Secret` header matches the `FRONTEND_API_SECRET` env variable (`skipIf` → `isTrustedFrontend`, a constant-time comparison of SHA-256 hashes). With the variable unset, nothing skips. A leaked secret bypasses rate limiting only, not authentication.

**Security headers.** (Why: [decision 0002](decisions/0002-security-headers-helmet-no-cors.md).) `helmet()` with its defaults (helmet 8) sets, among others, a strict `Content-Security-Policy`, `Cross-Origin-Resource-Policy: same-origin`, `Strict-Transport-Security`, `X-Content-Type-Options: nosniff` and `X-Frame-Options: SAMEORIGIN`, and removes `X-Powered-By`. Two routes override one header each, with helpers from `src/config/security-headers.config.ts`:
- `/api-docs` adds `apiDocsContentSecurityPolicy` after the global helmet, which replaces the CSP header. Its `script-src` also allows `'unsafe-inline'` and `API_DOCS_SCRIPT_URL`, because Scalar's page loads its bundle from that URL and starts it with an inline script. `apiReference` is given the same URL as `cdn`, so the page and the policy can't drift apart. Every other directive keeps helmet's default.
- `/uploads` sets `Cross-Origin-Resource-Policy: cross-origin` through `useStaticAssets`' `setHeaders` (`allowCrossOriginEmbedding`), so a page on the frontend's origin can show the photos directly.
- These headers only affect browsers. Most JSON traffic comes from the frontend's server, where they do nothing; they matter for `/uploads`, `/api-docs` and anyone opening the API in a browser.

**CORS is not enabled.** `enableCors` is never called, so the API sends no `Access-Control-Allow-*` headers and browsers on other origins can't read its responses. That's on purpose: the frontend calls the API only from its server, and its browser code talks to its own Next.js routes. Images loaded with `<img>` aren't subject to CORS. Enable CORS only for a concrete browser-to-API call, with an explicit origin list, never `*`.

## 3. Layering

| Layer | What it does | Evidence |
| --- | --- | --- |
| Controller | Routing, Swagger decorators, guards, parsing/validation of params, query and body, then delegation to one service call | `src/modules/*/*.controller.ts` |
| Service | Business rules, ownership checks, mapping DTO fields to DB columns, Prisma calls | `src/modules/*/*.service.ts` |
| Data access | `PrismaService` extends `PrismaClient` and passes it a `PrismaPg` adapter built from `DATABASE_URL` (`ConfigService.getOrThrow`); there is no separate repository layer | `src/modules/prisma/prisma.service.ts` |

- **No controller references Prisma.** Every Prisma use is in a service file or a module provider list: `albums.service.ts`, `notes.service.ts`, `stories.service.ts`, `users.service.ts`, `countries.service.ts`, `photos.service.ts`, `shared-users.service.ts`, `src/modules/prisma/prisma.module.ts`.
- **Every controller method makes one service call.** For example, sign-in calls only `AuthService.signin`, which validates the credentials and issues the tokens (`src/modules/auth/auth.controller.ts` → `signin`).
- **Module folder layout.** The root of each folder in `src/modules/` holds only `*.module.ts`, `*.controller.ts`, `*.service.ts` and `*.spec.ts` files. Other files sit in subfolders by kind: `dto/` (albums, auth, photos, stories, users), `utils/` (stories) and `strategies/` (auth).
- **App-level configuration** that needs code (not just a value) lives in `src/config/`: the throttler options (`throttler.config.ts`), env validation (`env.config.ts`) and the security-header helpers (`security-headers.config.ts`).
- **Module-internal helpers** live in the module's `utils/` folder, even with a single user. Example: the pure photo-layout helpers that `StoriesService` uses for its uniqueness check (`src/modules/stories/utils/index.ts`). `src/utils/` holds domain-free helpers used outside a single module: `paginate`, `toJsonInput` (albums, stories), `zodToApiSchema` (albums, auth, stories, users), `prismaEnumValues` (albums, users) and `camelcaseKeys` (the global interceptor). `getErrorMessage` is exported there but has no importer.
- **Imports.** Code outside the current folder is imported with a `src/…` path, never `../`, and folders with an `index.ts` barrel are imported through the barrel. ESLint enforces both (§10, Lint configuration).
- **Field naming.** Request DTOs are camelCase, and services map them to snake_case columns by hand, e.g. `title_en: titleEn` in `stories.service.ts` and `albums.service.ts`. The global `CamelCaseInterceptor` converts response keys back to camelCase (`src/interceptors/camel-case.interceptor.ts`). Its `camelcaseKeys` recurses only into arrays and plain objects (`constructor === Object`, `src/utils/camelcaseKeys.ts`), so values such as `Date` pass through unchanged.
- **Response shapes.** Most services return Prisma results directly, including the nested `include` trees. Shapes used by several queries, or long ones, are module-level constants with `satisfies`: `storyPhotoIncludes` in `stories.service.ts`, `albumDetailIncludes` in `albums.service.ts` (`Prisma.*Include`), and `userSelect` in `users.service.ts` (`Prisma.UserSelect`). Short one-off shapes are written inline. A few methods build the response object themselves: `UsersService.createUser` and `PhotosService.create`, which returns `CreatePhotoDto` (`src/modules/photos/dto/create-photo.dto.ts`).
- **Exceptions from services.** Services throw `DomainException` subclasses for business rule outcomes and `InfrastructureException` subclasses for infrastructure failures. Both carry an error `code` and no HTTP status (`src/exceptions/`). No `*.service.ts` throws a Nest `HttpException` (grep over `src/modules`). HTTP statuses are assigned in the error mapper (§6).
- **Transactions.** Two update methods run inside an interactive `$transaction`:
  - `AlbumsService.update`: ownership check, preview check, note cleanup and the update (`src/modules/albums/albums.service.ts` → `update`).
  - `StoriesService.update` (`src/modules/stories/stories.service.ts` → `update`) runs these steps in order:
    1. it locks the story row with `SELECT … FOR UPDATE`, limited to the owner, through a parameterised `tx.$queryRaw` (`lockOwnedStory`). A missing or foreign story throws `StoryNotFoundException`;
    2. if any photo field is sent, it checks the photos are owned (`assertPhotosOwned`) and checks for cross-section duplicates (`assertNoDuplicatedPhotos`);
    3. it applies the update.
- **Ownership checks count unique ids.** `StoriesService.assertPhotosOwned` deduplicates with a `Set` before counting, and `AlbumsService.update` compares the count with `new Set(albumPhotoIds).size`. A repeated owned photo is therefore never reported as not owned.
- **Compensating action.** If `photo.create` fails after the file has been saved, `PhotosService.create` deletes the file and rethrows the original DB error (`src/modules/photos/photos.service.ts` → `create`, the `.catch` on the insert).

## 4. Authentication and authorization

- **Tokens.** `AuthService.getTokens` signs two JWTs with the payload `{ sub, email }`:
  - an access token with `JWT_SECRET`, expiring in `15m`;
  - a refresh token with `REFRESH_SECRET`, expiring in `7d`.

  Both are returned in the response body (`src/modules/auth/auth.service.ts` → `getTokens`).
- **Strategies.** There are two Passport strategies:
  - `jwt` reads `JWT_SECRET` (`src/modules/auth/strategies/jwt.strategy.ts`);
  - `jwt-refresh` reads `REFRESH_SECRET` (`jwt-refresh.strategy.ts`).

  Both take the token from the `Authorization: Bearer` header (`ExtractJwt.fromAuthHeaderAsBearerToken`). Both look the user up on every request with `SharedUsersService.findActiveByEmail(payload.email)`, which filters `is_active: true`, and attach `{ id, email, role }` to `request.user` (`validate` in each strategy). When no active user is found, the strategies throw an `UnauthorizedException` with `AUTH_USER_NOT_FOUND`. These strategies run inside the authentication guard, not in the service layer.
- **Sign-in.** The body is validated with `signInSchema` in the controller. The controller then makes one call, `AuthService.signin(credentials)`. That method calls `SharedUsersService.validateUser`, which loads the active user by email and checks the password with `argon2.verify`, and then issues the tokens. An unknown email and a wrong password both throw the same `InvalidCredentialsException` (`shared-users.service.ts` → `validateUser`), which is returned as 401 `INVALID_CREDENTIALS`. No tokens are issued in that case. The route allows 5 attempts per IP per minute, then returns 429 `TOO_MANY_REQUESTS` (see Rate limiting in §2).
- **Refresh.** `POST /auth/refresh` delegates straight to `AuthService.refreshToken`, with no error handling in the controller (`auth.controller.ts` → `refresh`).
- **Sign-out.** It clears a `refresh_token` cookie, which is `secure` in production (`auth.controller.ts` → `signout`). The API never sets that cookie; see "Token transport" under Open questions in `CLAUDE.md`.
- **Guards** (`src/guards/`):
  - `AuthGuard('jwt')`: the request must be authenticated.
  - `OptionalJwtGuard`: if a token is present, the user is attached. With no `Authorization` header, `user` is `null`. If a header is present but invalid, the request gets a 401 (`src/guards/optional-jwt.guard.ts` → `handleRequest`). It's used on public read routes so owners can see their unpublished content, e.g. `GET /albums/:id` and `GET /stories/:id`.
  - `RolesGuard` together with `@Roles(...)`: reads the route's roles metadata through `Reflector` and returns 403 `INSUFFICIENT_PERMISSIONS` (`src/guards/roles.guard.ts`, `src/decorators/roles.decorator.ts`). It's used on `DELETE /users/:id`, with `@Roles('admin')` (`src/modules/users/users.controller.ts`).
  - `SelfOrAdminGuard`: allows the request when the user is an admin or `user.id === +params.id` (`src/guards/self-or-admin.guard.ts`). It's used on `PATCH /users/:id`.
  - `RegistrationEnabledGuard`: lets the request through only when the `REGISTRATION_ENABLED` env variable is exactly `"true"`. A missing or any other value returns 403 `REGISTRATION_CLOSED` (`src/guards/registration-enabled.guard.ts`). It's used on `POST /users`. Its Swagger description always says registration is closed, whatever the flag's value.
- **Current user.** `@CurrentUser()` reads `request.user` (`src/decorators/current-user.decorator.ts`). Its type comes from a module augmentation of Express's `Request` (`src/@types/express/index.d.ts`).
- **Roles.** New users are always created with `Role.editor` (`src/modules/users/users.service.ts` → `createUser`). `CreateUserDto` has no `role` field (`src/modules/users/dto/users.dto.ts`).
- **Ownership rules** are applied inside the Prisma `where` clauses. For example, `where: { id, user_id: userId }` on updates; on deletes, `user_id` is omitted for admins (`albums.service.ts`, `stories.service.ts` → `remove`).
- **Unpublished content** is reported to non-owners as not found. `EntityNotPublished` maps to 404, and its messages read "… with id N not found" (`albums.service.ts`, `stories.service.ts`, `notes.service.ts`).

## 5. Validation

| What is validated | Mechanism | Evidence |
| --- | --- | --- |
| Request body and query | A Zod schema from the module's `dto/` folder, passed to `ZodValidationPipe`, which calls `schema.parse(value)` | `src/pipes/zod-validation.pipe.ts` → `transform` |
| Where the pipe is applied | Per parameter, e.g. `@Body(new ZodValidationPipe(UpdateAlbumSchema))`, `@Body(new ZodValidationPipe(signInSchema))`, `@Query(new ZodValidationPipe(PaginationSchema))`, `@Body(new ZodValidationPipe(createUserSchema))` | `albums.controller.ts`, `stories.controller.ts`, `auth.controller.ts`, `users.controller.ts` |
| Path params | `ParseIntPipe` | all controllers with `:id` routes |
| Pagination | `PaginationSchema`: `cursor` coerced to a positive int; `limit` coerced, between 1 and 100, defaulting to 20 | `src/dto/pagination.dto.ts` |
| Cross-field rules (within one request) | `.refine` on the schema: photo ids unique and the preview photo among them (`update-album.dto.ts`); photo ids unique across all story sections (`update-story.dto.ts`); `titleEn` or `titleUk` required (`create-album.dto.ts`, `create-story.dto.ts`) | listed |
| Rich text | `TiptapDocumentSchema`: `{ type: 'doc', content: unknown[] }`, with the inferred type exported as `TiptapDocument` | `src/dto/tiptap.dto.ts` |
| Uploaded file | Size: Multer's `limits.fileSize` (10 MB), set on the route's `FileInterceptor('file', …)`; Multer stops reading at the limit, and the request gets 413 `PAYLOAD_TOO_LARGE`. Type: `ParseFilePipe` with `FileTypeValidator` and `ImageExtensionValidator` (`.jpg`, `.jpeg`, `.png`, `.webp`, case-insensitive), failing with 400 `BAD_REQUEST` | `src/modules/photos/photos.controller.ts`, `src/constants/index.ts` (`ALLOWED_IMAGE_*`, `MAX_IMAGE_SIZE`), `src/pipes/image-extension.validator.ts` |
| Business rules | Checked in services: photo ownership (`AlbumsService.update`, `StoriesService.assertPhotosOwned`); story photo uniqueness against the **stored** sections (`StoriesService.assertNoDuplicatedPhotos`); note ownership (`NotesService.verifyOwnership`); active user (`SharedUsersService.assertActiveUser`); email/username uniqueness (`UsersService.findExistingUser`) | listed |

- Zod's `parse` throws `ZodError` on invalid input, which the error mapper turns into 400 `VALIDATION_FAILED` (§6).
- In Nest 11, `FileTypeValidator` checks the file's content by its magic bytes (library behaviour: `node_modules/@nestjs/common/pipes/file/file-type.validator.js`).
- **Story photo uniqueness is checked in two places.**
  - The DTO refine rejects duplicates inside one request with a 400.
  - `StoriesService.update` then builds the story's photo layout as it will be after the update: sections sent in the request replace the stored ones, omitted sections keep their stored photos, and a hero sent as `null` clears the stored hero (`src/modules/stories/utils/index.ts` → `resolveStoryPhotoIds`). Any id appearing twice gives `StoryPhotoDuplicatedException` → 422.
- Swagger request bodies are generated from the Zod schemas with Zod 4's `z.toJSONSchema`, mapping `ZodDate` to `string`/`date-time` (`src/utils/zodToApiSchema.ts`). The photo upload is the exception: its multipart body is described by hand in `photos.controller.ts`.

## 6. Error handling

Two exception hierarchies exist. Both are abstract base classes that require an instance `code`, set `name` from the subclass, and carry no HTTP status:
- `DomainException` (`src/exceptions/domain.exception.ts`): business rule outcomes, such as not found, not owned, duplicated or conflict. Its HTTP status comes from the mapper's registry.
- `InfrastructureException` (`src/exceptions/infrastructure.exception.ts`): failures outside the business rules. It has two subclasses:
  - `FileWriteException`, thrown by `StorageService.saveFile` with the fixed message "Failed to save file" (`src/modules/shared/storage/storage.service.ts`);
  - `TokenGenerationFailedException`, thrown by `AuthService.getTokens` when JWT signing fails (`src/modules/auth/auth.service.ts`).

  Infrastructure exceptions always map to 500 and need no registry entry.

Every other file in `src/exceptions/` extends `DomainException`. All exceptions are exported from the `src/exceptions` barrel.

**One filter, one response shape.** `AllExceptionsFilter` is decorated with `@Catch()`, so it catches everything (`src/filters/all-exceptions.filter.ts`). It passes the error to the pure function `toErrorResponse` (`src/filters/error-response.ts`) and writes the result as both the HTTP status and the JSON body. Every error response has the shape `{ statusCode, code, message }` (the `ErrorResponse` type in `error-response.ts`).

All evidence in this table is in `src/filters/error-response.ts`:

| Thrown | Status | `code` | `message` | Evidence |
| --- | --- | --- | --- | --- |
| `ZodError` | 400 | `VALIDATION_FAILED` | issue messages joined with `'. '` | `toErrorResponse`, `MESSAGE_SEPARATOR` |
| `AlbumNotFound`, `StoryNotFound`, `NoteNotFound`, `ActiveUserNotFound`, `EntityNotPublished` | 404 | the exception's `code` | the exception's message | `DOMAIN_EXCEPTION_STATUS` (registry), `fromDomainException` |
| `PhotoNotOwned` | 403 | ″ | ″ | ″ |
| `PreviewPhotoInvalid`, `StoryPhotoDuplicated`, `CountryCodesNotFound` | 422 | ″ | ″ | ″ |
| `UserAlreadyExists` | 409 | ″ | ″ | ″ |
| `InvalidCredentials` | 401 | ″ | ″ | ″ |
| A `DomainException` subclass missing from the registry | 500 | `INTERNAL_SERVER_ERROR` | `'Internal server error'` | `fromDomainException`, `INTERNAL_ERROR_RESPONSE` |
| Any `InfrastructureException` (`FileWriteException`, `TokenGenerationFailedException`) | 500 | the exception's `code` (`FILE_WRITE_TO_STORAGE_ERROR`, `TOKEN_GENERATION_FAILED`) | the exception's message | the `InfrastructureException` branch of `toErrorResponse` |
| Prisma `P2025` / `P2002` | 404 / 409 | `RECORD_NOT_FOUND` / `UNIQUE_CONSTRAINT_VIOLATION` | fixed text | `PRISMA_ERROR_RESPONSES` |
| Any other Prisma known-request error | 500 | `INTERNAL_SERVER_ERROR` | `'Internal server error'` | the Prisma branch of `toErrorResponse` |
| `HttpException` (guards, strategies, `ParseIntPipe`, `ParseFilePipe`, malformed JSON bodies, unknown routes, Multer limits, the rate limiter) | `getStatus()` | the response's `code` if it carries a public one; otherwise the status name if it's in `HTTP_STATUS_ERROR_CODES` (`BAD_REQUEST`, `UNAUTHORIZED`, `NOT_FOUND`, `PAYLOAD_TOO_LARGE`, `TOO_MANY_REQUESTS`); otherwise `HTTP_ERROR` | the response's `message`; an array is joined with `'. '` | `fromHttpException`, `isPublicErrorCode` |
| Anything else | 500 | `INTERNAL_SERVER_ERROR` | `'Internal server error'` | `INTERNAL_ERROR_RESPONSE` |

- **Statuses for domain exceptions** live in the mapper's registry (`DOMAIN_EXCEPTION_STATUS`), not on the exception classes. The registry is searched with `instanceof`, so subclasses inherit their parent's status.
- **Infrastructure exceptions** are matched by their base class in a single branch, so a new subclass needs only a code. Their message is returned to the client unchanged; today both messages are fixed strings set where the exception is thrown.
- **The status-name fallback** uses the reverse mapping of Nest's numeric `HttpStatus` enum (`HttpStatus[statusCode]` in `fromHttpException`). For example, `HttpStatus[401]` is `'UNAUTHORIZED'` (library behaviour). Only the names in `HTTP_STATUS_ERROR_CODES` are sent; any other status (e.g. 403 from a guard that returns `false`, or 405) keeps its HTTP status and gets the code `HTTP_ERROR`.
- **Codes are typed.** `ErrorResponse.code` is `PublicErrorCode`, and both exception bases type `code` as `ErrorCode`, so every branch except `fromHttpException` is checked at compile time. `fromHttpException` narrows at runtime with `isPublicErrorCode`, because its codes come from Nest, guards and Passport.
- **Multer limit errors** are converted to `PayloadTooLargeException` by `@nestjs/platform-express` (library behaviour: `node_modules/@nestjs/platform-express/multer/multer/multer.utils.js`, the `LIMIT_FILE_SIZE` case), so they reach the `HttpException` branch and are sent as 413 `PAYLOAD_TOO_LARGE`.
- **Logging.** The filter logs an error for responses whose code is `INTERNAL_SERVER_ERROR` (`AllExceptionsFilter.catch`): unknown errors, unregistered domain exceptions and unhandled Prisma codes. It logs a warning for `HTTP_ERROR`, so an unlisted status shows up in the logs. Infrastructure exceptions are logged with the underlying error where they're thrown (`auth.service.ts`, `storage.service.ts`), not by the filter.
- **List endpoints:** `findManyPaginated` converts a `P2025` from the list query into an empty page `{ items: [], nextCursor: null }` (`src/utils/paginate.ts`).

Error codes are defined centrally in `src/constants/error-codes.ts`, exported from the `src/constants` barrel:
- `ErrorCodes`: the application codes (type `ErrorCode`);
- `HTTP_STATUS_ERROR_CODES`: the `HttpStatus` names the mapper may send, checked against `HttpStatus` with `satisfies`;
- `PUBLIC_ERROR_CODES` (type `PublicErrorCode`): both lists combined, i.e. every code a client can receive. The frontend mirrors this list by hand.

`COUNTRY_CODES_NOT_FOUND` is in the list but can't occur today: its only thrower, `CountriesService.findIdsByCodes`, has no caller.

## 7. Module dependencies

```
AppModule
├── ConfigModule.forRoot({ isGlobal: true })        (global)
├── LoggerModule.forRoot(pino)
├── PrismaModule                                    (@Global → PrismaService)
├── StorageModule                                   (→ StorageService)
├── UsersModule
├── CountriesModule                                 (exports CountriesService)
├── AuthModule ──────────┐
├── AlbumsModule ────────┼──► SharedModule          (→ SharedUsersService)
├── StoriesModule ───────┘
└── PhotosModule ──► StorageModule
```

| Module | Imports | Providers | Exports | Evidence |
| --- | --- | --- | --- | --- |
| `AppModule` | Config (global), Countries, Users, Prisma, Auth, Albums, Storage, Logger, Photos, Stories | — | — | `src/app.module.ts` |
| `PrismaModule` (`@Global`) | — | `PrismaService` | `PrismaService` | `src/modules/prisma/prisma.module.ts` |
| `SharedModule` | — | `SharedUsersService` | `SharedUsersService` | `src/modules/shared/users/shared.module.ts` |
| `StorageModule` | — | `StorageService` | `StorageService` | `src/modules/shared/storage/storage.module.ts` |
| `AuthModule` | Shared, Passport, `JwtModule.registerAsync` | `AuthService`, `JwtStrategy`, `JwtRefreshStrategy` | — | `src/modules/auth/auth.module.ts` |
| `AlbumsModule` | Shared | `AlbumsService`, `NotesService` | `AlbumsService` | `src/modules/albums/albums.module.ts` |
| `StoriesModule` | Shared | `StoriesService` | `StoriesService` | `src/modules/stories/stories.module.ts` |
| `PhotosModule` | Storage | `PhotosService` | — | `src/modules/photos/photos.module.ts` |
| `UsersModule` | — | `UsersService` | — | `src/modules/users/users.module.ts` |
| `CountriesModule` | — | `CountriesService` | `CountriesService` | `src/modules/countries/countries.module.ts` |

- **`PrismaService` is a single instance** shared by every module, because `PrismaModule` is `@Global` and no other module registers `PrismaService` in its own `providers` or imports `PrismaModule`.
- **Cross-module service use goes through `SharedUsersService`**, which `AuthService`, `AlbumsService` and `StoriesService` inject (constructors in their service files).
- **Some exports have no importer.** `AlbumsService`, `StoriesService` and `CountriesService` are exported, but no other feature module imports their modules (`grep` for each module name across `src/modules/*/**.module.ts`).
- **User-scoped list routes live with the resource they return.** `GET /users/:id/albums` is defined in `AlbumsModule` (`src/modules/albums/user-albums.controller.ts`) and `GET /users/:id/stories` in `StoriesModule` (`src/modules/stories/user-stories.controller.ts`). Both controllers use `@Controller('users')`. Both routes call `assertActiveUser` before listing, via `findManyByUser` in the respective services.
- **Notes** are served under albums (`/albums/:id/photos/:photoId/note`), by `NotesService` in `AlbumsModule` (the note routes in `src/modules/albums/albums.controller.ts`, and `src/modules/albums/notes.service.ts`).

## 8. Configuration and logging

- `ConfigModule` is global (`isGlobal: true` in `src/app.module.ts`), so `ConfigService` can be injected anywhere.
- **Env validation at boot.** `ConfigModule.forRoot` gets `validate: validateEnv` (`src/config/env.config.ts`). `@nestjs/config` calls it once with `.env` merged over `process.env`, before any provider is created. If any rule fails it throws and the app doesn't start. The single error lists every failing variable with a message and never its value. The rules (Zod `envSchema`; an empty string counts as unset):
  - required: `DATABASE_URL` (a `postgres://` or `postgresql://` URL), `JWT_SECRET` and `REFRESH_SECRET` (each at least `MIN_SECRET_LENGTH` characters, and different from each other);
  - optional, checked when set: `PORT` (an integer port), `NODE_ENV` (`development`, `production` or `test`), `REGISTRATION_ENABLED` (`true` or `false`), `TRUST_PROXY` (anything except `true`);
  - with `NODE_ENV=production`, `FRONTEND_API_SECRET` is also required.
  - The cross-field rules (`superRefine` with `when`) run even when a field already failed, so a single error lists everything. Field checks must not use Zod's `abort`: an explicitly aborted issue makes Zod skip `when` checks too.
  - `validateEnv` returns its input unchanged, so values stay strings. `ConfigService.get` reads the validated object ahead of `process.env`; a transforming schema (for example `REGISTRATION_ENABLED` to a boolean) would change what every `get` call returns.
  - Specs that build `new ConfigService()` directly don't run `validateEnv`.
- JWT secrets are read with `ConfigService.getOrThrow` (`auth.module.ts`, `AuthService.getTokens`, and both strategies' constructors).
- `FRONTEND_API_SECRET` is read with `ConfigService.get` in `createThrottlerOptions` (`src/config/throttler.config.ts`).
- `PORT` and `TRUST_PROXY` (`src/main.ts`) and `NODE_ENV` (`src/app.module.ts`, `AuthController.signout`) are read from `process.env`.
- The Prisma CLI loads `.env` through `import 'dotenv/config'` in `prisma.config.ts`, which also sets the CLI's connection URL (`datasource.url`): `DIRECT_DATABASE_URL` when set, otherwise `DATABASE_URL`. `DIRECT_DATABASE_URL` is a direct (unpooled) connection for production, where `DATABASE_URL` goes through a connection pooler that migrations can't use; locally it's unset. The fallback uses `??`, so it applies only when the variable is absent: an empty `DIRECT_DATABASE_URL=` line gives the CLI an empty URL, which is why `.env.example` keeps that line commented out. `validateEnv` doesn't check `DIRECT_DATABASE_URL`, because the API never reads it. In production a missing value would silently send migrations through the pooled URL. `npm run migrate:deploy` guards against that: it fails before Prisma runs unless `DIRECT_DATABASE_URL` is set in the process environment ([decision 0003](decisions/0003-production-migrations-direct-url-guard.md)). The schema's `datasource` block has no `url`. The config reads `process.env` directly rather than through Prisma's `env()` helper. `env()` throws when the config file loads if the variable is unset, which would break `prisma generate` in CI, although generate needs no database. Commands that connect (`migrate`, `db`) still fail clearly when neither URL is set.
- At runtime the Prisma client doesn't read `.env` itself. `PrismaService` gets `DATABASE_URL` from `ConfigService`, and gives up connecting after `DB_CONNECTION_TIMEOUT_MS` (`connectionTimeoutMillis` on the `PrismaPg` adapter; `src/constants/index.ts`). Scripts that build their own `PrismaClient` pass a `PrismaPg` adapter from `process.env.DATABASE_URL`, never `DIRECT_DATABASE_URL`: `prisma/seed.ts` inherits the env from the Prisma CLI, and `prisma/backfills/photo-size-bytes.ts` imports `dotenv/config`.
- Logging uses pino through `LoggerModule.forRoot`, formatted with `pino-pretty` when `NODE_ENV !== 'production'` (`src/app.module.ts`).
  - `AuthService` and `StorageService` inject a context logger with `@InjectPinoLogger` (their constructors).
  - `AllExceptionsFilter` uses Nest's `Logger` (`src/filters/all-exceptions.filter.ts`), which goes to pino because of `app.useLogger` in `src/main.ts`.

## 9. Testing approach

- **Runner.** Jest is configured in `package.json` → `jest`:
  - `rootDir: src`, and test files match `*.spec.ts`;
  - TypeScript runs through `ts-jest` with `transpilation: true`, so Jest itself does not type-check;
  - `moduleNameMapper` maps `^src/(.*)$` to `<rootDir>/$1`;
  - the environment is `node`.
- **Type-checking specs.** `npm run typecheck` (`tsc --noEmit -p tsconfig.json`) type-checks spec files, because `tsconfig.json` includes `src/**/*.ts`. The production build (`tsconfig.build.json`) excludes `**/*spec.ts` and `src/testing`.
- **Globals.** Specs import `describe`, `it`, `expect`, `jest`, etc. from `@jest/globals`. `tsconfig.json` sets `types: ["node"]`, so no global Jest types are loaded.
- **Scope.** Only unit tests exist. There are no integration or e2e tests, no tests use a database, and no controller has a spec.
- **Style.**
  - Services are built with `Test.createTestingModule`, with collaborators replaced through `{ provide: X, useValue: mock }`. Prisma delegates are mocked with `asyncMock()`, a typed `jest.fn<(...args: unknown[]) => Promise<unknown>>()` (`src/testing/jest-mocks.ts`).
  - Interactive transactions are tested by mocking `$transaction` to call the callback with a `mockTx` object (`albums.service.spec.ts`, `stories.service.spec.ts`). The stories spec checks the lock query runs first using Jest's `invocationCallOrder`.
  - Guards and the exception filter are tested with Nest's real `ExecutionContextHost`, wrapped by `createHttpContext(request, response?)` (`src/testing/http-context.ts`).
  - The error mapper is a pure function and is tested table-driven, one case per mapping row, with `toStrictEqual` on the full body (`src/filters/error-response.spec.ts`).
  - Some specs use real libraries instead of mocks:
    - argon2 hashing in `shared-users.service.spec.ts` and `users.service.spec.ts`;
    - a real `JwtService`, whose tokens are decoded in `auth.service.spec.ts`;
    - `fs.promises` spies plus fake timers in `storage.service.spec.ts`.
  - Parameterised cases use `it.each` / `describe.each`, e.g. `image-extension.validator.spec.ts`, `jwt.strategies.spec.ts` and `error-response.spec.ts`.
- **Spec files:**
  - Filters: `src/filters/all-exceptions.filter.spec.ts`, `error-response.spec.ts`
  - Guards: `src/guards/optional-jwt.guard.spec.ts`, `roles.guard.spec.ts`, `self-or-admin.guard.spec.ts`
  - Pipes: `src/pipes/image-extension.validator.spec.ts`
  - Albums: `src/modules/albums/albums.service.spec.ts`
  - Auth: `src/modules/auth/auth.service.spec.ts`, `strategies/jwt.strategies.spec.ts`
  - Countries: `src/modules/countries/countries.service.spec.ts`
  - Photos: `src/modules/photos/photos.service.spec.ts`
  - Shared: `src/modules/shared/storage/storage.service.spec.ts`, `src/modules/shared/users/shared-users.service.spec.ts`
  - Stories: `src/modules/stories/stories.service.spec.ts`
  - Users: `src/modules/users/users.service.spec.ts`

## 10. Commands and automation

### npm scripts (`package.json` → `scripts`)

| Script | Runs |
| --- | --- |
| `build` | `nest build`, which uses `tsconfig.build.json`; `nest-cli.json` deletes `dist/` first. Output goes to `dist/src/` (and `dist/prisma/`), because `tsconfig.json` also includes `prisma/` (seed, seeds, backfills) and `prisma.config.ts`, so ESLint's project service and `typecheck` cover them. `tsconfig.build.json` excludes `prisma.config.ts` from the build |
| `start` / `start:dev` / `start:debug` | `nest start`, plus `--watch` / `--debug --watch` |
| `start:prod` | `node dist/src/main` |
| `lint` | `eslint "src/**/*.ts" --fix` |
| `lint:check` | `eslint "src/**/*.ts"` (no fixes; used in CI) |
| `typecheck` | `tsc --noEmit -p tsconfig.json` (app code and specs) |
| `format` | `prettier --write "src/**/*.ts"` |
| `test` / `test:watch` / `test:cov` | `jest`, plus `--watch` / `--coverage` (output in `coverage/`) |
| `test:debug` | Jest under `node --inspect-brk`, in band |
| `review:staged` | `bash scripts/ai-review.sh` |
| `migrate:deploy` | `prisma migrate deploy` for production, after a shell guard (`${DIRECT_DATABASE_URL:?…}`) that stops with "DIRECT_DATABASE_URL must be set for migrations" when the variable is unset or empty. The guard reads the process environment, not `.env` |
| `prepare` | `husky`, which installs the git hooks on `npm install` |

### Database (Prisma CLI, configured by `prisma.config.ts`)

- Schema: `prisma/schema.prisma`.
- Migrations: `prisma/migrations/`.
- `npx prisma generate` writes the client to `src/generated/prisma`. Nothing runs it automatically: run it after `npm install` and after every schema change. `npx prisma migrate dev` applies and creates migrations but no longer runs `generate` or the seed.
- Production applies migrations only with `npm run migrate:deploy` (npm scripts above). `npx prisma migrate dev` is for local development.
- `npx prisma db seed` runs `ts-node -r tsconfig-paths/register prisma/seed.ts` (the `seed` entry in `prisma.config.ts`), which seeds countries (`prisma/seeds/countries.seed.ts`).

### Docker image (`Dockerfile`, `.dockerignore`)

The production image is built off the server (by the deploy workflow) and pulled from GHCR, which is public. One image runs the API, migrations and backfills.

- **Base:** `node:${NODE_VERSION}-trixie-slim` (Debian 13 slim) in every stage. `NODE_VERSION` is a build arg that defaults to the major version in `.nvmrc`; keep the two in sync. The image uses Debian rather than Alpine because `argon2` is a native module and its build and runtime libc must match (glibc). The slim base already ships `libssl.so.3`, which the Prisma schema engine (`schema-engine-debian-openssl-3.0.x`) links against, so it installs no extra packages.
- **Stages:**
  1. `build`: `npm ci` (with `HUSKY=0`), `npx prisma generate`, `npm run build`. Package files are copied first, then `prisma/` and `prisma.config.ts`, then the TypeScript config and `src/`, so a code-only change reuses the `npm ci` layer.
  2. `prod-deps`: `npm ci --omit=dev` from the package files alone. It first runs `npm pkg delete scripts.prepare` on its own copy of `package.json`, because `prepare` runs `husky`, a devDependency that isn't installed here. The runtime image gets the untouched `package.json` from the build context.
  3. `runtime`: `node_modules` from `prod-deps`, `dist/` from `build`, plus `package.json`, `prisma.config.ts`, `prisma/schema.prisma` and `prisma/migrations/` for the Prisma CLI. `NODE_ENV=production`, `PORT=4000`, user `node`, `EXPOSE 4000`, exec-form `CMD ["node", "dist/src/main"]` (the `start:prod` command). The `org.opencontainers.image.source` label points at the GitHub repository, which links the image's GHCR package to the repo.
- **Why `prisma` and `dotenv` are in `dependencies`:** the runtime image has no devDependencies, yet `migrate:deploy` runs the Prisma CLI, which loads `prisma.config.ts` (`import 'dotenv/config'`), and the compiled backfills import `dotenv/config` too. `typescript` also ends up in the runtime image, as an optional peer of `@prisma/client` that npm installs because the root has it.
- **Uploads:** the app serves `<cwd>/uploads` (`FILE_UPLOAD_URL`), and `StorageService` writes there, which is `/app/uploads` in the image. The directory is created owned by `node`. Mount the host's uploads folder at `/app/uploads`. Everything else in `/app` is owned by root and read-only to the app.
- **Environment:** the image contains no `.env` file and no secrets (`.dockerignore` excludes `.env*`). Variables come from the process environment (`docker run -e`/`--env-file`, Compose `env_file:`), which is also what the `migrate:deploy` guard reads ([decision 0003](decisions/0003-production-migrations-direct-url-guard.md)). `PORT` defaults to 4000 to match `EXPOSE`; the environment can override it.
- **Shutdown:** Node runs as PID 1 and the app registers no SIGTERM handler (no `enableShutdownHooks()`), so a plain `docker stop` waits for the timeout and then kills it (exit 137). With an init process (`docker run --init`, or `init: true` as in `compose.prod.yaml`) it exits on SIGTERM at once (exit 143). That stops the process, but Nest's shutdown hooks still don't run.

Commands:

```sh
docker build -t cs-api:local .

# API
docker run --rm -p 4000:4000 --env-file <prod env> -v "$PWD/uploads:/app/uploads" cs-api:local

# Migrations (one-off, before starting the new API)
docker run --rm -e DATABASE_URL -e DIRECT_DATABASE_URL cs-api:local npm run migrate:deploy
docker compose run --rm migrate   # with Compose, on the server

# Backfill (reads uploads, so mount them)
docker run --rm -e DATABASE_URL -v "$PWD/uploads:/app/uploads" cs-api:local node dist/prisma/backfills/<name>.js
```

### Production compose (`compose.prod.yaml`, `caddy/Caddyfile`)

The instance runs two long-lived services, plus a one-off `migrate` service, under the pinned Compose project name `crazy-snails-api`, so container, network and volume names don't depend on the folder name. Why Caddy, and why the API trusts its address: [decision 0004](decisions/0004-caddy-in-docker-trust-its-container-ip.md).

- **`api`:** the GHCR image, tag `${API_IMAGE_TAG:-latest}`. `init: true` lets `docker compose stop` end it on SIGTERM instead of waiting for SIGKILL (Shutdown above). `env_file: api.env` puts the variables in the process environment. It must not contain `DIRECT_DATABASE_URL`, which only `migrate` gets. `TRUST_PROXY` is set in the file itself, not in `api.env`, and Compose `environment` wins over `env_file`. `./uploads` is mounted at `/app/uploads`. It publishes no port.
- **`migrate`:** the same image, running `npm run migrate:deploy` with `env_file: migrate.env`, which holds only `DIRECT_DATABASE_URL`. It's in the `migrate` profile, so `up` never starts it, while `docker compose run --rm migrate` does. A missing `migrate.env` fails that command but not `up`. It mounts no uploads and has the same limits and hardening as `api`.
- **`caddy`:** `caddy:2.11`, ports 80, 443 and 443/udp (HTTP/3). `./caddy` is mounted read-only at `/etc/caddy` as a directory, not the file, as the image's docs advise. The named volume `caddy_data` holds the certificates and must persist; `caddy_config` holds Caddy's saved config. `env_file: caddy.env` supplies `ACME_EMAIL`, which the Caddyfile reads as `{$ACME_EMAIL}` before parsing. Without it, Caddy refuses to start.
- **Caddyfile:** `api.crazy-snails.com.ua` with automatic HTTPS, `encode`, and `reverse_proxy api:4000`. Caddy sets `X-Forwarded-For`/`-Proto`/`-Host` and ignores the values clients send.
- **Network:** subnet `172.30.0.0/24`. Caddy has the fixed address `172.30.0.2`, and `TRUST_PROXY` is that same address. Automatic addresses come only from `ip_range: 172.30.0.128/25`. Without it, the API (started first, because Caddy `depends_on` it) takes `.2`, and Caddy fails with "Address already in use".
- **Logs:** all services use the `x-logging` anchor: `json-file`, at most 3 files of 10 MB each per container.

Server layout (`/home/ubuntu/crazy-snails-api`, user `ubuntu`, uid 1000, the same uid as `node` in the image):

```
compose.yaml  # compose.prod.yaml from the repo
caddy/Caddyfile
deploy.sh     # deploy/deploy.sh from the repo
.env          # API_IMAGE_TAG=<deployed tag>, written by deploy.sh
api.env       # chmod 600, created on the server only; no DIRECT_DATABASE_URL
migrate.env   # chmod 600, created on the server only; DIRECT_DATABASE_URL and nothing else
caddy.env     # ACME_EMAIL=..., created on the server only
uploads/      # create before the first `up`
```

The deploy workflow copies `compose.yaml`, `caddy/Caddyfile` and `deploy.sh` from the repo. `api.env`, `migrate.env` and `caddy.env` exist only on the server, and `.gitignore` ignores `.env*` and `*.env`. `uploads/` must exist before the first `up`; otherwise Docker creates it owned by root, and the API can't write to it.

First-time setup: a swap file, since 0.5 GB of RAM leaves little room (1 GB is a rule of thumb, not a measured size):

```sh
sudo fallocate -l 1G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

Then check that no existing network overlaps `172.30.0.0/24` (`ip route`), and create the folder layout above.

Backfill, from the same folder: `docker compose run --rm api node dist/prisma/backfills/<name>.js`.

### Deploy (`.github/workflows/deploy.yml`, `deploy/deploy.sh`)

Why SSH from GitHub Actions, on every merge: [decision 0005](decisions/0005-deploy-from-github-actions-over-ssh.md).

- **Triggers:** pushes to `master`, except ones that change only docs, and manual runs (`workflow_dispatch`).
- **Settings:** one concurrency group that never cancels a running deploy, because it may be mid-migration.
- **Jobs**, each needing the previous one:
  1. `ci`: calls `ci.yml`.
  2. `image`: builds the image and pushes it to GHCR as `<short-sha>` and `latest`, with `GITHUB_TOKEN`.
  3. `deploy` (environment `production`): copies the config over SSH, runs `deploy.sh <short-sha>` on the server, then requests `/stories` through the public URL.
- **`deploy.sh`:** pull → reload Caddy → `migrate` → write the tag to `.env` → `up -d` → delete unused images older than two weeks. It stops at the first failure, so a failed migration leaves the old API running.
- **Settings in GitHub** (environment `production`): secret `DEPLOY_SSH_KEY`, variable `DEPLOY_KNOWN_HOSTS`.
- **Migrations run while the old API still serves**, so each one must work with the previous version of the code. Remove or rename a column in a later deploy than the code that stops using it.
- **Rollback:** on the server, set the old tag in `.env` and run `docker compose up -d`. The schema isn't rolled back.

### Pre-commit hook (`.husky/pre-commit`)

1. `lint-staged` runs `eslint --fix` and `jest --findRelatedTests --passWithNoTests` on the staged `*.ts` files (`package.json` → `lint-staged`).
2. `npm run --silent review:staged` (`scripts/ai-review.sh`):
   - It skips itself when `SKIP_AI_REVIEW=1` is set, when the Claude CLI (`CLAUDE_BIN`, default `claude`) isn't found, when there's no terminal, or when nothing is staged.
   - Otherwise it runs `claude -p "/code-review ${AI_REVIEW_LEVEL:-low}"` with the tools limited to `Read,Grep,Glob,Skill,Bash`, pre-approves only read-only tools and `git diff/log/show/status`, and uses `--permission-mode dontAsk`.
   - It then asks `Proceed with commit? [y/N]`.

### CI (`.github/workflows/ci.yml`)

- **Triggers:** pull requests to `master`, and calls from `deploy.yml` on pushes to `master`.
- **Settings:** `permissions: contents: read`, and a concurrency group per ref that cancels in-progress runs.
- **Job:** `lint-build-test` on `ubuntu-latest`, with a 10-minute timeout. It uses `actions/checkout@v7` and `actions/setup-node@v7`, which takes the Node version from `.nvmrc` and caches npm. Steps, in order:
  1. `npm ci` (with `HUSKY=0`)
  2. `npx prisma generate`
  3. `npm run lint:check`
  4. `npm run typecheck`
  5. `npm run build`
  6. `npm test -- --ci`

### Lint configuration (`eslint.config.mjs`)

`src/generated/**` (the Prisma client) is ignored. `@eslint/js` recommended, `typescript-eslint` `recommendedTypeChecked` with `projectService: true`, and `eslint-plugin-prettier`. `no-explicit-any` keeps its `error` level from `recommendedTypeChecked`. The project's own `rules` block:
- `no-floating-promises` is lowered to a warning;
- `no-unsafe-argument` is lowered to a warning;
- `no-restricted-imports` is an error, with two `regex` patterns:
  - `^\.\./`: no parent-relative imports; use a `src/…` path;
  - `^src/(constants|decorators|dto|exceptions|guards|interceptors|pipes|utils|modules/auth/strategies|modules/stories/utils)/`: no deep imports into a folder that has an `index.ts` barrel. The list of folders is maintained by hand.

`lint:check` currently reports one warning: `no-floating-promises` on the unawaited `bootstrap()` call at the end of `src/main.ts`.
