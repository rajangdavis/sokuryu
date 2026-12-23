#!/usr/bin/env ruby
# frozen_string_literal: true
# Live E2E for Wave B-Bindings UX:
# sokuryu new [--pure], integrations/bindings, add/remove, generate binding,
# fail-closed set :rust, :none, executable cargo test oracle, and skills sync.
# Usage: ruby sokuryu/test/e2e_bindings.rb <sokuryu_bin> <r2r_bin>

require "fileutils"
require "json"
require "open3"
require "tmpdir"

$checks = 0

def fail_test(msg)
  warn "FAIL: #{msg}"
  exit 1
end

def assert_true(cond, label)
  fail_test(label) unless cond
  $checks += 1
end

def assert_contains(text, needle, label)
  assert_true(text.to_s.include?(needle), "#{label}: missing #{needle.inspect} in:\n#{text}")
end

def run_ok(label, *cmd, env: {}, stdin_data: nil)
  out, err, status = Open3.capture3(env, *cmd, stdin_data: stdin_data)
  unless status.success?
    fail_test("#{label} failed (#{status.exitstatus})\nCMD: #{cmd.join(' ')}\nSTDOUT:\n#{out}\nSTDERR:\n#{err}")
  end
  $checks += 1
  [out, err]
end

def run_fail(label, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  if status.success?
    fail_test("#{label} unexpectedly succeeded\nSTDOUT:\n#{out}\nSTDERR:\n#{err}")
  end
  $checks += 1
  [out, err]
end

sokuryu_bin = File.expand_path(ARGV[0].to_s)
r2r_bin = File.expand_path(ARGV[1].to_s)
fail_test("usage: ruby sokuryu/test/e2e_bindings.rb <sokuryu_bin> <r2r_bin>") if ARGV.length < 2
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")
base_env = { "R2R_BIN" => r2r_bin }

verified_slugs = %w[sanitizer onebox gzip http webhook_hmac]
rt_slugs = %w[onebox gzip webhook_hmac]

Dir.mktmpdir("sokuryu-e2e-bindings-") do |tmp|
  puts "== 1. sokuryu new default vs --pure =="
  run_ok("new opt_app", sokuryu_bin, "new", "opt_app", "--dir", tmp, env: base_env)
  opt_dir = File.join(tmp, "opt_app")
  opt_app_rbst = File.join(opt_dir, "config", "application.rbst")
  opt_src = File.read(opt_app_rbst)
  assert_true(!opt_src.include?("set :rust, :none"), "opt_app omits set :rust, :none")
  assert_contains(File.read(File.join(opt_dir, "README.md")), "sokuryu integrations", "opt_app README mentions sokuryu integrations")

  run_ok("new pure_app --pure", sokuryu_bin, "new", "pure_app", "--dir", tmp, "--pure", env: base_env)
  pure_dir = File.join(tmp, "pure_app")
  pure_src = File.read(File.join(pure_dir, "config", "application.rbst"))
  assert_contains(pure_src, "set :rust, :none", "pure_app includes set :rust, :none")

  puts "== 2. sokuryu integrations & sokuryu bindings alias =="
  empty_dir = File.join(tmp, "empty_dir")
  FileUtils.mkdir_p(empty_dir)
  json_raw, = run_ok("integrations --format json outside app", sokuryu_bin, "integrations", "--dir", empty_dir, "--format", "json", env: base_env)
  parsed = JSON.parse(json_raw)
  items = parsed.fetch("integrations")
  assert_true(items.count { |x| x["status"] == "verified" } == 5, "5 verified items")
  assert_true(items.count { |x| x["status"] == "roadmap" } == 20, "20 roadmap items")
  assert_true(items.all? { |x| x["installed"] == false }, "all uninstalled outside app")

  bindings_txt, = run_ok("bindings alias --status verified", sokuryu_bin, "bindings", "--dir", opt_dir, "--status", "verified", env: base_env)
  verified_slugs.each do |slug|
    assert_contains(bindings_txt, slug, "bindings verified lists #{slug}")
  end
  assert_true(!bindings_txt.include?("[installed]"), "nothing marked [installed] initially")

  road_raw, = run_ok("integrations --status roadmap --format json", sokuryu_bin, "integrations", "--dir", opt_dir, "--status", "roadmap", "--format", "json", env: base_env)
  road_items = JSON.parse(road_raw).fetch("integrations")
  assert_true(road_items.count { |x| x["status"] == "verified" } == 0, "roadmap filter has 0 verified")
  assert_true(road_items.any? { |x| x["slug"] == "markdown" }, "roadmap filter includes markdown")

  puts "== 3. Fail-closed --pure security switch =="
  out, err = run_fail("add sanitizer fails on pure_app", sokuryu_bin, "add", "sanitizer", "--dir", pure_dir, env: base_env)
  assert_contains("#{out}#{err}", "set :rust, :none", "pure add error mentions set :rust, :none")
  assert_true(!File.exist?(File.join(pure_dir, "bindings", "sanitizer.rbst")), "pure add does not write sanitizer.rbst")

  out, err = run_fail("generate binding fails on pure_app", sokuryu_bin, "generate", "binding", "Greeter", "--dir", pure_dir, env: base_env)
  assert_contains("#{out}#{err}", "set :rust, :none", "pure generate binding mentions set :rust, :none")
  assert_true(!File.exist?(File.join(pure_dir, "bindings", "greeter.rbst")), "pure generate does not write greeter.rbst")

  pure_paren_path = File.join(pure_dir, "config", "application.rbst")
  File.write(pure_paren_path, pure_src.sub("set :rust, :none", "set(:rust, :none)"))
  out, err = run_fail("add sanitizer fails on parenthesized set(:rust, :none)", sokuryu_bin, "add", "sanitizer", "--dir", pure_dir, env: base_env)
  assert_contains("#{out}#{err}", "set :rust, :none", "parenthesized pure add mentions set :rust, :none")
  assert_true(!File.exist?(File.join(pure_dir, "bindings", "sanitizer.rbst")), "parenthesized pure add does not write sanitizer.rbst")

  puts "== 4. sokuryu add (all 5 V0) + idempotency + conflict + --force + --no-wire + rejections =="
  verified_slugs.each do |slug|
    run_ok("add #{slug}", sokuryu_bin, "add", slug, "--dir", opt_dir, env: base_env)
    assert_true(File.file?(File.join(opt_dir, "bindings", "#{slug}.rbst")), "bindings/#{slug}.rbst created")
    if rt_slugs.include?(slug)
      assert_true(File.file?(File.join(opt_dir, "bindings", "#{slug}_rt.rs")), "bindings/#{slug}_rt.rs created")
    end
  end

  ver_inst_raw, = run_ok("integrations verified json after install", sokuryu_bin, "integrations", "--dir", opt_dir, "--status", "verified", "--format", "json", env: base_env)
  ver_inst = JSON.parse(ver_inst_raw).fetch("integrations")
  assert_true(ver_inst.length == 5 && ver_inst.all? { |x| x["installed"] == true }, "all 5 verified marked installed:true")

  ver_inst_txt, = run_ok("integrations verified text after install", sokuryu_bin, "integrations", "--dir", opt_dir, "--status", "verified", env: base_env)
  assert_true(ver_inst_txt.scan("[installed]").length == 5, "all 5 verified marked [installed] in text")

  idem_out, = run_ok("idempotent add sanitizer", sokuryu_bin, "add", "sanitizer", "--dir", opt_dir, env: base_env)
  assert_contains(idem_out, "unchanged", "idempotent add reports unchanged")
  assert_contains(idem_out, "already wired", "idempotent add reports already wired")
  san_wire_count = File.read(opt_app_rbst).lines.count { |l| l.strip == "use_bindings :sanitizer" }
  assert_true(san_wire_count == 1, "only 1 use_bindings :sanitizer line")

  san_rbst_path = File.join(opt_dir, "bindings", "sanitizer.rbst")
  File.write(san_rbst_path, File.read(san_rbst_path) + "# local edit\n")
  out, err = run_fail("conflict on modified sanitizer.rbst", sokuryu_bin, "add", "sanitizer", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "--force", "conflict mentions --force")
  run_ok("add sanitizer --force", sokuryu_bin, "add", "sanitizer", "--dir", opt_dir, "--force", env: base_env)
  assert_true(!File.read(san_rbst_path).include?("# local edit"), "--force restores clean sanitizer.rbst")

  nowire_dir = File.join(tmp, "nowire_dir")
  FileUtils.mkdir_p(nowire_dir)
  run_ok("add gzip --no-wire", sokuryu_bin, "add", "gzip", "--dir", nowire_dir, "--no-wire", env: base_env)
  assert_true(File.file?(File.join(nowire_dir, "bindings", "gzip.rbst")), "--no-wire writes gzip.rbst")
  assert_true(File.file?(File.join(nowire_dir, "bindings", "gzip_rt.rs")), "--no-wire writes gzip_rt.rs")

  out, err = run_fail("add roadmap markdown", sokuryu_bin, "add", "markdown", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "roadmap", "roadmap rejection mentions roadmap")
  out, err = run_fail("add unknown bogus_pkg", sokuryu_bin, "add", "bogus_pkg", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "unknown integration", "unknown rejection mentions unknown integration")
  out, err = run_fail("add path traversal ../sanitizer", sokuryu_bin, "add", "../sanitizer", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "invalid integration name", "traversal add rejected")
  out, err = run_fail("add slash foo/bar", sokuryu_bin, "add", "foo/bar", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "invalid integration name", "slash add rejected")

  puts "== 5. sokuryu generate binding & g shorthand =="
  run_ok("generate binding Greeter", sokuryu_bin, "generate", "binding", "Greeter", "--dir", opt_dir, env: base_env)
  assert_true(File.file?(File.join(opt_dir, "bindings", "greeter.rbst")), "greeter.rbst created")
  assert_true(File.file?(File.join(opt_dir, "bindings", "greeter_rt.rs")), "greeter_rt.rs created")
  assert_contains(File.read(opt_app_rbst), "use_bindings :greeter", "use_bindings :greeter wired")

  run_ok("g binding HtmlExtra ammonia=4.2", sokuryu_bin, "g", "binding", "HtmlExtra", "ammonia=4.2", "--dir", opt_dir, env: base_env)
  assert_contains(File.read(File.join(opt_dir, "bindings", "html_extra.rbst")), "crate \"ammonia\", \"4.2\"", "HtmlExtra includes ammonia 4.2")
  assert_contains(File.read(opt_app_rbst), "use_bindings :html_extra", "use_bindings :html_extra wired")

  out, err = run_fail("duplicate generate binding Greeter", sokuryu_bin, "generate", "binding", "Greeter", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "already exists", "duplicate generate mentions already exists")
  out, err = run_fail("invalid crate spec bad_spec", sokuryu_bin, "generate", "binding", "BadOne", "bad_spec", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "name=version", "invalid spec mentions name=version")
  out, err = run_fail("generate binding path traversal ../escape", sokuryu_bin, "generate", "binding", "../escape", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "invalid binding name", "traversal generate rejected")
  assert_true(!File.exist?(File.join(opt_dir, "bindings", "escape.rbst")), "traversal generate writes no escape.rbst")
  out, err = run_fail("generate binding slash foo/bar", sokuryu_bin, "generate", "binding", "foo/bar", "--dir", opt_dir, env: base_env)
  assert_contains("#{out}#{err}", "invalid binding name", "slash generate rejected")

  puts "== 6. Executable-Oracle Compilation & Execution =="
  routes_patch = <<~RBST
    params :CleanIn do
      field :html, :string, in: :json
    end

    params :OneboxIn do
      field :host, :string, in: :json
      field :html, :string, in: :json
    end

    params :GzipIn do
      field :text, :string, in: :json
    end

    params :FetchIn do
      field :url, :string, in: :json
    end

    params :HookIn do
      field :secret, :string, in: :json
      field :payload, :string, in: :json
      field :sig, :string, in: :json
    end

    post "/clean", params: :CleanIn do
      clean = Sanitizer.clean(params[:html])
      render json: { clean: clean }
    end

    post "/onebox", params: :OneboxIn do
      card = Onebox.extract(params[:host], params[:html])
      render json: { title: card.title, image_url: card.image_url }
    end

    post "/gzip", params: :GzipIn do
      raw = params[:text].bytes
      compressed = Gzip.compress(raw)
      restored = Gzip.decompress(compressed)
      render json: { restored: restored.to_s, compressed_len: compressed.length }
    end

    post "/fetch", params: :FetchIn do
      body = Http.get(params[:url])
      render json: { body: body }
    end

    post "/hook", params: :HookIn do
      expected = WebhookHmac.sign_hex(params[:secret], params[:payload].bytes)
      ok = WebhookHmac.verify(params[:secret], params[:payload].bytes, params[:sig])
      render json: { expected: expected, verified: ok }
    end

    get "/greet" do
      text Greeter.ping("sokuryu")
    end
  RBST

  app_src = File.read(opt_app_rbst)
  patched_src = app_src.sub(/\nend\s*\z/, "\n#{routes_patch}end\n")
  assert_true(patched_src != app_src, "patched routes into opt_app application.rbst")
  File.write(opt_app_rbst, patched_src)

  run_ok("sokuryu check opt_app", sokuryu_bin, "check", "--dir", opt_dir, env: base_env)

  emit_out = File.join(tmp, "emit_opt_app")
  run_ok("r2r build --emit-only opt_app", r2r_bin, "build", "--emit-only", opt_app_rbst, "-o", emit_out, env: base_env)
  assert_true(File.file?(File.join(emit_out, "Cargo.lock")), "emitted Cargo.lock exists")
  assert_true(File.file?(File.join(emit_out, "src", "bindings.rs")), "emitted src/bindings.rs exists")

  cargo_env = base_env.merge(
    "RUSTFLAGS" => "-Dwarnings",
    "CARGO_TARGET_DIR" => ENV["CARGO_TARGET_DIR"] || File.join(tmp, "cargo-target")
  )
  cargo_out, = run_ok("cargo test --locked --offline on emitted crate", "cargo", "test", "--locked", "--offline", "--manifest-path", File.join(emit_out, "Cargo.toml"), env: cargo_env)
  assert_contains(cargo_out, "test result: ok", "cargo test reported ok")
  passed_match = cargo_out.match(/(\d+) passed;/)
  assert_true(!passed_match.nil? && passed_match[1].to_i > 0, "generated binding_examples tests ran and passed (#{cargo_out})")
  assert_contains(cargo_out, "binding_sanitizer_clean_example_1 ... ok", "sanitizer example test passed")
  assert_contains(cargo_out, "binding_greeter_ping_example_1 ... ok", "greeter example test passed")
  assert_contains(cargo_out, "binding_html_extra_ping_example_1 ... ok", "html_extra example test passed")

  puts "== 7. sokuryu remove & sokuryu rm alias =="
  run_ok("new rm_app", sokuryu_bin, "new", "rm_app", "--dir", tmp, env: base_env)
  rm_dir = File.join(tmp, "rm_app")
  run_ok("rm_app add webhook_hmac", sokuryu_bin, "add", "webhook_hmac", "--dir", rm_dir, env: base_env)
  run_ok("rm_app generate binding Greeter", sokuryu_bin, "generate", "binding", "Greeter", "--dir", rm_dir, env: base_env)
  run_ok("sokuryu remove webhook_hmac", sokuryu_bin, "remove", "webhook_hmac", "--dir", rm_dir, env: base_env)
  run_ok("sokuryu rm greeter", sokuryu_bin, "rm", "greeter", "--dir", rm_dir, env: base_env)

  rm_app_src = File.read(File.join(rm_dir, "config", "application.rbst"))
  assert_true(!rm_app_src.include?("use_bindings :webhook_hmac"), "webhook_hmac unwired")
  assert_true(!rm_app_src.include?("use_bindings :greeter"), "greeter unwired")
  assert_true(!File.exist?(File.join(rm_dir, "bindings", "webhook_hmac.rbst")), "webhook_hmac.rbst removed")
  assert_true(!File.exist?(File.join(rm_dir, "bindings", "webhook_hmac_rt.rs")), "webhook_hmac_rt.rs removed")
  assert_true(!File.exist?(File.join(rm_dir, "bindings", "greeter.rbst")), "greeter.rbst removed")
  assert_true(!File.exist?(File.join(rm_dir, "bindings", "greeter_rt.rs")), "greeter_rt.rs removed")

  rm_idem, = run_ok("idempotent remove webhook_hmac", sokuryu_bin, "remove", "webhook_hmac", "--dir", rm_dir, env: base_env)
  assert_contains(rm_idem, "not installed", "repeat remove reports not installed")
  out, err = run_fail("remove path traversal ../webhook_hmac", sokuryu_bin, "remove", "../webhook_hmac", "--dir", rm_dir, env: base_env)
  assert_contains("#{out}#{err}", "invalid binding name", "traversal remove rejected")
  run_ok("sokuryu check rm_app after removals", sokuryu_bin, "check", "--dir", rm_dir, env: base_env)

  puts "== 8. Embedded sokuryu-app skill sync =="
  run_ok("skills install opencode", sokuryu_bin, "skills", "install", "--dir", rm_dir, "--project", "--agent", "opencode", env: base_env)
  run_ok("skills verify opencode", sokuryu_bin, "skills", "verify", "--dir", rm_dir, "--project", "--agent", "opencode", env: base_env)
  skill_md = File.read(File.join(rm_dir, ".opencode", "skills", "sokuryu-app", "SKILL.md"))
  assert_contains(skill_md, "sokuryu add", "installed SKILL.md mentions sokuryu add")
  assert_contains(skill_md, "sokuryu integrations", "installed SKILL.md mentions sokuryu integrations")
  assert_contains(skill_md, "--pure", "installed SKILL.md mentions --pure")

  puts
  puts "PASS: e2e_bindings (#{$checks} checks)"
end
