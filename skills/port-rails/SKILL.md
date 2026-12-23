---
name: port-rails
description: Incremental playbook for porting a Ruby on Rails 8 application to Sokuryu, mapping routes, ActiveRecord, controllers, views, jobs, mail, cache, Action Cable, Devise auth, and Packwerk boundaries to .rbst.
version: "0.1.0"
---

# Porting a Rails App to Sokuryu

Port a Rails application one route at a time: keep the
Rails server running on its original schema, route migrated paths to Sokuryu, and
let everything else fall through to the legacy process until nothing remains.

## 1. Inspect the legacy application

```sh
sokuryu port inspect rails path/to/legacy_app
```

The report inventories routes, tables and migrations, model, controller, job,
mailer, channel, and Packwerk pack names, auth, database, queue, and cache
hints, and dynamic metaprogramming flags, along with an ROI ranking and
migration starter. Use it to build the migration backlog and to flag
anything the compiler cannot express (see the boundary checklist).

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

Run the Rails server beside Sokuryu and forward any path that has not moved yet:

```ruby
proxy_fallback "http://127.0.0.1:3000"
```

Declared `resources` and `get` routes are served natively; every other request
is proxied upstream. Delete the fallback once the migrated route table is
complete. Generated Sokuryu apps also enable `:front` by default (`FRONT=0`
disables it at runtime), or run `sokuryu thrust --upstream http://127.0.0.1:3000`
to front a legacy server with a standalone compiled `:front` edge proxy.

## 4. Accept legacy sessions and starter application

Rails 8 signed sessions and older cookie sessions can be read while users are
mid-flight (`legacy_session :rails8` or
`legacy_session :rails_cookie, cookie: "_<app>_session"`). Pair it with a
normal `auth do ... end` block and rotate the secret after the cutover window
closes. A minimal, `r2r check`-compilable migration starter looks like:

```ruby
# config/application.rbst
application "my_app", version: "0.1.0" do
  set :rust, :none

  database :sqlite, path: "db/development.sqlite3", env: "DATABASE_PATH", existing_db: true
  # For :postgres or :mysql, use `env: "DATABASE_URL", existing_db: true` (never `path:`):
  # database :postgres, env: "DATABASE_URL", existing_db: true

  proxy_fallback "http://127.0.0.1:3000"
  legacy_session :rails_cookie, cookie: "_my_app_session" # or :rails8

  get "/up" do
    render plain: "ok", status: :ok
  end
end
```

## 5. Map Rails concepts to Sokuryu

| Rails | Sokuryu | Notes |
| --- | --- | --- |
| `config/routes.rb` | `config/routes.rbst` | `resources`, `resource`, `namespace`, `scope`, `get`..`head`. |
| `db/schema.rb` + migrations | `db/schema.rbst` tables + `app/models/*.rbst` | Keep the live schema with `existing_db: true`. |
| ActiveRecord associations | `belongs_to`, `has_many` | `has_one` maps via `belongs_to` on the child + `find_by` / scoped query; `has_many :through` via joins. |
| ActiveRecord validations | `validates :attr, presence:, length: {max:}` | Compile-time checked. |
| Scopes and query chains | `where`, `order`, `limit`, `offset`, `paginate`, `includes`, `group`/`having` | Prepared queries. |
| Controllers + strong params | `app/controllers/*_controller.rbst` (`controller do`) | Typed params replace permit. |
| ERB / ViewComponent / Turbo | Sokuryu Views (`r2r-html`) | Layouts, partials, slots, escaping. |
| ActiveJob / Solid Queue | `job` + `r2r-jobs` | `set :jobs_backend, :sqlite`. |
| ActionMailer | `mailer` + `mail_inbox :dev` | `set :mail_transport, :smtp` (use `mail_inbox :off` in production). |
| Solid Cache | `cache :sqlite` / `:mysql` / `:postgres` / `:memory` | `cache_fetch` helper. |
| Action Cable | SSE `channel` | `broadcast` instead of streams. |
| ActiveStorage | `has_one_attached` / `has_many_attached` | With content-type and size caps. |
| Devise / Rails 8 auth | `auth do ... end` + `legacy_session` | OAuth 2.1, passkeys, scopes. |
| Packwerk `package.yml` | `packs/<name>/pack.rbst` | Enforced `owns_tables` / `depends_on`. |
| Rails credentials | `config/credentials.yml.enc` | AES-256-GCM, `SOKURYU_MASTER_KEY`. |
| i18n YAML | `config/locales/en.yml` | Missing keys fail at compile time. |
| RSpec / Minitest | `sokuryu test` | Warnings denied. |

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

- Dynamic metaprogramming (`define_method`, `method_missing`, `send`, `eval`,
  `const_get`) and runtime-reflection-heavy concerns cannot be ported as-is;
  rewrite them explicitly or keep that slice behind `proxy_fallback`.
- Runtime-installed gems without a compile-time equivalent must stay proxied
  until a replacement exists. Keep a list and revisit it every wave.
- Admin frameworks (ActiveAdmin, Administrate, Avo) have no direct port; rebuild
  the needed screens as controllers or keep them proxied.
- ActiveRecord callbacks (`before_save`, `after_commit`, observers) do not run
  implicitly; move side effects into explicit jobs or services.
- STI and polymorphic associations need verification; split into concrete tables
  when the generated model cannot represent them.
- Database-specific objects (triggers, views, extensions) survive with
  `existing_db: true` but are not modeled; document and test them directly.
- Job delivery is at-least-once; make every job idempotent before cutover.

## 8. Verification loop

```sh
r2r check config/application.rbst                       # static types, effects, auth, packs
sokuryu test                                               # compile and run the app suite
./build/my_app --schema-check                           # live schema compatibility gate
sokuryu skills verify --pack porting --agent all --project # or --pack all
```

Remove `proxy_fallback` and `legacy_session` only after the route table is fully
native and the verification loop is green with zero warnings.
