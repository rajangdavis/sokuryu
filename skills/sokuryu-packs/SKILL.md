---
name: sokuryu-packs
description: Guide to Sokuryu Packs modular architecture: private-by-default internals, explicit exports, owns_tables, acyclic depends_on DAG, services/interactors/organizers, and unified HTTP+MCP boundary enforcement.
version: "0.1.0"
---

# Sokuryu Packs Architecture Guide

Sokuryu Packs organize **external / pluggable service boundaries** into compile-time enforced modules inside `packs/<name>/`.

## Core App vs Packs (Read This First)

**Core internal app models, controllers, views, and routes belong in standard top-level Rails paths** — `app/models/`, `app/controllers/`, `app/views/`, and `config/routes.rbst` (or the root `config/application.rbst` in single-file apps).

Use `packs/` **strictly for external or pluggable service boundaries and mountable engines**, never to split an application's own core internal models and routes:

- An **external payment/billing provider** integration (e.g. `packs/billing` wrapping a third-party API).
- An **observability collector engine** mounted at a prefix (e.g. `packs/traces` at `/sokuryu/traces`).
- A **third-party webhook/notification provider** integration.
- A **reusable standalone capability** mounted at a path prefix with explicit `exports`/`depends_on` and service contracts.

If a model, controller, view, or route is part of the app's own core domain, it belongs in `app/` + `config/routes.rbst`, **not** in `packs/`. A pack earns its boundary cost only when the code is genuinely external, pluggable, or reusable across apps.

## Pack Layout

```text
packs/billing/          # External boundary: provider integration / mountable engine (NOT core app code)
  pack.rbst            # Boundary manifest: owns_tables, depends_on, exports, routes
  models/              # Pack-private Sokuryu Models
  services/            # Typed services, interactors, and organizers (fragment dsl: :web)
  controllers/         # HTTP controllers mounted under the pack prefix
  views/               # Pack-scoped Sokuryu Views
```

Files under `packs/<name>/services/*.rbst` loaded via `use_dsl` automatically inherit pack ownership `:<name>` from their directory path.

## Boundary Contract (`pack.rbst`)

```ruby
pack :billing do
  owns_tables [:invoices, :payments]
  depends_on [:accounts]
  exports [:CreateInvoice, :CheckoutFlow]

  get "/health" do
    json({ pack: "billing", ok: true })
  end
end
```

Mount a pack's HTTP surface in `config/application.rbst`:

```ruby
use_dsl "packs/billing/pack.rbst"
mount :billing, at: "/billing"
```

### Compile-Time Enforcement Rules

1. **Strict Table Ownership (`owns_tables`):** Only the owning pack may mutate its declared tables. Cross-pack writes (via models, raw SQL, or MCP tools) are always refused with `PACK_TABLE_WRITE_DENIED`, and two packs claiming the same table fail with `PACK_TABLE_CONFLICT`.
2. **Private by Default (`exports`):** Services, models, and types inside `packs/<name>/` are private unless listed in `exports`. Cross-pack calls/reads to unexported symbols fail with `PACK_PRIVATE_SYMBOL`.
3. **Explicit Dependencies (`depends_on`):** Calling an exported symbol or reading an owned table from another pack requires declaring that pack in `depends_on` (`PACK_DEP_MISSING`).
4. **Acyclic Dependency Graph:** Circular `depends_on` edges are refused at compile time with `PACK_CYCLE`.

## Services, Interactors, and Organizers

Use declarative business-logic units inside `packs/<name>/services/` (or `app/services/`):

```ruby
fragment dsl: :web do
  service :CreateInvoice do
    input :account_id, :i64
    input :amount_cents, :i64
    output :string
    call do
      fail! :invalid_amount, "amount must be positive" if amount_cents <= 0
      "inv-#{account_id}-#{amount_cents}"
    end
  end

  interactor :ChargeCard do
    input :invoice_id, :string
    input :amount_cents, :i64
    output :string
    call do
      "charged-#{invoice_id}-#{amount_cents}"
    end
  end

  organizer :CheckoutFlow do
    input :account_id, :i64
    input :amount_cents, :i64
    output :string
    transactional true
    step :CreateInvoice
    step :ChargeCard
  end
end
```

Invoke services from routes, controllers, or other services with either `call_service :CheckoutFlow, account_id: 7, amount_cents: 1500` or `CheckoutFlow.call(account_id: 7, amount_cents: 1500)`.

## Unified HTTP + MCP Pack Enforcement

Sokuryu enforces Pack boundaries identically on HTTP apps (`r2r-axum`) and MCP servers (`r2r-rmcp`):

```ruby
pack :billing do
  owns_tables [:invoices]
  depends_on [:accounts]
  exports [:charge_invoice]

  tool :charge_invoice, description: "Charge invoice", writes_tables: [:invoices], calls_service: :LookupAccount do
    "charged"
  end
end
```

- MCP tools declare `reads_tables`, `writes_tables`, and `calls_service` and undergo the exact same compile-time `PACK_CYCLE`, `PACK_DEP_MISSING`, `PACK_PRIVATE_SYMBOL`, and `PACK_TABLE_WRITE_DENIED` checks.
- At runtime, MCP tool calls pass the pack name into `authorize_tool`; tokens scoped to a different pack fail closed and emit an audit entry.

## Dogfooded `/sokuryu/traces` Pack

`sokuryu generate pack traces` (or `sokuryu generate telemetry collector`) writes `packs/traces/pack.rbst` with `pack :traces`, `owns_tables [:otel_spans]`, and `mount :traces, at: "/sokuryu/traces"` in `config/application.rbst`. Its `db/migrate/NNN_create_otel_spans.sql` owns the SQLite WAL `otel_spans` table, and the Pack serves the zero-JS `GET /sokuryu/traces` UI (fail-closed in production unless `SOKURYU_TRACES_ALLOW_PROD=1`).

## Pack & Service CLI Workflow

```sh
sokuryu generate pack accounts owns_tables:accounts
sokuryu generate pack billing depends_on:accounts owns_tables:invoices at:/billing
sokuryu generate service CreateInvoice pack:billing account_id:i64 amount_cents:i64 export:true
sokuryu generate interactor ChargeCard pack:billing invoice_id:string amount_cents:i64
sokuryu generate organizer CheckoutFlow pack:billing steps:CreateInvoice,ChargeCard account_id:i64 amount_cents:i64 transactional:true export:true
r2r check config/application.rbst
r2r inspect --catalog config/application.rbst
sokuryu test
```
