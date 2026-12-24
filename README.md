# Sokuryu

Sokuryu is a native application framework and command line tool for building web
apps, services, and MCP servers from declarative `.rbst` source. Sokuryu compiles
to ordinary Rust with the `r2r` toolchain: there is no Ruby runtime, no
generated framework VM, and no hidden interpreter at serve time.

Sokuryu provides:

- **Sokuryu Data / Models** — typed schemas, migrations, and model declarations.
- **Sokuryu Views** — server-rendered HTML and JSON serializers.
- **Sokuryu Auth** — a `no_std` authorization kernel with scopes, roles, sessions,
  OAuth 2.1 + PKCE, and a shared auth fragment for web and MCP surfaces.
- **Sokuryu Jobs / Mail / Storage / Cache** — background jobs, mailers, and storage
  and cache configuration.
- **Sokuryu Packs** — reusable, composable bundles of routes, models, and views.

## Quick start

Install `sokuryu` and the `r2r` compiler it depends on:

```sh
# Homebrew (macOS / Linux — installs both sokuryu and r2r)
brew install rajangdavis/tap/sokuryu

# mise
mise use -g github:rajangdavis/r2r github:rajangdavis/sokuryu

# From source (sibling r2r + sokuryu checkouts, into ~/.local/bin; override with PREFIX=...)
make install
sokuryu version
```

For local dev builds without installing:

```sh
make               # build r2r-bin (via emit), emit Rust, and build the debug sokuryu binary
../r2r/target/debug/sokuryu version
```

Create an application and run it:

```sh
sokuryu new blog --dir . --db sqlite
cd blog
make dev
```

## Walkthrough

Follow [the Sokuryu Blog Walkthrough](docs/blog_walkthrough.md) for an end-to-end
guide covering installation, Neovim/Vim `r2r lsp` setup, scaffolding and
querying in `sokuryu console`, and deploying to Fly.io.

## Commands

| Command | Purpose |
| --- | --- |
| `sokuryu new <name> [--dir <path>] [--db sqlite\|mysql\|postgres] [--minimal] [--pure] [--icm]` | Create a new application. `--minimal` scaffolds a single-file `app.rbst` app with no database; `--pure` enables the strict zero-Rust audit switch (`set :rust, :none`); `--icm` writes a workspace catalog from `r2r inspect --catalog`. |
| `sokuryu generate <kind> <name> [fields...] [--dir <path>]` | Generate a model, controller, scaffold, migration, authentication, job, mailer, pack, or binding. |
| `sokuryu routes [--dir <path>] [--format text\|json]` | List the routes declared by an application and its `use_dsl` fragments. |
| `sokuryu integrations [--dir <path>] [--format text\|json] [--status all\|verified\|roadmap]` | List verified and roadmap opt-in Rust bindings (alias `bindings`). |
| `sokuryu add <pkg> [--dir <path>] [--force] [--no-wire]` | Add a verified opt-in Rust binding package and wire `use_bindings :<pkg>`. |
| `sokuryu remove <pkg> [--dir <path>]` | Remove an opt-in Rust binding and its `use_bindings` directive (alias `rm`). |
| `sokuryu fmt [--dir <path>] [--file <path>] [--check] [--stdout]` | Format `.rbst` files via `r2r fmt` (or verify with `--check`). |
| `sokuryu inspect [--dir <path>] [--file <path>] [--at <line:col>] [--format text\|json] [--catalog]` | Inspect symbols, types, causal diagnostics, or the workspace catalog. |
| `sokuryu expand [--dir <path>] [--file <path>] [--at <line:col>] [--format text\|json]` | Preview lowered Rust expansion of `.rbst` blocks. |
| `sokuryu db <create\|migrate\|rollback\|seed> [--dir <path>]` | Manage the application database. |
| `sokuryu check [--dir <path>] [--app <file>]` | Type-check an app (`compose.rbst` + parts or `config/application.rbst`). |
| `sokuryu build [--dir <path>] [--app <file>] [-o <out>] [--emit-only] [--release] [--no-default-features] [--locked] [--offline]` | Emit and compile the application with Cargo (honors `vetted/Cargo.lock` via `R2R_LOCK`). |
| `sokuryu server [--dir <path>] [--app <file>] [-o <out>] [-p <port>] [--bind <addr>] [--release] [--no-default-features] [--locked] [--offline]` | Build and run the HTTP server binary (alias `s`). |
| `sokuryu thrust [--dir <path>] [--upstream <url>] [-p <port>] [--bind <addr>] [--cache-mb <mib>] [-o <out>] [--emit-only] [--release] [--locked] [--offline]` | Run a compiled `:front` HTTP edge proxy in front of an upstream app. |
| `sokuryu dev [--dir <path>] [--port <port>] [--app <file>]` | Run the application in a live development loop. |
| `sokuryu console [--dir <path>] [--sandbox] [-e <expr>]` | Open an interactive application REPL (alias `c`). `--sandbox` rolls back writes on exit. |
| `sokuryu test [--dir <path>] [--tier0] [--app <file>]` | Type-check and test the application; `--tier0` also evaluates laws directly. |
| `sokuryu bench [--dir <path>] [--budget-ms <ms>] [--app <file>]` | Time a check against a millisecond budget. |
| `sokuryu port inspect <rails\|laravel> <dir> [--format text\|json]` | Inventory a legacy Rails or Laravel checkout and emit an incremental migration starter. |
| `sokuryu skills <install\|list\|verify> [--pack core\|porting\|all] [--agent opencode\|cursor\|all] [--project] [--global] [--dir <path>] [--force] [--dry-run] [--format text\|json]` | Install, list, or verify Sokuryu agent skill packs (`core`, `porting`, or `all`) into project (`.opencode/skills`, `.cursor/skills`) or global (`~/.config/opencode/skills`, `~/.cursor/skills`) paths; `--dry-run` previews targets without writing. |
| `sokuryu mcp [--http <addr>]` | Serve the Sokuryu MCP surface over stdio or HTTP. |
| `sokuryu version` | Print the Sokuryu version. |

`generate` also accepts `g` as a shorthand.

## MCP

Configure a stdio MCP client (requires `SOKURYU_AUTH_SECRET` >= 32 bytes):

```json
{
  "mcpServers": {
    "sokuryu": { "command": "sokuryu", "args": ["mcp"], "env": { "SOKURYU_AUTH_SECRET": "replace-with-32-plus-byte-secret" } }
  }
}
```

## Generated applications

A generated application is a small, readable tree:

```
config/application.rbst   application, database, models, and routes
config/auth.rbst          shared auth fragment (after generate authentication)
db/schema.rbst            typed schema source of truth
db/migrate/*.sql          ordered migrations
app/                      models, controllers, views, and jobs fragments
packs/                    reusable Sokuryu Packs
bindings/                 opt-in typed Rust bindings (after sokuryu add / generate binding)
```

Everything is checked and compiled by `r2r`. Generated Rust source is yours to
license as you choose; see [LICENSE](LICENSE).

## License

MIT License (`MIT`) for Sokuryu itself and its official templates and generators. Generated code and binaries carry no additional restrictions from Sokuryu or r2r and may be licensed however you choose.
