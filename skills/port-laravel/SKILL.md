---
name: port-laravel
description: Incremental playbook for porting a Laravel application to Sokuryu, mapping routes, Eloquent models, Blade views, queues, scheduler, mail, Sanctum/Passport auth, policies, broadcasting, storage and packages to .rbst.
version: "0.1.0"
---

# Porting a Laravel App to Sokuryu

Port a Laravel application one route at a time: keep the
Laravel server running on its existing schema, route migrated paths to Sokuryu, and
proxy everything else to the legacy process until the route table is complete.

## 1. Inspect the legacy application

```sh
sokuryu port inspect laravel path/to/legacy_app
```

The report inventories routes (`routes/web.php`, `routes/api.php`), tables and
migrations, model, controller, form-request, job, mailable, policy, and event
names, Blade view counts, auth, database, queue, cache, and frontend hints, and
dynamic/runtime behavior flags, along with an ROI ranking and migration
starter. Use it to build the migration backlog and to flag anything the compiler
cannot express.

## 2. Attach the existing database

Never regenerate the schema. Declare the adapter inside the root `application`
block and mark the database as externally owned:

```ruby
database :sqlite, path: "db/development.sqlite3", env: "DATABASE_PATH", existing_db: true
# For :postgres or :mysql, use `env: "DATABASE_URL", existing_db: true` (never `path:`):
# database :postgres, env: "DATABASE_URL", existing_db: true
```

`existing_db: true` keeps the live tables authoritative while Sokuryu models read
and write the same rows through prepared, parameterized queries.

## 3. Proxy un-migrated traffic

Run Laravel beside Sokuryu and forward any path that has not moved yet:

```ruby
proxy_fallback "http://127.0.0.1:8000"
```

Declared `resources` and `get` routes are served natively; every other request
is proxied upstream. Remove the fallback once the migrated route table is
complete.

## 4. Accept legacy sessions and starter application

`legacy_session :laravel_sanctum` honors Sanctum Bearer API tokens while clients
are mid-flight. Breeze/Fortify cookie-based session pages should stay behind
`proxy_fallback` until cut over to Sokuryu `auth do ... end`. Pair with a normal
`auth do ... end` block and retire legacy tokens after cutover. A minimal,
`r2r check`-compilable migration starter looks like:

```ruby
# config/application.rbst
application "my_app", version: "0.1.0" do
  set :rust, :none

  database :sqlite, path: "db/development.sqlite3", env: "DATABASE_PATH", existing_db: true
  # For :postgres or :mysql, use `env: "DATABASE_URL", existing_db: true` (never `path:`):
  # database :postgres, env: "DATABASE_URL", existing_db: true

  proxy_fallback "http://127.0.0.1:8000"
  legacy_session :laravel_sanctum

  get "/up" do
    render plain: "ok", status: :ok
  end
end
```

## 5. Map Laravel concepts to Sokuryu

| Laravel | Sokuryu | Notes |
| --- | --- | --- |
| `routes/web.php` + `routes/api.php` | `config/routes.rbst` | `resources`, `resource`, `namespace`, `scope`, `get`..`head`. |
| Eloquent models + migrations | `db/schema.rbst` tables + `app/models/*.rbst` | Keep the live schema with `existing_db: true`. |
| Eloquent relationships | `belongs_to`, `has_many` | `has_one` maps via `belongs_to` on the child + `find_by` / scoped query; `has_many :through` via joins. |
| FormRequests / validation rules | typed controller params + `validates` | Compile-time checked. |
| Query builder / scopes | `where`, `order`, `limit`, `offset`, `paginate`, `includes` | Prepared queries. |
| Blade templates and components | Sokuryu Views (`r2r-html`) | Layouts, partials, slots, escaping. |
| Queues / Horizon | `job` + `r2r-jobs` | `set :jobs_backend, :sqlite`. |
| Scheduler (`Kernel::schedule`) | `cron` entries | `schedule: "0 3 * * *"`. |
| Mailables / Notifications | `mailer` + `mail_inbox :dev` | `set :mail_transport, :smtp` (use `mail_inbox :off` in production). |
| Sanctum / Passport | unified HTTP + MCP OAuth 2.1 / Bearer | `auth do ... end`. |
| Breeze / Fortify | `auth` + passkeys + CSRF | Signed `_sokuryu_session` cookie. |
| Policies / Gates | Declarative `auth do ... end` roles/scopes | Compiled into `r2r-zero-dsl` policy kernels. |
| Events / Broadcasting (Echo) | SSE `channel` | `broadcast` instead of streams. |
| Storage disks (`filesystems`) | Sokuryu storage (`:local` / `:s3` / `:gcs`) | With size caps. |
| Cache drivers | `cache :sqlite` / `:mysql` / `:postgres` / `:memory` | `cache_fetch` helper. |
| Packages / Service providers | `packs/<name>/pack.rbst` | Enforced `owns_tables` / `depends_on`. |
| Artisan commands | `sokuryu generate ...` | Idempotent generators. |
| PHPUnit / Pest | `sokuryu test` | Warnings denied. |

## 6. Example: a model and controller

```ruby
# app/models/post.rbst
model :Post do
  belongs_to :author
  has_many :comments
  validates :title, presence: true, length: { max: 140 }
end
```

```ruby
# app/controllers/posts_controller.rbst
controller do
  before_action :find_post, only: [:show], provides: :post

  def show
    render :show, locals: { post: post }
  end

  private

  def find_post
    p = Post.find(params[:id])
    return render plain: "not found", status: :not_found if p.nil?
    p
  end
end
```

## 7. Boundary honesty checklist

Flag and plan for each of these before you start:

- Livewire, Filament, and Inertia components are tightly coupled to the PHP
  runtime; rebuild the needed screens in `r2r-html` or keep them proxied.
- Eloquent magic (`$casts`, accessors and mutators, global scopes, observers)
  does not run implicitly; make each behavior explicit in the model or service.
- Dynamic container bindings, facades resolving at runtime, and provider
  bootstrapping cannot be ported as-is; replace them with explicit wiring.
- Database-specific objects (triggers, views, extensions) survive with
  `existing_db: true` but are not modeled; document and test them directly.
- Queue delivery is at-least-once; make every job and notification idempotent
  before cutover.
- Third-party packages without a compile-time equivalent must stay proxied until
  a replacement exists; keep the list and revisit it every wave.

## 8. Verification loop

```sh
r2r check config/application.rbst                       # static types, effects, auth, packs
sokuryu test                                               # compile and run the app suite
./build/my_app --schema-check                           # live schema compatibility gate
sokuryu skills verify --pack porting --agent all --project # or --pack all
```

Remove `proxy_fallback` and `legacy_session` only after the route table is fully
native and the verification loop is green with zero warnings.
