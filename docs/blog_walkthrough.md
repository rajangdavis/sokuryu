# Build & Deploy a Sokuryu Blog: Install -> Vim LSP -> Console -> Fly.io

This walkthrough builds a SQLite-backed Sokuryu blog from scratch, wires `r2r lsp`
into Neovim/Vim to exercise all seven live LSP features, explores the database
through `sokuryu console`, and deploys the compiled binary to Fly.io.

---

## Act 1: Install `r2r` and `sokuryu`

Install `sokuryu` and the `r2r` compiler via Homebrew, `mise`, or from the
workspace checkouts:

```sh
# Option A: Homebrew (installs both sokuryu and r2r)
brew install rajangdavis/tap/sokuryu

# Option B: mise
mise use -g github:rajangdavis/r2r github:rajangdavis/sokuryu

# Option C: Build and install from the sibling r2r + sokuryu checkouts
make -C sokuryu install
```

Option C compiles only the web subset of `r2r` (`-p r2r-cli --no-default-features --features web --profile fast-release`)
plus the release `sokuryu` binary, and installs both into `~/.local/bin` (override
with `PREFIX=...`). Make sure `~/.local/bin` is on your `PATH`, then verify both
binaries:

```sh
r2r --version
sokuryu version
# => sokuryu 0.1.0
```

---

## Act 2: Scaffold the Blog Application

Create a new SQLite-backed application named `blog`:

```sh
sokuryu new blog --dir . --db sqlite && cd blog
```

`sokuryu new blog` already scaffolds:

- `config/application.rbst` — `model :Post, table: :posts`, `serializer :PostSerializer`, `GET /up`, and `GET /posts`
- `db/schema.rbst` — declarative `posts` table (`id`, `title`, `body`, `created_at`, `updated_at`)
- `db/migrate/001_create_posts.sql` — initial SQL migration
- `db/seed.sql` — starter seed inserting `'Hello Sokuryu'`
- `test/smoke.rbst` and `Makefile`

Next, generate a `Comment` model (or run `sokuryu g scaffold Comment post_id:i64 author:string body:text`
if you also want a REST controller in `app/controllers/comments.rbst` and `/comments` routes):

```sh
sokuryu generate model Comment post_id:i64 author:string body:text
# writes app/models/comment.rbst
# updates db/schema.rbst with table :comments
# writes db/migrate/002_create_comments.sql
# adds use_dsl "app/models/comment.rbst" to config/application.rbst
```

Prepare the database, inspect migration status, and print the compiled routes:

```sh
sokuryu db:prepare
# creates db/development.sqlite3, runs 001 + 002 migrations, and seeds posts

sokuryu db:status
# => database: ./db/development.sqlite3 (sqlite)
# => migrations: 2 applied
# => tables:
# =>   comments: 0 row(s)
# =>   posts: 1 row(s)

sokuryu routes
# => GET     /up
# => GET     /posts
```

---

## Act 3: Configure Vim / Neovim (`r2r lsp`) & Exercise All 7 Capabilities

`r2r lsp` speaks JSON-RPC 2.0 over stdio (also accepts `r2r lsp --stdio`) for
`.rbst` files.

### Neovim 0.11+ (`~/.config/nvim/init.lua`)

```lua
-- Give .rbst files Ruby syntax highlighting while attaching r2r LSP
vim.filetype.add({ extension = { rbst = "ruby" } })

vim.lsp.config("r2r", {
  cmd = { "r2r", "lsp" },
  filetypes = { "ruby" },
  root_markers = { "config/application.rbst", ".git" },
})
vim.lsp.enable("r2r")

vim.api.nvim_create_autocmd("LspAttach", {
  callback = function(ev)
    local opts = { buffer = ev.buf }
    vim.keymap.set("n", "K", vim.lsp.buf.hover, opts)
    vim.keymap.set("n", "gd", vim.lsp.buf.definition, opts)
    vim.keymap.set("n", "gO", vim.lsp.buf.document_symbol, opts)
    vim.keymap.set("n", "gW", vim.lsp.buf.workspace_symbol, opts)
    vim.keymap.set("n", "]d", vim.diagnostic.goto_next, opts)
    vim.keymap.set("n", "[d", vim.diagnostic.goto_prev, opts)
    vim.keymap.set("n", "<leader>d", vim.diagnostic.open_float, opts)
  end,
})
```

Use `<C-x><C-o>` in Insert mode for omnifunc completion.

### Classic Vim 9+ (`vim-lsp` in `~/.vimrc`)

```vim
autocmd BufNewFile,BufRead *.rbst setfiletype ruby
if executable('r2r')
  autocmd User lsp_setup call lsp#register_server({
    \ 'name': 'r2r',
    \ 'cmd': {server_info->['r2r', 'lsp']},
    \ 'allowlist': ['ruby'],
    \ })
endif
```

### Walk Through All 7 Live `r2r lsp` Capabilities

Open `config/application.rbst` inside `blog/` (`nvim config/application.rbst`)
and verify each capability in turn:

1. **Live diagnostics (`textDocument/publishDiagnostics`)** — compiler errors and
   lints are attributed across `config/application.rbst` and `use_dsl` fragments,
   alongside fuel-bounded Tier-0 `law` checks (`L-TIER0-LAW` for `core` units).
   Change `validates :title` to an invalid column such as `validates :missing_col`,
   jump to it with `]d`, press `<leader>d` to inspect the diagnostic float, then
   restore `:title` and watch the diagnostic clear.
2. **Hover (`K`, `textDocument/hover`)** — place the cursor on `model`, `validates`,
   `get`, `database`, or `Post` and press `K` to view DSL documentation, symbol
   cards, and reflection metadata.
3. **Go-to-definition (`gd`, `textDocument/definition`)** — place the cursor on
   `use_dsl "app/models/comment.rbst"` or `schema "db/schema.rbst"` and press
   `gd` to jump directly to the target file; press `gd` on `Post` or `Comment`
   to jump to its model definition.
4. **Completion (`<C-x><C-o>`, `textDocument/completion`)** — triggers on `.`, `:`,
   `"`, and `'`. Inside `use_dsl "`, press `<C-x><C-o>` to complete fragment
   paths (`app/models/comment.rbst`), or trigger completion for DSL keywords and
   workspace symbols.
5. **Document symbols (`gO`, `textDocument/documentSymbol`)** — press `gO` in
   `config/application.rbst` (`Post`, `PostSerializer`, routes) or
   `app/models/comment.rbst` (`Comment`, `CommentSerializer`) to jump across outline entries.
6. **Workspace symbols (`gW`, `workspace/symbol`)** — press `gW` and filter for
   `Post`, `Comment`, or `PostSerializer` across the entire app.
7. **Semantic tokens (`textDocument/semanticTokens/full`)** — provides
   AST-backed highlighting across all 10 token classes: `keyword`, `type`,
   `function`, `variable`, `string`, `number`, `comment`, `operator`, `property`,
   and `namespace`.

> **Scope note:** `references`, `codeAction`, `rename`, `formatting`, and `inlayHint` are not yet implemented in native `r2r lsp`.

---

## Act 4: Run Locally & Explore `sokuryu console` (`sokuryu c`)

Start the local dev server in one terminal and check the scaffolded endpoints:

```sh
sokuryu dev
```

In another terminal:

```sh
curl -s http://127.0.0.1:3000/up
# => ok

curl -s http://127.0.0.1:3000/posts
# => {"data":[{"id":1,"title":"Hello Sokuryu","body":"Your first Sokuryu application.",...}]}
```

### Interactive Sandbox (`sokuryu c --sandbox`)

Launch `sokuryu console` in sandbox mode so every database write rolls back on exit:

```text
$ sokuryu c --sandbox
sokuryu(development:sandbox)> models
sokuryu(development:sandbox)> tables
sokuryu(development:sandbox)> routes
sokuryu(development:sandbox)> Post.all
sokuryu(development:sandbox)> Post.create(title: "Draft", body: "In sandbox")
sokuryu(development:sandbox)> Post.count
2
sokuryu(development:sandbox)> Post.where(title: "Draft")
sokuryu(development:sandbox)> Post.update(2, title: "Updated Draft")
sokuryu(development:sandbox)> Post.destroy(2)
sokuryu(development:sandbox)> Post.create(title: "Uncommitted", body: "Rolled back on exit")
sokuryu(development:sandbox)> Post.count
2
sokuryu(development:sandbox)> jobs
sokuryu(development:sandbox)> cache
sokuryu(development:sandbox)> status
sokuryu(development:sandbox)> reload!
sokuryu(development:sandbox)> exit
```

Confirm the live database is untouched after exiting `--sandbox`:

```sh
sokuryu c -e 'Post.count'
# => 1
```

### One-Shot Evaluation (`sokuryu c -e`)

Run expressions directly without opening an interactive prompt:

```sh
sokuryu c -e 'Post.create(title: "Shipped with Sokuryu", body: "Single binary, zero Ruby runtime.")'
sokuryu c -e 'Post.all'
```

---

## Act 5: Optional Batteries & Tests

Layer in unified auth, background jobs, encrypted credentials, and run the
full check + Tier-0 law + test suite:

```sh
sokuryu generate authentication                  # writes config/auth.rbst, app/auth_routes.rbst, and redirect config
sokuryu generate job NotifyAuthor post_id:i64    # writes config/jobs.rbst + registers in config/application.rbst
sokuryu credentials:init                         # writes config/credentials.yml.enc + config/master.key
sokuryu test --tier0                             # type-check + evaluate Tier-0 laws directly
sokuryu test                                     # type-check, emit crate, and run cargo test --locked
```

---

## Act 6: Deploy to Fly.io

Generate the Fly.io deployment surface (`fly.toml`, `Dockerfile`, `.dockerignore`,
and `config/deploy/fly.md`):

```sh
sokuryu generate deploy fly --app my-sokuryu-blog --region iad
```

Emit the composed Rust crate (`dist/app`) used by `Dockerfile` (and verify the
build locally):

```sh
make build OUT=dist/app
```

Create the Fly app, provision the persistent volume for SQLite, set
`SECRET_KEY_BASE`, and deploy:

```sh
fly launch --no-deploy
fly volumes create my_sokuryu_blog_data --region iad --size 1
fly secrets set SECRET_KEY_BASE="$(openssl rand -hex 32)"
fly deploy
```

> **Postgres / MySQL:** Managed databases live outside the Fly machine, so
> omit `fly volumes create` and instead run `fly secrets set DATABASE_URL="..."`.

Verify the live app and stream runtime telemetry:

```sh
curl -s https://my-sokuryu-blog.fly.dev/up
curl -s https://my-sokuryu-blog.fly.dev/posts
fly logs
fly status
```

### Optional Custom Domain

```sh
sokuryu generate deploy fly --app my-sokuryu-blog --region iad --domain blog.example.com --dns generic
fly certs create blog.example.com
fly ips list
fly certs show blog.example.com
```

Add the printed `A`, `AAAA`, and `_acme-challenge` `CNAME` records at your DNS
provider, wait for `Issued`, and re-run `fly deploy` if needed.
