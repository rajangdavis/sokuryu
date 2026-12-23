---
name: sokuryu-app
description: Guide to Sokuryu application layout, Sokuryu Data/Models, Sokuryu Views, unified HTTP+MCP Sokuryu Auth, jobs/mailers/storage/cache/telemetry, realtime SSE/Web Push/webhooks, and Sokuryu CLI workflows.
version: "0.1.0"
---

# Sokuryu Application Guide

Sokuryu compiles declarative `.rbst` applications into single, auditable Rust binaries with zero runtime interpreter overhead.

## Standard App Layout

```text
config/application.rbst      # Root web app, routes, middleware, T6 services, and mounts
config/routes.rbst           # Rails-tree routes (optional; single-file apps keep routes in application.rbst)
config/auth.rbst             # Unified HTTP + MCP auth policy (scopes, roles, epochs)
config/jobs.rbst             # Standalone jobs/cron/mailer definitions (also valid inline)
config/credentials.yml.enc   # AES-256-GCM encrypted secrets (SOKURYU_MASTER_KEY)
config/locales/en.yml        # Compile-time verified i18n strings
db/schema.rbst               # Declarative tables, columns, and indexes
db/migrate/                  # Ordered SQL migrations
app/models/                  # Sokuryu Models (associations, validations, attachments, queries)
app/controllers/             # RESTful controllers (bare `controller do` fragments; see below)
views/                       # Sokuryu Views layouts, partials, and templates (`app/views/` in Rails-tree apps)
packs/                       # External/pluggable service boundaries & mountable engines only (NOT core app models/routes)
bindings/                    # Opt-in typed Rust bindings (`bindings/<name>.rbst` + optional `_rt.rs`)
```

## Sokuryu Controllers (`app/controllers/`)

- Rails-tree controller files under `app/controllers/**/*_controller.rbst` are **bare `controller do ... end` fragments** — start directly with `controller do` (name inferred from file path, or `controller "Name" do`), never add a `fragment do` wrapper (`E-AXUM-CTRL-FRAGMENT`).
- Declare RESTful routes in `config/routes.rbst` (or the root `config/application.rbst` in single-file apps) with `resources`, `resource`, `namespace`, `scope`, and `get`..`head`. HTTP routes declared inside a `controller` block are refused (`E-AXUM-CTRL-ROUTE`).
- `app/controllers/application_controller.rbst` is inherited by every controller: its `layout_locals` merge into child `render` locals (explicit child values win), and its `before_action` filters run for child actions unless skipped with `skip_before_action`.

## Sokuryu Data & Sokuryu Models (`r2r-sql`)

- Supported adapters: **SQLite WAL** (bundled), **MySQL 8.4**, and **PostgreSQL** (via `sqlx`; set `DATABASE_URL`).
- Define tables in `db/schema.rbst` and typed models in `app/models/<name>.rbst`:
  - Associations: `belongs_to :author`, `has_many :posts`, `has_one :profile`
  - Attachments: `has_one_attached :avatar, content_types: ["image/png", "image/jpeg"], max_bytes: 5_242_880` and `has_many_attached :photos`
  - Validations: `validates :title, presence: true, length: { max: 140 }`
  - Relation chains compile to parameterized prepared queries: `where`, `order`, `limit`, `offset`, `paginate`, `includes` (batched 2-query eager loading), `group`/`having`, and `upsert_all`.

## Sokuryu Views (`r2r-html`)

- Server-rendered compiled HTML + CSS with optional WASM islands (no JS core runtime required).
- Layouts, partials, slots, dotted field access (`{{ post.author.name }}`), and automatic slice-scanning HTML escaping.
- Compile-time locales: `{{ t "posts.title" }}`, lazy `{{ t ".heading" }}`, and `%{count}` fail at compile time on missing keys/args.
- Asset fingerprints resolve via `asset_path("app.css")`.

## Unified Sokuryu Auth (HTTP + MCP)

- Define auth once in `config/auth.rbst` (`auth do ... end`): `principal`, `scope`, `role`, `key_epoch`, `token_ttl`, `rate_limit`, `audit :jsonl`.
- HTTP surface: signed/encrypted cookies (`_sokuryu_session`, `_sokuryu_flash`), CSRF + `Sec-Fetch-Site`, Argon2id & WebAuthn passkeys, OAuth 2.1 + PKCE `S256`, and `/.well-known/oauth-protected-resource`.
- MCP surface: `Authorization: Bearer <token>` with `WWW-Authenticate` challenge and fail-closed `stdio_auth`.
- Gate controllers and MCP tools with `require_auth: true`, `require_scope: :read`, `require_role: :admin`, and `pack: :billing`.

## Realtime: SSE, Web Push & Webhooks

- `channel :room_events, path: "/events/:room", keep_alive_secs: 15, buffer: 64` (open) or `channel :private_events, path: "/private/:room", auth: :authenticated`; publish with `broadcast :room_events, params[:room], "chat", raw_body`.
- `web_push subject: "mailto:ops@example.test", ttl_secs: 3600` (VAPID ES256) and send with `send_web_push(endpoint, p256dh, auth, payload)`.
- `webhook :billing, path: "/webhooks/billing", secret_env: "BILLING_WEBHOOK_SECRET"` (signed inbound, auto CSRF-exempt) or `webhook :partner, url_env: "PARTNER_WEBHOOK_URL", secret_env: "PARTNER_WEBHOOK_SECRET"`; deliver with `deliver_webhook :partner, "order.paid", raw_body`.
- Generators: `sokuryu generate channel|web_push|webhook ...`; `sokuryu routes` lists `SSE` and `WEBHOOK` paths.

## Jobs, Cron, Mailers, Storage, Cache & Telemetry

Declare production services directly in `config/application.rbst` (pure `.rbst`, zero hand-written Rust boilerplate):

```ruby
set :jobs_backend, :sqlite        # :memory | :sqlite | :mysql | :postgres
set :mail_transport, :dev         # :dev | :smtp | :lettre

job :WelcomeJob, queue: :mailers, retries: 3 do
  arg :email, :string
end
cron :NightlySweep, schedule: "0 3 * * *", job: :WelcomeJob
mailer :UserMailer, from: "no-reply@example.test" do
  mail :welcome, subject: "Welcome!", body: "Hello!" do
    arg :to, :string
  end
end
mail_inbox :dev                   # mounts /sokuryu/mails in dev; fail-closed 404 in production

storage :local, root: "storage", max_bytes: 10_485_760 # or :s3 / :gcs with *_env options
cache :sqlite, default_ttl: 60                         # or :memory (max_entries:) / :mysql / :postgres
telemetry :otel, service: "my_app", request_id: true, collector: true  # /sokuryu/traces
```

- Route helpers: `enqueue_job(:WelcomeJob, { email: "a@example.test" })`, `deliver_mail(:UserMailer, :welcome, "a@example.test")`, `storage_put`/`storage_get`/`storage_delete`, and `cache_fetch(key, 60) { ... }` / `cache.read`/`write`/`delete`.
- Collector: `sokuryu generate telemetry collector` writes the `/sokuryu/traces` Pack, an `otel_spans` migration, and `collector: true`. Build the standalone `make -C sokuryu collector-build` (`r2r-otel-collector`; `PORT`/`BIND`, `OTEL_DB_PATH`).
- Ingest `POST /v1/traces` (OTLP/HTTP JSON); browse zero-JS `GET /sokuryu/traces`, `/sokuryu/traces.json`, and `/sokuryu/traces/<trace_id>` (waterfall, `.json` spans). The traces UI is fail-closed in production unless `SOKURYU_TRACES_ALLOW_PROD=1`; `collector: :standalone` is fail-open.
- Upgrade pre-existing `r2r_jobs` databases with `ALTER TABLE r2r_jobs ADD COLUMN traceparent TEXT;` so jobs propagate trace context.

## Developer Experience, Durations & LSP

- **Duration literals:** `250.milliseconds`, `5.seconds`, `15.minutes`, `2.hours`, `7.days`, and `2.weeks` compile across `expires_in:`, `wait:`, `ttl:`, and `Time.sleep`.
- **Nil-origin diagnostics & LSP:** `r2r check` and `r2r lsp` emit causal nil-origin traces (pointing to the nullable source alongside the dereference) plus LSP quick fixes and `textDocument/formatting` via `r2r fmt`.
- **MCP read-only DX tools:** `inspect_at`, `expand_block`, and `format_rbst` (`--stdout` / `--check`, never mutating files) inspect and format workspace `.rbst` sources.

## Opt-In Rust Bindings (Integrations)

- Declare opt-in bindings in `config/application.rbst` with single-arg directives (`use_bindings :sanitizer`, one symbol per line). Binding files live under `bindings/<name>.rbst` with an optional `bindings/<name>_rt.rs` companion.
- Install any of the 5 CI-verified Stage V0 packages immediately with `sokuryu add <pkg>`:
  - `sanitizer` (`ammonia`) — HTML sanitization
  - `onebox` (`scraper` + `ipnet`) — URL metadata / OpenGraph extraction with SSRF IP filtering
  - `gzip` (`flate2` with `zlib-rs`) — gzip compression/decompression
  - `http` (`reqwest`) — outbound HTTP client
  - `webhook_hmac` (`hmac` + `sha2` + `subtle` + `hex`) — constant-time HMAC-SHA256 webhook verification
- Scaffold custom typed bindings via `sokuryu generate binding <Name> [crate=ver ...]`.
- **Strict zero-Rust switch:** `sokuryu new my_app --pure` (or adding `set :rust, :none` to `config/application.rbst`) makes both `r2r check` (`E-PURE`) and `sokuryu add` / `sokuryu generate binding` fail closed.

## Everyday CLI Commands

```sh
sokuryu new my_app                              # Scaffold a new app (--db sqlite | mysql | postgres, --pure)
sokuryu generate model Post title:string        # Generate model + migration
sokuryu generate scaffold Post title:string body:text
sokuryu generate authentication                 # Wire unified HTTP+MCP auth
sokuryu generate job WelcomeJob email:string    # Add job (optional cron:"0 3 * * *")
sokuryu generate cron Nightly "0 3 * * *" WelcomeJob
sokuryu generate mailer UserMailer              # Add mailer + dev mail_inbox
sokuryu generate storage local                  # Add storage (:local | :s3 | :gcs)
sokuryu generate cache sqlite                   # Add cache (:memory | :sqlite | :mysql | :postgres)
sokuryu generate telemetry otel                 # Add W3C OpenTelemetry + request_id
sokuryu generate pack billing                   # Create an isolated Sokuryu Pack
sokuryu integrations [--status all|verified|roadmap] [--format json] # List Rust bindings (alias: bindings)
sokuryu add sanitizer [--force] [--no-wire]     # Add a verified binding (sanitizer|onebox|gzip|http|webhook_hmac)
sokuryu remove sanitizer                        # Remove a binding and its use_bindings directive (alias: rm)
sokuryu generate binding Greeter [crate=ver]    # Scaffold a custom typed Rust binding
sokuryu routes                                  # Print compiled HTTP routes & guards
sokuryu fmt [--file <path>] [--check]           # Format .rbst sources via r2r fmt
sokuryu inspect --at <line:col>                 # Inspect symbol/type/diagnostic at location
sokuryu expand [--at <line:col>]                # Preview lowered Rust expansion
sokuryu db:prepare && sokuryu db:status            # Also: db:create, db:migrate, db:rollback, db:seed, db:diff, db:reset (or space syntax)
sokuryu dbconsole                               # Open interactive sqlite3 / psql / mysql console (alias: dbc)
sokuryu console                                 # Interactive app REPL (alias: c; --sandbox, -e '...')
sokuryu credentials:init && sokuryu credentials:edit # Encrypted config/credentials.yml.enc (also :show, --env <env>)
sokuryu generate deploy fly                     # Generate Fly.io or Kamal 2 (kamal) deployment config + Dockerfile
sokuryu check [--app <file>]                    # Type-check compose.rbst (+ parts) or config/application.rbst
sokuryu build [-o <dir>] [--release] [--locked] # Emit Rust + build via Cargo (auto-uses vetted/Cargo.lock)
sokuryu server [-p 3000] [--bind 127.0.0.1]     # Build and run compiled HTTP server (alias: s)
sokuryu thrust --upstream http://127.0.0.1:3000 # Run a compiled :front HTTP edge proxy in front of an upstream app
sokuryu dev [--app <file>]                      # Run local development loop
sokuryu test [--tier0] [--app <file>]           # Compile and run app test suite
sokuryu skills install --agent all --project
sokuryu mcp                                     # Start the workspace MCP server
```

Generated apps enable `:front` by default (`use_layer :front, enabled: :front, cache_mb: 64`; set `FRONT=0` at runtime to disable).
