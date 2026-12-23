#!/usr/bin/env ruby
# frozen_string_literal: true

# Offline end-to-end acceptance test for the sokuryu CLI, generated applications,
# installable agent skills, and the MCP stdio surface.
#
# Usage: ruby sokuryu/test/e2e.rb <sokuryu_bin> <r2r_bin>
#
# The whole suite runs inside a temporary directory that is removed on exit.

require "fileutils"
require "json"
require "open3"
require "timeout"
require "tmpdir"

USAGE = "usage: ruby sokuryu/test/e2e.rb <sokuryu_bin> <r2r_bin>"
SKIP_DIRS = [".git", "target", "node_modules"].freeze

# Internal publication scrub list, stored encoded so the forbidden words never
# appear in this public test file. A hit is reported by index, never by value.
FORBIDDEN_B64 = %w[
  cnJhaWxz
  UlJlY29yZA==
  U29saWQgQmF0dGVyaWVz
  UlJBSUxTX01BU1RFUl9LRVk=
  cmFqLWRhZW1vbg==
  ZXhlYy1tY3Atc2VydmVy
  b3Blbm1pZGlfbWNw
  aW4gdGhpcyBtb25vcmVwbw==
  cmFqX2dwdWk=
  bWFjcm9jb3NtX2dwdWk=
  cmFqLXR1aQ==
  cmFqLWNvY2twaXQ=
].freeze

$tmp = nil
$workdir = nil
$base_env = nil
$sokuryu_bin = nil
$r2r_bin = nil
$checks = 0
$skips = 0

def say(message)
  puts message
end

def skip(message)
  $skips += 1
  puts "SKIP: #{message}"
end

def clip(value, limit = 4000)
  text = value.to_s.dup.force_encoding("UTF-8").scrub
  text.length > limit ? text[0, limit] + "\n... (truncated)" : text
end

def fail_test(message)
  warn "FAIL: #{message}"
  exit 1
end

def assert_true(condition, label)
  fail_test(label) unless condition
  $checks += 1
end

def assert_eq(got, want, label)
  return assert_true(true, label) if got == want

  fail_test("#{label}: expected #{want.inspect}, got #{got.inspect}")
end

def assert_contains(text, needle, label)
  assert_true(text.to_s.include?(needle), "#{label}: missing #{needle.inspect}")
end

def assert_file(path, label = nil)
  label ||= path
  assert_true(File.file?(path), "missing file: #{label}")
end

def assert_hex64(value, label)
  assert_true(value.to_s.match?(/\A[0-9a-f]{64}\z/), "#{label}: not a 64-character lowercase SHA-256 digest")
end

def run_raw(*cmd, env: nil, chdir: nil)
  Open3.capture3(env || $base_env, *cmd, chdir: chdir || $workdir)
rescue Errno::ENOENT => e
  fail_test("could not run #{cmd.first.inspect}: #{e.message}")
end

def run_ok(label, *cmd, env: nil, chdir: nil)
  out, err, status = run_raw(*cmd, env: env, chdir: chdir)
  unless status.success?
    fail_test("#{label} failed (exit #{status.exitstatus})\nstdout:\n#{clip(out)}\nstderr:\n#{clip(err)}")
  end
  $checks += 1
  [out, err]
end

def resolve_bin(arg, label)
  abort USAGE if arg.nil? || arg.empty?

  if arg.include?(File::SEPARATOR)
    candidate = File.expand_path(arg)
    return candidate if File.executable?(candidate)
  else
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
      candidate = File.join(dir, arg)
      return candidate if File.executable?(candidate)
    end
  end
  abort "#{label} not found or not executable: #{arg}"
end

def command_available?(name)
  ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? do |dir|
    File.executable?(File.join(dir, name))
  end
end

def each_text_file(root, &block)
  Dir.children(root).sort.each do |entry|
    next if SKIP_DIRS.include?(entry)

    path = File.join(root, entry)
    if File.directory?(path)
      each_text_file(path, &block)
    elsif File.file?(path)
      next if File.size(path) > 2_000_000

      body = File.binread(path)
      next if body.include?("\0")

      block.call(path, body)
    end
  end
end

def relative_to(root, path)
  path.delete_prefix(root + File::SEPARATOR)
end

class McpStdio
  def initialize(stdin, stdout, stderr)
    @stdin = stdin
    @stdout = stdout
    @stderr = stderr
    @next_id = 0
  end

  def notify(method, params = nil)
    message = { "jsonrpc" => "2.0", "method" => method }
    message["params"] = params unless params.nil?
    send_message(message)
  end

  def request(method, params = nil)
    @next_id += 1
    id = @next_id
    message = { "jsonrpc" => "2.0", "id" => id, "method" => method }
    message["params"] = params unless params.nil?
    send_message(message)
    loop do
      line = Timeout.timeout(60) { @stdout.gets }
      fail_test("MCP server closed stdout while waiting for #{method}#{stderr_hint}") if line.nil?

      begin
        parsed = JSON.parse(line)
      rescue JSON::ParserError
        next
      end
      return parsed if parsed["id"] == id
    end
  rescue Timeout::Error
    fail_test("MCP #{method} timed out#{stderr_hint}")
  rescue IOError, SystemCallError => e
    fail_test("MCP #{method} pipe error: #{e.message}#{stderr_hint}")
  end

  private

  def send_message(message)
    @stdin.puts(JSON.generate(message))
    @stdin.flush
  end

  def stderr_hint
    text = @stderr.read_nonblock(4096)
    text.empty? ? "" : " (stderr: #{clip(text, 1000)})"
  rescue IO::WaitReadable, EOFError, IOError
    ""
  end
end

def with_mcp(env)
  wait_thread = nil
  Open3.popen3(env, $sokuryu_bin, "mcp", chdir: $tmp) do |stdin, stdout, stderr, wait|
    wait_thread = wait
    begin
      yield McpStdio.new(stdin, stdout, stderr)
    ensure
      [stdin, stdout, stderr].each do |io|
        begin
          io.close unless io.closed?
        rescue IOError
          nil
        end
      end
    end
  end
ensure
  if wait_thread&.alive?
    begin
      Process.kill("TERM", wait_thread.pid)
    rescue Errno::ESRCH
      nil
    end
    wait_thread.join(5)
  end
end

def mcp_payload(response, label)
  assert_true(response["error"].nil?, "#{label} returned a JSON-RPC error: #{clip(JSON.generate(response['error']))}")
  result = response["result"]
  assert_true(result.is_a?(Hash), "#{label} returned no result object")
  assert_true(result["isError"] != true, "#{label} reported isError=true")
  content = result["content"]
  assert_true(content.is_a?(Array) && !content.empty?, "#{label} returned no content")
  body = content.map { |entry| entry["text"] }.compact.first
  assert_true(!body.nil?, "#{label} returned no text content")
  begin
    JSON.parse(body)
  rescue JSON::ParserError => e
    fail_test("#{label} returned non-JSON text: #{e.message}\n#{clip(body)}")
  end
end

$sokuryu_bin = resolve_bin(ARGV[0], "sokuryu binary")
$r2r_bin = resolve_bin(ARGV[1], "r2r binary")

Dir.mktmpdir("sokuryu-e2e-") do |tmp|
  $tmp = tmp
  $workdir = tmp
  $base_env = {
    "R2R_BIN" => $r2r_bin,
    "PATH" => [$sokuryu_bin, $r2r_bin].map { |path| File.dirname(path) }.push(ENV.fetch("PATH", "")).join(File::PATH_SEPARATOR),
    "SOKURYU_HOME" => File.join(tmp, "home"),
    "SOKURYU_AUTH_SECRET" => "sokuryu-e2e-secret-" + ("a" * 48),
    "SOKURYU_MCP_TOKEN" => nil,
    "SOKURYU_OAUTH_REDIRECT_URIS" => nil,
    "RUSTFLAGS" => "-Dwarnings",
  }

  say "== 1. CLI version and help =="
  version_out, = run_ok("sokuryu version", $sokuryu_bin, "version")
  assert_eq(version_out.strip, "sokuryu 0.1.0", "sokuryu version output")
  help_out, = run_ok("sokuryu --help", $sokuryu_bin, "--help")
  %w[new generate routes db dev test bench skills port mcp].each do |command|
    assert_contains(help_out, command, "sokuryu --help lists #{command}")
  end

  say "== 2. scaffold, generators, and locked compile proof =="
  blog = File.join(tmp, "blog")
  app = File.join(blog, "config", "application.rbst")
  new_out, = run_ok("sokuryu new blog", $sokuryu_bin, "new", "blog", "--dir", tmp, "--db", "sqlite", "--icm")
  assert_contains(new_out, "created Sokuryu application", "sokuryu new output")
  assert_contains(new_out, "wrote ICM.md", "sokuryu new --icm output")
  [
    "config/application.rbst",
    "db/schema.rbst",
    "db/migrate/001_create_posts.sql",
    "db/seed.sql",
    "Makefile",
    "README.md",
    "test/smoke.rbst",
    "ICM.md",
  ].each { |rel| assert_file(File.join(blog, rel), "generated #{rel}") }
  icm = File.read(File.join(blog, "ICM.md"))
  assert_contains(icm, "ICM workspace catalog", "ICM catalog header")
  assert_true(!icm.include?("failed for") && !icm.include?("Could not run"), "ICM catalog invoked r2r inspect --catalog successfully")
  assert_contains(File.read(app), "use_layer :front, enabled: :front, cache_mb: 64", "new app enables :front edge layer by default")
  run_ok("r2r check scaffold", $r2r_bin, "check", app)

  generate = lambda do |kind, name = nil, fields = []|
    args = [$sokuryu_bin, "generate", kind]
    args << name unless name.nil?
    args.concat(fields)
    args.concat(["--dir", blog])
    label = name ? "sokuryu generate #{kind} #{name}" : "sokuryu generate #{kind}"
    run_ok(label, *args)
    say "  generated #{kind}#{name ? " #{name}" : ""}"
  end

  generate.call("model", "article", ["title:string", "body:text"])
  article_model = File.join(blog, "app", "models", "article.rbst")
  assert_file(article_model, "app/models/article.rbst")
  assert_contains(File.read(article_model), "model :Article", "article model name")
  assert_contains(File.read(File.join(blog, "db", "schema.rbst")), "table :articles do", "articles schema table")

  generate.call("controller", "articles", ["index", "show"])
  articles_controller = File.join(blog, "app", "controllers", "articles.rbst")
  assert_file(articles_controller, "app/controllers/articles.rbst")
  assert_contains(File.read(articles_controller), "resources :articles", "articles controller routes")

  generate.call("scaffold", "comment", ["body:text"])
  assert_file(File.join(blog, "app", "models", "comment.rbst"), "scaffold model")
  assert_file(File.join(blog, "app", "controllers", "comments.rbst"), "scaffold controller")
  assert_contains(File.read(File.join(blog, "db", "schema.rbst")), "table :comments do", "scaffold schema table")
  assert_true(!Dir.glob(File.join(blog, "db", "migrate", "*_create_comments.sql")).empty?, "scaffold migration")

  generate.call("migration", "add_slug_to_posts")
  assert_contains(File.read(File.join(blog, "db", "schema.rbst")), "table :add_slug_to_posts do", "migration schema table")
  assert_true(
    !Dir.glob(File.join(blog, "db", "migrate", "*_create_add_slug_to_posts.sql")).empty?,
    "generated migration file"
  )

  generate.call("job", "send_digest")
  generate.call("mailer", "welcome")
  jobs_file = File.join(blog, "config", "jobs.rbst")
  assert_file(jobs_file, "config/jobs.rbst")
  jobs = File.read(jobs_file)
  assert_contains(jobs, "job :SendDigest", "generated job")
  assert_contains(jobs, "mailer :Welcome", "generated mailer")
  run_ok("r2r check jobs", $r2r_bin, "check", jobs_file)

  generate.call("pack", "billing")
  pack_file = File.join(blog, "packs", "billing", "pack.rbst")
  assert_file(pack_file, "packs/billing/pack.rbst")
  assert_contains(File.read(pack_file), "pack :billing do", "pack declaration")
  assert_contains(File.read(pack_file), 'get "/health"', "pack health route")
  assert_contains(File.read(app), "use_dsl \"packs/billing/pack.rbst\"", "pack use_dsl")
  assert_contains(File.read(app), "mount :billing, at: \"/billing\"", "pack mount")

  generate.call("authentication")
  auth_fragment = File.join(blog, "config", "auth.rbst")
  auth_routes = File.join(blog, "app", "auth_routes.rbst")
  auth_redirect = File.join(blog, "rust", "auth_redirect.rs")
  redirect_list = File.join(blog, "config", "oauth_redirect_uris.txt")
  [auth_fragment, auth_routes, auth_redirect, redirect_list].each { |path| assert_file(path) }
  auth_text = File.read(auth_fragment)
  assert_contains(auth_text, "fragment dsl: :auth", "unified auth fragment")
  assert_contains(auth_text, "oauth2", "OAuth 2.1 policy")
  assert_contains(auth_text, "authorize_path: \"/oauth/authorize\"", "authorize path")
  routes_text = File.read(auth_routes)
  assert_contains(routes_text, "get \"/oauth/consent\"", "consent gate route")
  assert_contains(routes_text, "redirect_uri", "redirect_uri gate")
  assert_contains(routes_text, "unauthorized_redirect_uri", "redirect_uri rejection")
  assert_contains(routes_text, "uri == \"http://localhost:3000/oauth/callback\"", "strict redirect allowlist")
  redirect_rs = File.read(auth_redirect)
  assert_contains(redirect_rs, "ALLOWED_OAUTH_REDIRECT_URIS", "Rust redirect allowlist constant")
  assert_contains(redirect_rs, "redirect_uri_allowed", "Rust redirect allowlist check")
  assert_contains(File.read(redirect_list), "http://localhost:3000/oauth/callback", "redirect allowlist file")
  app_text = File.read(app)
  assert_contains(app_text, "use_dsl \"config/auth.rbst\"", "auth fragment mounted")
  assert_contains(app_text, "use_dsl \"app/auth_routes.rbst\"", "auth routes mounted")

  run_ok("r2r check generated app", $r2r_bin, "check", app)
  say "  r2r check generated app: ok"

  emit_dir = File.join(blog, "build", "e2e-emit")
  run_ok("r2r build --emit-only", $r2r_bin, "build", "--emit-only", app, "-o", emit_dir)
  manifest = File.join(emit_dir, "Cargo.toml")
  lockfile = File.join(emit_dir, "Cargo.lock")
  assert_file(manifest, "emitted Cargo.toml")
  assert_file(lockfile, "emitted Cargo.lock")
  cargo_env = $base_env.merge(
    "RUSTFLAGS" => "-Dwarnings",
    "CARGO_TARGET_DIR" => ENV["CARGO_TARGET_DIR"] || File.join(tmp, "cargo-target")
  )
  run_ok(
    "cargo check --locked -Dwarnings",
    "cargo", "check", "--locked", "--manifest-path", manifest,
    env: cargo_env
  )
  say "  cargo check --locked with RUSTFLAGS=-Dwarnings: ok"

  say "== 2b. sokuryu thrust edge proxy =="
  thrust_out = File.join(tmp, "thrust-e2e")
  thrust_emit_out, = run_ok(
    "sokuryu thrust --emit-only",
    $sokuryu_bin, "thrust", "--emit-only",
    "--dir", tmp,
    "--upstream", "http://127.0.0.1:3000",
    "--port", "8080",
    "--cache-mb", "32",
    "--out", thrust_out
  )
  assert_contains(thrust_emit_out, "emitted ", "sokuryu thrust --emit-only output")
  thrust_rbst = File.join(thrust_out, "thrust.rbst")
  assert_file(thrust_rbst, "emitted thrust.rbst")
  thrust_src = File.read(thrust_rbst)
  assert_contains(thrust_src, "use_layer :front, enabled: :front, cache_mb: 32", "thrust.rbst :front layer")
  assert_contains(thrust_src, 'proxy_fallback env: "UPSTREAM_URL"', "thrust.rbst proxy_fallback")
  run_ok("r2r check thrust.rbst", $r2r_bin, "check", thrust_rbst)
  thrust_manifest = File.join(thrust_out, "crate", "Cargo.toml")
  assert_file(thrust_manifest, "thrust crate Cargo.toml")
  assert_file(File.join(thrust_out, "crate", "Cargo.lock"), "thrust crate Cargo.lock")
  assert_file(File.join(thrust_out, "crate", "src", "main.rs"), "thrust crate src/main.rs")
  run_ok(
    "cargo check thrust --locked -Dwarnings",
    "cargo", "check", "--locked", "--manifest-path", thrust_manifest,
    env: cargo_env
  )
  say "  cargo check thrust --locked with RUSTFLAGS=-Dwarnings: ok"
  _, thrust_bad_err, thrust_bad_status = run_raw(
    $sokuryu_bin, "thrust", "--emit-only", "--dir", tmp, "--upstream", "ftp://bad"
  )
  assert_true(!thrust_bad_status.success?, "sokuryu thrust rejects ftp:// upstream (stderr=#{clip(thrust_bad_err, 400)})")

  say "== 3. routes and database =="
  routes_text, = run_ok("sokuryu routes", $sokuryu_bin, "routes", "--dir", blog)
  assert_contains(routes_text, "/up", "text routes include /up")
  assert_contains(routes_text, "/posts", "text routes include /posts")
  routes_json, = run_ok("sokuryu routes --format json", $sokuryu_bin, "routes", "--dir", blog, "--format", "json")
  parsed_routes = JSON.parse(routes_json)
  route_keys = parsed_routes.fetch("routes").map { |route| "#{route['method']} #{route['path']}" }
  [
    "GET /up",
    "GET /posts",
    "GET /comments",
    "GET /billing/health",
    "GET /oauth/consent",
    "POST /session",
  ].each { |route| assert_true(route_keys.include?(route), "routes include #{route}") }

  run_ok("sokuryu db create", $sokuryu_bin, "db", "create", "--dir", blog)
  database = File.join(blog, "db", "development.sqlite3")
  assert_file(database, "sqlite database created")
  migrate_out, = run_ok("sokuryu db migrate", $sokuryu_bin, "db", "migrate", "--dir", blog)
  assert_contains(migrate_out, "applied", "db migrate output")
  rollback_out, = run_ok("sokuryu db rollback", $sokuryu_bin, "db", "rollback", "--dir", blog)
  assert_contains(rollback_out, "rolled back", "db rollback output")
  remigrate_out, = run_ok("sokuryu db migrate (re-apply)", $sokuryu_bin, "db", "migrate", "--dir", blog)
  assert_contains(remigrate_out, "applied", "db re-migrate output")
  seed_out, = run_ok("sokuryu db seed", $sokuryu_bin, "db", "seed", "--dir", blog)
  assert_contains(seed_out, "seeded", "db seed output")
  status_out, = run_ok("sokuryu db status", $sokuryu_bin, "db", "status", "--dir", blog)
  assert_contains(status_out, "posts: 1 row(s)", "seed row count == 1 via bundled sqlite")

  say "== 4. installable skills =="
  skills_help, = run_ok("sokuryu skills --help", $sokuryu_bin, "skills", "--help")
  assert_contains(skills_help, ".opencode/skills", "skills --help mentions .opencode/skills")
  assert_contains(skills_help, ".cursor/skills", "skills --help mentions .cursor/skills")
  assert_contains(skills_help, "--dry-run", "skills --help mentions --dry-run")
  assert_true(!skills_help.include?("claude"), "skills --help does not mention claude")
  assert_true(!skills_help.include?("codex"), "skills --help does not mention codex")

  skills_text, = run_ok("sokuryu skills list", $sokuryu_bin, "skills", "list")
  assert_contains(skills_text, ".opencode/skills", "skills list text shows .opencode/skills target")
  assert_contains(skills_text, ".cursor/skills", "skills list text shows .cursor/skills target")

  skills_json, = run_ok("sokuryu skills list --format json", $sokuryu_bin, "skills", "list", "--format", "json")
  skills = JSON.parse(skills_json)
  assert_eq(skills.map { |skill| skill["name"] }.sort, %w[sokuryu-app sokuryu-packs sokuryu-verify], "embedded skill names")
  skills.each do |skill|
    assert_hex64(skill["sha256"], "sha256 for #{skill['name']}")
    assert_true(skill["uri"].start_with?("sokuryu://skills/"), "#{skill['name']} URI")
    assert_true(skill["targets"].is_a?(Array), "#{skill['name']} targets is Array")
    assert_true(skill["targets"].any? { |t| t.include?(".opencode/skills/#{skill['name']}/SKILL.md") }, "#{skill['name']} targets opencode")
    assert_true(skill["targets"].any? { |t| t.include?(".cursor/skills/#{skill['name']}/SKILL.md") }, "#{skill['name']} targets cursor")
  end

  dry_dir = File.join(tmp, "skills-dry-run")
  FileUtils.mkdir_p(dry_dir)
  dry_out, = run_ok(
    "sokuryu skills install --dry-run",
    $sokuryu_bin, "skills", "install", "--agent", "all", "--project", "--dir", dry_dir, "--dry-run"
  )
  assert_contains(dry_out, "dry-run [opencode]", "dry-run outputs opencode preview")
  assert_contains(dry_out, "dry-run [cursor]", "dry-run outputs cursor preview")
  dry_entries = Dir.glob(File.join(dry_dir, "**", "*"), File::FNM_DOTMATCH).reject { |p| %w[. ..].include?(File.basename(p)) }
  assert_eq(dry_entries, [], "dry-run creates zero files or directories")

  neg_dir = File.join(tmp, "skills-neg")
  FileUtils.mkdir_p(neg_dir)
  %w[claude codex].each do |bad_agent|
    _, _, bad_status = run_raw(
      $sokuryu_bin, "skills", "install", "--agent", bad_agent, "--project", "--dir", neg_dir
    )
    assert_true(!bad_status.success?, "skills install rejects unsupported agent #{bad_agent}")
  end
  assert_true(!Dir.exist?(File.join(neg_dir, ".claude")), "rejected claude creates no .claude dir")
  assert_true(!Dir.exist?(File.join(neg_dir, ".codex")), "rejected codex creates no .codex dir")

  project = File.join(tmp, "skills-project")
  FileUtils.mkdir_p(project)
  install_out, = run_ok(
    "sokuryu skills install --agent all --project",
    $sokuryu_bin, "skills", "install", "--agent", "all", "--project", "--dir", project
  )
  assert_contains(install_out, "installed [opencode] sokuryu-app", "project install output")
  agent_roots = {
    "opencode" => ".opencode/skills",
    "cursor" => ".cursor/skills",
  }
  agent_roots.each do |agent, rel|
    %w[sokuryu-app sokuryu-packs sokuryu-verify].each do |skill|
      base = File.join(project, rel, skill)
      assert_file(File.join(base, "SKILL.md"), "#{agent} #{skill} SKILL.md")
      assert_file(File.join(base, ".sokuryu-skill.sha256"), "#{agent} #{skill} manifest")
    end
  end
  verify_out, = run_ok(
    "sokuryu skills verify --agent all --project",
    $sokuryu_bin, "skills", "verify", "--agent", "all", "--project", "--dir", project
  )
  assert_contains(verify_out, "verified 6 Sokuryu skill file(s)", "project verify count")

  tampered = File.join(project, ".opencode", "skills", "sokuryu-app", "SKILL.md")
  File.write(tampered, "tampered\n")
  _, _, tamper_status = run_raw(
    $sokuryu_bin, "skills", "verify", "--agent", "all", "--project", "--dir", project
  )
  assert_true(!tamper_status.success?, "skills verify detects tampered SKILL.md")

  reinstall_out, reinstall_err, reinstall_status = run_raw(
    $sokuryu_bin, "skills", "install", "--agent", "all", "--project", "--dir", project
  )
  assert_true(!reinstall_status.success?, "skills install refuses to overwrite tampered file")
  assert_contains(reinstall_out + reinstall_err, "--force", "refusal mentions --force")

  run_ok(
    "sokuryu skills install --force",
    $sokuryu_bin, "skills", "install", "--agent", "all", "--project", "--dir", project, "--force"
  )
  run_ok(
    "sokuryu skills verify after --force",
    $sokuryu_bin, "skills", "verify", "--agent", "all", "--project", "--dir", project
  )

  global_home = File.join(tmp, "home")
  global_env = $base_env.merge("SOKURYU_HOME" => global_home)
  run_ok(
    "sokuryu skills install --global",
    $sokuryu_bin, "skills", "install", "--agent", "all", "--global", "--dir", project,
    env: global_env
  )
  assert_file(File.join(global_home, ".config", "opencode", "skills", "sokuryu-app", "SKILL.md"), "global opencode skill")
  assert_file(File.join(global_home, ".cursor", "skills", "sokuryu-app", "SKILL.md"), "global cursor skill")
  global_verify, = run_ok(
    "sokuryu skills verify --global",
    $sokuryu_bin, "skills", "verify", "--agent", "all", "--global", "--dir", project,
    env: global_env
  )
  assert_contains(global_verify, "verified 6 Sokuryu skill file(s)", "global verify count")

  say "== 5. MCP server over stdio =="
  mcp_env = $base_env.merge(
    "SOKURYU_AUTH_SECRET" => "sokuryu-e2e-secret-" + ("b" * 48),
    "SOKURYU_MCP_TOKEN" => nil
  )
  mcp_help, = run_ok("sokuryu mcp --help", $sokuryu_bin, "mcp", "--help")
  assert_contains(mcp_help, "--http", "sokuryu mcp --help mentions --http")

  mcp_smoke_req = [
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"e2e-smoke","version":"0.1.0"}}}',
    '{"jsonrpc":"2.0","method":"notifications/initialized"}',
  ].join("\n") + "\n"
  mcp_smoke_out, mcp_smoke_err, mcp_smoke_status = Open3.capture3(
    mcp_env, $sokuryu_bin, "mcp",
    stdin_data: mcp_smoke_req
  )
  assert_true(mcp_smoke_status.success?, "sokuryu mcp piped-EOF handshake exits 0 (stderr=#{mcp_smoke_err})")
  assert_true(mcp_smoke_out.match?(/"name"\s*:\s*"sokuryu"/), "sokuryu mcp piped-EOF output contains name=sokuryu")
  assert_true(mcp_smoke_out.match?(/"version"\s*:\s*"0\.1\.0"/), "sokuryu mcp piped-EOF output contains version=0.1.0")

  with_mcp(mcp_env) do |client|
    init = client.request("initialize", {
      "protocolVersion" => "2025-03-26",
      "capabilities" => {},
      "clientInfo" => { "name" => "sokuryu-e2e", "version" => "0.1.0" },
    })
    assert_eq(init.dig("result", "serverInfo", "name"), "sokuryu", "MCP serverInfo.name")
    assert_eq(init.dig("result", "serverInfo", "version"), "0.1.0", "MCP serverInfo.version")
    client.notify("notifications/initialized")

    resources = client.request("resources/list")
    resource_uris = resources.dig("result", "resources").map { |resource| resource["uri"] }.sort
    assert_eq(
      resource_uris,
      %w[
        sokuryu://skills/port-laravel sokuryu://skills/port-rails sokuryu://skills/sokuryu-app
        sokuryu://skills/sokuryu-packs sokuryu://skills/sokuryu-verify
      ],
      "MCP resources/list"
    )

    app_skill = client.request("resources/read", { "uri" => "sokuryu://skills/sokuryu-app" })
    app_skill_text = app_skill.dig("result", "contents", 0, "text")
    assert_contains(app_skill_text, "name: sokuryu-app", "sokuryu-app resource frontmatter")
    assert_contains(app_skill_text, "# Sokuryu Application Guide", "sokuryu-app resource body")
    assert_contains(app_skill_text, "sokuryu generate authentication", "sokuryu-app resource CLI guidance")

    tools = client.request("tools/list")
    tool_names = tools.dig("result", "tools").map { |tool| tool["name"] }.sort
    assert_eq(
      tool_names,
      %w[
        capture_trace_regression emit_diff expand_block format_rbst generate_deploy generate_model
        generate_scaffold inspect_at inspect_schema list_routes query_traces schema_check type_graph
      ],
      "MCP tools/list"
    )

    routes_response = client.request("tools/call", {
      "name" => "list_routes",
      "arguments" => { "dir" => blog },
    })
    routes_payload = mcp_payload(routes_response, "list_routes")
    assert_true(routes_payload["count"].to_i > 0, "list_routes count is positive")
    mcp_route_keys = routes_payload.fetch("routes").map { |route| "#{route['method']} #{route['path']}" }
    assert_true(mcp_route_keys.include?("GET /up"), "list_routes includes GET /up")
    assert_true(mcp_route_keys.include?("GET /posts"), "list_routes includes GET /posts")

    schema_response = client.request("tools/call", {
      "name" => "inspect_schema",
      "arguments" => { "dir" => blog },
    })
    schema_payload = mcp_payload(schema_response, "inspect_schema")
    table_names = schema_payload.fetch("tables").map { |table| table["name"] }
    %w[posts comments add_slug_to_posts].each do |table|
      assert_true(table_names.include?(table), "inspect_schema includes #{table}")
    end
    model_names = schema_payload.fetch("models").map { |model| model["name"] }
    assert_true(model_names.include?("Post"), "inspect_schema includes Post")
    assert_true(model_names.include?("Comment"), "inspect_schema includes Comment")

    mcp_ws = File.join(tmp, "mcp_gen_ws")
    Dir.mkdir(mcp_ws)
    gm = mcp_payload(client.request("tools/call", { "name" => "generate_model", "arguments" => { "dir" => mcp_ws, "name" => "BlogPost", "fields" => "title:string body:text author:references" } }), "generate_model")
    assert_eq(gm["model"], "BlogPost", "MCP generate_model model")
    assert_eq(gm["table"], "blog_posts", "MCP generate_model table")
    assert_true(gm.fetch("files").include?("models/blog_post.rbst") && File.file?(File.join(mcp_ws, "models/blog_post.rbst")), "MCP generate_model writes model")
    gm_dup = client.request("tools/call", { "name" => "generate_model", "arguments" => { "dir" => mcp_ws, "name" => "BlogPost", "fields" => "title:string" } })
    assert_true(gm_dup["error"] || gm_dup.dig("result", "isError") == true, "MCP generate_model refuses overwrite")
    gs = mcp_payload(client.request("tools/call", { "name" => "generate_scaffold", "arguments" => { "dir" => mcp_ws, "name" => "Comment", "fields" => "body:text" } }), "generate_scaffold")
    assert_eq(gs["route_hint"], "resources :comments", "MCP generate_scaffold route_hint")
    %w[controllers/comments_controller.rbst views/comments/index.html.rbst views/comments/show.html.rbst].each { |rel| assert_true(File.file?(File.join(mcp_ws, rel)), "MCP generate_scaffold writes #{rel}") }
    assert_eq(mcp_payload(client.request("tools/call", { "name" => "inspect_schema", "arguments" => { "dir" => mcp_ws } }), "inspect_schema mcp_ws").fetch("models").find { |m| m["name"] == "BlogPost" }&.dig("table"), "blog_posts", "MCP inspect_schema model table")
    sc_ok = mcp_payload(client.request("tools/call", { "name" => "schema_check", "arguments" => { "dir" => mcp_ws } }), "schema_check valid")
    assert_eq(sc_ok["ok"], true, "MCP schema_check ok on generated files")
    File.write(File.join(mcp_ws, "broken.rbst"), "model :Broken do\n  table :broken\n")
    sc_bad = mcp_payload(client.request("tools/call", { "name" => "schema_check", "arguments" => { "dir" => mcp_ws } }), "schema_check broken")
    assert_eq(sc_bad["ok"], false, "MCP schema_check catches broken .rbst")

    graph = mcp_payload(client.request("tools/call", { "name" => "type_graph", "arguments" => { "dir" => blog } }), "type_graph")
    assert_true(graph["nodes"].is_a?(Array), "type_graph nodes array")
    assert_true(graph["edges"].is_a?(Array), "type_graph edges array")
    assert_true(graph["packs"].is_a?(Array), "type_graph packs array")
    assert_true(graph.key?("dir"), "type_graph reports dir")

    diff = mcp_payload(client.request("tools/call", { "name" => "emit_diff", "arguments" => { "dir" => blog, "file" => "config/application.rbst" } }), "emit_diff")
    assert_true(diff["emitted_count"].to_i > 0, "emit_diff emitted_count positive")
    %w[added changed removed files].each { |field| assert_true(diff[field].is_a?(Array), "emit_diff #{field} array") }
    assert_true(diff["unchanged"].is_a?(Integer), "emit_diff unchanged integer")
  end

  say "== 6. public scrub of generated output =="
  forbidden = FORBIDDEN_B64.map { |encoded| encoded.unpack1("m0") }
  hits = []
  [blog, project].each do |root|
    each_text_file(root) do |path, body|
      forbidden.each_with_index do |token, index|
        hits << "#{relative_to(root, path)} (token #{index + 1})" if body.include?(token)
      end
    end
  end
  assert_true(hits.empty?, "generated output contains no internal tokens: #{hits.join(', ')}")

  assert_eq($skips, 0, "zero skipped e2e checks")
  puts
  puts "PASS: sokuryu e2e (#{$checks} checks, 0 skips)"
end
