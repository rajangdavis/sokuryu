# OTel Collector

A single self-contained binary that ingests OpenTelemetry spans over OTLP/HTTP
JSON and serves a zero-JS trace explorer. It is produced from a declarative
Sokuryu spec and compiled with the same `r2r` toolchain as every Sokuryu application.

## Build

```sh
make -C sokuryu collector-build
```

The binary is emitted at `$(CARGO_TARGET_DIR)/debug/r2r-otel-collector`
(`../r2r/target/debug/r2r-otel-collector` by default; override with
`CARGO_TARGET_DIR` or `COLLECTOR_BIN`).

## Run

```sh
OTEL_DB_PATH=otel_spans.sqlite3 PORT=8080 ./r2r-otel-collector
```

Environment:

- `PORT` — HTTP listen port (default `8080`).
- `BIND` — bind host (default `0.0.0.0`).
- `OTEL_DB_PATH` — SQLite database file (default `otel_spans.sqlite3`).
- `DATABASE_PATH` — fallback database file when `OTEL_DB_PATH` is unset.

## Endpoints

- `POST /v1/traces` — OTLP/HTTP JSON ingest (`{"resourceSpans":[...]}`).
- `GET /sokuryu/traces` — zero-JS trace list and waterfall UI.
- `GET /sokuryu/traces.json` — trace list as JSON.
- `GET /sokuryu/traces/:trace_id` — span waterfall for one trace.
- `POST /sokuryu/traces/clear` — delete stored spans; send
  `Accept: application/json` to receive a JSON/204 response instead of a redirect.
- `GET /health` — liveness probe returning `ok`.
- `GET /` — redirects to `/sokuryu/traces`.

## From the Sokuryu MCP server

`sokuryu mcp` exposes two trace tools:

- `query_traces` — query stored spans by service, status, trace id, and limit.
- `capture_trace_regression` — turn a trace (or the latest error trace) into a
  deterministic `laws/regressions/trace_<id>.json` regression seed.

Both stay within the workspace directory and read the SQLite database directly;
`query_traces` requires `read` scope and `capture_trace_regression` requires
`verify` scope.
