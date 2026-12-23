---
name: sokuryu-verify
description: Fast verification loop for Sokuryu applications: r2r check, tier-0 tests, sokuryu test, locked offline builds, mail inbox & traceparent checks, catalog inspection, schema-check, and emit-diff.
version: "0.1.0"
---

# Sokuryu Verification Loop

Follow this layered verification loop from fastest static checks to full locked builds so regressions are caught in seconds.

## 1. Static Check (`r2r check`)

Validate syntax, types, effects, auth scope masks, and Pack boundaries without invoking `cargo`:

```sh
r2r check config/application.rbst
r2r check compose.rbst
```

Fix any `E-*` diagnostics before compiling Rust.

## 2. Deterministic Tier-0 Verification (`r2r test --tier0`)

Run fast IR-level law checks, contract invariants, and deterministic simulation without full binary compilation:

```sh
r2r test --tier0 config/application.rbst
```

## 3. Application Test Suite (`sokuryu test`)

Compile and run unit, model, controller, and auth integration tests with warnings denied:

```sh
RUSTFLAGS=-Dwarnings sokuryu test
```

## 4. Locked Offline Build (`r2r build --emit-only` + `cargo check --locked --offline`)

Verify the emitted Rust crate builds cleanly offline against the pinned lockfile with zero warnings:

```sh
r2r build --emit-only config/application.rbst -o build/verify
RUSTFLAGS=-Dwarnings cargo check --locked --offline --manifest-path build/verify/Cargo.toml
```

## 5. Runtime Surface Checks (Mail Inbox, Telemetry & Database)

- **Dev Mail Inbox (`mail_inbox :dev`):** Verify `GET /sokuryu/mails` and `GET /sokuryu/mails.json` render captured development emails in dev, and confirm fail-closed `404 Not Found` when `SOKURYU_ENV=production`.
- **Telemetry (`telemetry :otel`):** Verify responses carry W3C `traceparent` (propagating valid inbound trace IDs) and `x-request-id` headers.
- **Database Status:** Run `sokuryu db status` to verify applied migrations and table row counts via bundled SQLite.

## 6. Reflection Catalog Inspection (`r2r inspect --catalog`)

Audit every emitted type, route, MCP tool, effect, and pack edge in machine-readable form:

```sh
r2r inspect --catalog config/application.rbst
```

## Schema-Check & Emit-Diff Workflow

- **Schema Check:** Run the compiled app with `--schema-check` (or call MCP `schema_check`) before deploying migrations to verify live schema compatibility and balanced `.rbst` definitions.
- **Emit Diff:** Run `r2r build --emit-only config/application.rbst -o /tmp/emit` (or call MCP `emit_diff`) to inspect every generated Rust file and confirm minimal, deterministic diffs.

## Trace Queries & Regression Capture (`sokuryu mcp`)

- `query_traces` (`:read`): `dir`, `db_path`, `service`, `status` (`error`/`ok`), `trace_id`, `limit` over stored OTLP spans.
- `capture_trace_regression` (`:verify`): writes `laws/regressions/trace_<short_id>.json` (seed, steps, payload_hex) from a trace or the latest error trace.
- Replay deterministically: `r2r sim config/application.rbst` and `r2r law config/application.rbst` auto-discover `laws/regressions/`.

## Release Readiness Gate

- Zero compiler warnings under `RUSTFLAGS=-Dwarnings`.
- Zero `unsafe` blocks in application code (prefer `set :rust, :none` where applicable).
- `SOKURYU_AUTH_SECRET` (>= 32 bytes) and `key_epoch` rotation configured fail-closed.
- Embedded skills verified in sync: `sokuryu skills verify --agent all --project`.
