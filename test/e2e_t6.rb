#!/usr/bin/env ruby
# frozen_string_literal: true

# Offline end-to-end acceptance test for Sokuryu Wave T6 declarative generators
# (job, cron, mailer, storage, cache, telemetry), model attachments, native
# bundled SQLite db commands, and locked offline -Dwarnings compilation.
#
# Usage: ruby sokuryu/test/e2e_t6.rb <sokuryu_bin> <r2r_bin>

require "fileutils"
require "open3"
require "tmpdir"

USAGE = "usage: ruby sokuryu/test/e2e_t6.rb <sokuryu_bin> <r2r_bin>"

FORBIDDEN_B64 = %w[
  cnJhaWxz
  UlJlY29yZA==
  U29saWQgQmF0dGVyaWVz
  UlJBSUxTX01BU1RFUl9LRVk=
  cmFqLWRhZW1vbg==
  ZXhlYy1tY3Atc2VydmVy
].freeze

$checks = 0

def fail_test(msg)
  warn "FAIL: #{msg}"
  exit 1
end

def assert_true(cond, label)
  fail_test(label) unless cond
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
  assert_true(File.file?(path), "missing file: #{label || path}")
end

def run_ok(label, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  unless status.success?
    fail_test("#{label} failed (#{status.exitstatus})\nCMD: #{cmd.join(' ')}\nSTDOUT:\n#{out}\nSTDERR:\n#{err}")
  end
  [out, err]
end

abort USAGE unless ARGV.length == 2
sokuryu_bin = File.expand_path(ARGV[0])
r2r_bin = File.expand_path(ARGV[1])
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")

base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-t6-") do |tmp|
  puts "== T6 1. scaffold + declarative T6 generators =="
  run_ok("sokuryu new t6_app", sokuryu_bin, "new", "t6_app", "--dir", tmp, env: base_env)
  app_dir = File.join(tmp, "t6_app")
  app_rbst = File.join(app_dir, "config", "application.rbst")
  jobs_rbst = File.join(app_dir, "config", "jobs.rbst")
  assert_file(app_rbst, "config/application.rbst")

  gen_cmds = [
    ["job", "WelcomeJob", "email:string"],
    ["cron", "NightlySweep", "0 3 * * *", "WelcomeJob"],
    ["mailer", "UserMailer"],
    ["storage", "local"],
    ["cache", "sqlite"],
    ["telemetry", "otel"],
  ]
  gen_cmds.each do |args|
    run_ok("sokuryu generate #{args.join(' ')}", sokuryu_bin, "generate", *args, "--dir", app_dir, env: base_env)
  end

  # Verify idempotency: re-running every T6 generator never duplicates declarations.
  gen_cmds.each do |args|
    run_ok("idempotent sokuryu generate #{args.join(' ')}", sokuryu_bin, "generate", *args, "--dir", app_dir, env: base_env)
  end

  src = File.read(app_rbst)
  assert_eq(src.scan(/^\s*job :WelcomeJob\b/).length, 1, "job :WelcomeJob declared once")
  assert_eq(src.scan(/^\s*cron :NightlySweep\b/).length, 1, "cron :NightlySweep declared once")
  assert_eq(src.scan(/^\s*mailer :UserMailer\b/).length, 1, "mailer :UserMailer declared once")
  assert_eq(src.scan(/^\s*mail_inbox :dev\b/).length, 1, "mail_inbox :dev declared once")
  assert_eq(src.scan(/^\s*storage :local\b/).length, 1, "storage :local declared once")
  assert_eq(src.scan(/^\s*cache :sqlite\b/).length, 1, "cache :sqlite declared once")
  assert_eq(src.scan(/^\s*telemetry :otel\b/).length, 1, "telemetry :otel declared once")
  assert_contains(src, "set :jobs_backend, :sqlite", "jobs_backend set")
  assert_contains(src, "set :mail_transport, :dev", "mail_transport set")
  assert_contains(src, 'service: "t6_app", request_id: true', "telemetry service name")
  assert_true(!Dir.exist?(File.join(app_dir, "rust")), "T6 generators emit zero Rust boilerplate")

  puts "== T6 2. attachment + declarative T6 routes + r2r check =="
  src = src.sub(
    "  model :Post, table: :posts do\n",
    "  model :Post, table: :posts do\n    has_one_attached :avatar, content_types: [\"image/png\"], max_bytes: 5_242_880\n"
  )
  t6_routes = <<~RUBY
      get "/cached/:key" do
        cache_fetch(params[:key], 30) { "warm-value" }
      end
      post "/enqueue" do
        enqueue_job(:WelcomeJob, { email: "hi@example.test" })
      end
      post "/send-mail" do
        deliver_mail(:UserMailer, :welcome, "hi@example.test")
      end
      put "/blobs/:key" do
        storage_put(params[:key], upload)
      end
      get "/blobs/:key" do
        storage_get(params[:key])
      end
  RUBY
  last_end = src.rindex(/^end\s*$/)
  fail_test("missing closing end in config/application.rbst") if last_end.nil?
  File.write(app_rbst, src[0...last_end] + t6_routes + src[last_end..])

  run_ok("r2r check t6 application.rbst", r2r_bin, "check", app_rbst, env: base_env)
  run_ok("r2r check t6 jobs.rbst", r2r_bin, "check", jobs_rbst, env: base_env)

  puts "== T6 3. emit + cargo check --locked --offline -Dwarnings =="
  emit_dir = File.join(app_dir, "build", "t6-emit")
  run_ok("r2r build --emit-only t6", r2r_bin, "build", "--emit-only", app_rbst, "-o", emit_dir, env: base_env)

  %w[
    Cargo.toml
    Cargo.lock
    src/main.rs
    src/jobs.rs
    src/mail_inbox.rs
    src/storage.rs
    src/cache.rs
    src/layers.rs
    src/db.rs
  ].each { |rel| assert_file(File.join(emit_dir, rel), "emitted #{rel}") }

  forbidden = FORBIDDEN_B64.map { |b| b.unpack1("m0") }
  Dir.glob(File.join(emit_dir, "src", "**", "*.rs")).each do |rs_path|
    body = File.read(rs_path)
    assert_true(!body.include?("unsafe "), "no unsafe in #{File.basename(rs_path)}")
    forbidden.each_with_index do |tok, idx|
      assert_true(!body.include?(tok), "scrub clean #{File.basename(rs_path)} (token #{idx + 1})")
    end
  end

  cargo_env = base_env.merge(
    "RUSTFLAGS" => "-Dwarnings",
    "CARGO_TARGET_DIR" => ENV["CARGO_TARGET_DIR"] || File.join(tmp, "cargo-target")
  )
  run_ok(
    "cargo check --locked --offline -Dwarnings",
    "cargo", "check", "--locked", "--offline", "--manifest-path", File.join(emit_dir, "Cargo.toml"),
    env: cargo_env
  )
  puts "  cargo check --locked --offline -Dwarnings: ok"

  puts "== T6 4. native bundled SQLite db flow + T6 skill sync =="
  run_ok("t6 db create", sokuryu_bin, "db", "create", "--dir", app_dir, env: base_env)
  run_ok("t6 db migrate", sokuryu_bin, "db", "migrate", "--dir", app_dir, env: base_env)
  run_ok("t6 db seed", sokuryu_bin, "db", "seed", "--dir", app_dir, env: base_env)
  status_out, = run_ok("t6 db status", sokuryu_bin, "db", "status", "--dir", app_dir, env: base_env)
  assert_contains(status_out, "posts: 1 row(s)", "t6 db status shows seeded post")

  skills_proj = File.join(tmp, "skills-t6")
  FileUtils.mkdir_p(skills_proj)
  run_ok("install skills", sokuryu_bin, "skills", "install", "--agent", "opencode", "--project", "--dir", skills_proj, env: base_env)
  run_ok("verify skills", sokuryu_bin, "skills", "verify", "--agent", "opencode", "--project", "--dir", skills_proj, env: base_env)
  app_skill = File.read(File.join(skills_proj, ".opencode", "skills", "sokuryu-app", "SKILL.md"))
  verify_skill = File.read(File.join(skills_proj, ".opencode", "skills", "sokuryu-verify", "SKILL.md"))
  assert_contains(app_skill, "telemetry :otel", "sokuryu-app documents telemetry")
  assert_contains(app_skill, "mail_inbox :dev", "sokuryu-app documents mail_inbox")
  assert_contains(app_skill, "cache_fetch", "sokuryu-app documents cache_fetch")
  assert_contains(verify_skill, "/sokuryu/mails", "sokuryu-verify documents /sokuryu/mails")
  assert_contains(verify_skill, "traceparent", "sokuryu-verify documents traceparent")

  puts
  puts "PASS: sokuryu e2e_t6 (#{$checks} checks, 0 skips)"
end
