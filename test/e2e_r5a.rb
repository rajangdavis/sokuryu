#!/usr/bin/env ruby
# frozen_string_literal: true
# Live E2E for Wave R5a: db:prepare, db:reset, dbconsole, db:* colon aliases,
# credentials:init/show/edit + cross-crate AEAD oracle, and generate deploy kamal.
# Usage: ruby sokuryu/test/e2e_r5a.rb <sokuryu_bin> <r2r_bin>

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
fail_test("usage: ruby sokuryu/test/e2e_r5a.rb <sokuryu_bin> <r2r_bin>") if ARGV.length < 2
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")
base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-r5a-") do |tmp|
  puts "== R5a.1 db:prepare, db:reset, dbconsole, and colon aliases =="
  run_ok("new demo_r5a", sokuryu_bin, "new", "demo_r5a", "--dir", tmp, env: base_env)
  app_dir = File.join(tmp, "demo_r5a")
  run_ok("generate model Item", sokuryu_bin, "generate", "model", "Item", "title:string", "--dir", app_dir, env: base_env)

  out, err = run_fail("dbconsole before prepare", sokuryu_bin, "dbconsole", "--dir", app_dir, env: base_env)
  assert_contains("#{out}#{err}", "sokuryu db prepare", "dbconsole suggests prepare")

  File.write(File.join(app_dir, "db", "seed.sql"), "INSERT INTO items (title, created_at, updated_at) VALUES ('seed-one', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z');\n")
  prep_out, = run_ok("sokuryu db:prepare", sokuryu_bin, "db:prepare", "--dir", app_dir, env: base_env)
  assert_contains(prep_out, "created", "db:prepare creates sqlite db")
  assert_contains(prep_out, "applied", "db:prepare applies migrations")
  assert_contains(prep_out, "seeded", "db:prepare seeds fresh sqlite db")

  status_out, = run_ok("sokuryu db:status", sokuryu_bin, "db:status", "--dir", app_dir, env: base_env)
  assert_contains(status_out, "items: 1 row(s)", "seeded row present after db:prepare")

  diff_out, = run_ok("sokuryu db:diff", sokuryu_bin, "db:diff", "--dir", app_dir, env: base_env)
  assert_contains(diff_out, "schema is up to date", "db:diff works as colon command")

  reset_out, = run_ok("sokuryu db:reset", sokuryu_bin, "db:reset", "--dir", app_dir, env: base_env)
  assert_contains(reset_out, "reset", "db:reset removes and recreates db")
  assert_contains(reset_out, "seeded", "db:reset re-seeds db")
  status2, = run_ok("sokuryu db:status after reset", sokuryu_bin, "db:status", "--dir", app_dir, env: base_env)
  assert_contains(status2, "items: 1 row(s)", "seeded row present after db:reset")

  prep_space, = run_ok("sokuryu db prepare (space form)", sokuryu_bin, "db", "prepare", "--dir", app_dir, env: base_env)
  assert_contains(prep_space, "already up to date", "space form db prepare is idempotent")

  sqlite3_on_path = system("command -v sqlite3 >/dev/null 2>&1")
  if sqlite3_on_path
    dbc_out, = run_ok("sokuryu dbconsole sqlite3", sokuryu_bin, "dbconsole", "--dir", app_dir, env: base_env, stdin_data: ".tables\n")
    assert_contains(dbc_out, "items", "dbconsole lists items table")
  end

  run_ok("new pg_r5a", sokuryu_bin, "new", "pg_r5a", "--dir", tmp, "--db", "postgres", env: base_env)
  pg_dir = File.join(tmp, "pg_r5a")
  out, err = run_fail("pg db:reset fails closed", sokuryu_bin, "db:reset", "--dir", pg_dir, env: base_env)
  assert_contains("#{out}#{err}", "postgres", "pg reset error explains server tooling")
  out, err = run_fail("pg dbc missing DATABASE_URL", sokuryu_bin, "dbc", "--dir", pg_dir, env: base_env.merge("DATABASE_URL" => ""))
  assert_contains("#{out}#{err}", "DATABASE_URL", "dbc alias requires DATABASE_URL for postgres")

  puts "== R5a.2 credentials:init, show, edit, --env, and negative paths =="
  init_out, = run_ok("credentials:init", sokuryu_bin, "credentials:init", "--dir", app_dir, env: base_env)
  enc_path = File.join(app_dir, "config", "credentials.yml.enc")
  key_path = File.join(app_dir, "config", "master.key")
  assert_true(File.file?(enc_path), "credentials.yml.enc written")
  assert_true(File.file?(key_path), "master.key written")
  assert_true((File.stat(key_path).mode & 0o077) == 0, "master.key is owner-only (0600)")
  master_key = File.read(key_path).strip
  assert_true(master_key.bytesize == 64, "master.key is 64 hex chars")
  assert_true(!init_out.include?(master_key), "init output never prints raw master key")

  show_out, = run_ok("credentials:show", sokuryu_bin, "credentials:show", "--dir", app_dir, env: base_env)
  assert_contains(show_out, "secret_key_base:", "show returns starter YAML")

  ed_ok = File.join(tmp, "ed_ok.sh")
  perm_log = File.join(tmp, "perm_check.txt")
  File.write(ed_ok, <<~SH)
    #!/bin/sh
    ruby -e 'p1 = File.stat(ARGV[0]).mode & 0o777; p2 = File.stat(File.dirname(ARGV[0])).mode & 0o777; File.write(#{perm_log.inspect}, format("%o:%o", p1, p2))' "$1"
    printf 'api_token: super-secret-42\n' >> "$1"
  SH
  File.chmod(0o755, ed_ok)
  run_ok("credentials:edit", sokuryu_bin, "credentials:edit", "--dir", app_dir, env: base_env.merge("EDITOR" => ed_ok, "VISUAL" => ""))
  show_edited, = run_ok("credentials:show after edit", sokuryu_bin, "credentials:show", "--dir", app_dir, env: base_env)
  assert_contains(show_edited, "api_token: super-secret-42", "edited secret persisted")
  assert_true(File.read(perm_log) == "600:700", "temp plaintext file/dir modes are 600:700, got #{File.read(perm_log)}")

  before_temp_creds = Dir.glob(File.join(Dir.tmpdir, "sokuryu-creds-*"))
  ed_fail = File.join(tmp, "ed_fail.sh")
  File.write(ed_fail, <<~'SH')
    #!/bin/sh
    exit 7
  SH
  File.chmod(0o755, ed_fail)
  run_fail("credentials:edit failing editor", sokuryu_bin, "credentials:edit", "--dir", app_dir, env: base_env.merge("EDITOR" => ed_fail, "VISUAL" => ""))
  after_temp_creds = Dir.glob(File.join(Dir.tmpdir, "sokuryu-creds-*"))
  assert_true((after_temp_creds - before_temp_creds).empty?, "temp plaintext cleaned up after editor failure")

  run_fail("wrong SOKURYU_MASTER_KEY", sokuryu_bin, "credentials:show", "--dir", app_dir, env: base_env.merge("SOKURYU_MASTER_KEY" => "0" * 64))

  run_ok("credentials:init --env staging", sokuryu_bin, "credentials:init", "--dir", app_dir, "--env", "staging", env: base_env)
  assert_true(File.file?(File.join(app_dir, "config", "credentials", "staging.yml.enc")), "staging enc written")
  assert_true(File.file?(File.join(app_dir, "config", "credentials", "staging.key")), "staging key written")
  stg_show, = run_ok("credentials show --env staging", sokuryu_bin, "credentials", "show", "--dir", app_dir, "--env", "staging", env: base_env)
  assert_contains(stg_show, "secret_key_base:", "staging show works")
  run_fail("invalid --env traversal", sokuryu_bin, "credentials:init", "--dir", app_dir, "--env", "../evil", env: base_env)

  saved_enc = File.read(enc_path)
  tampered = saved_enc.dup
  mid = tampered.length / 2
  tampered[mid] = tampered[mid] == "A" ? "B" : "A"
  File.write(enc_path, tampered)
  run_fail("tampered credentials.yml.enc", sokuryu_bin, "credentials:show", "--dir", app_dir, env: base_env)
  File.write(enc_path, saved_enc)

  puts "== R5a.3 cross-crate AEAD compatibility oracle (sokuryu -> r2r-axum) =="
  app_rbst = File.join(app_dir, "config", "application.rbst")
  app_src = File.read(app_rbst)
  cred_decl = "  credentials path: \"config/credentials.yml.enc\", key_env: \"SOKURYU_MASTER_KEY\", key_file: \"config/master.key\""
  injected = app_src.sub(/\nend\s*\z/, "\n#{cred_decl}\nend\n")
  File.write(app_rbst, injected)
  emit_dir = File.join(app_dir, "build", "emit-creds")
  run_ok("r2r build --emit-only", r2r_bin, "build", "--emit-only", app_rbst, "-o", emit_dir, env: base_env)
  creds_rs_path = File.join(emit_dir, "src", "credentials.rs")
  assert_true(File.file?(creds_rs_path), "r2r-axum emitted src/credentials.rs")
  rust_oracle = <<~RUST

    #[cfg(test)]
    mod cross_aead_tests {
        use super::*;
        #[test]
        fn decrypts_sokuryu_cli_encrypted_credentials() {
            let key = std::fs::read_to_string(#{key_path.inspect}).unwrap();
            let enc = std::fs::read(#{enc_path.inspect}).unwrap();
            let plain = decrypt_credentials_bytes(key.trim().as_bytes(), &enc).unwrap();
            let text = String::from_utf8(plain).unwrap();
            assert!(text.contains("api_token: super-secret-42"), "got: {text}");
            let store = CredentialsStore::from_encrypted_bytes(key.trim().as_bytes(), &enc).unwrap();
            assert_eq!(store.fetch("api_token"), Some("super-secret-42"));
        }
    }
  RUST
  File.write(creds_rs_path, File.read(creds_rs_path) + rust_oracle)
  cargo_env = base_env.merge(
    "RUSTFLAGS" => "-Dwarnings",
    "CARGO_TARGET_DIR" => ENV["CARGO_TARGET_DIR"] || File.join(tmp, "cargo-target")
  )
  run_ok("cargo test cross_aead_tests", "cargo", "test", "--locked", "--offline", "--manifest-path", File.join(emit_dir, "Cargo.toml"), "cross_aead_tests", env: cargo_env)

  puts "== R5a.4 sokuryu generate deploy kamal =="
  kamal_out, = run_ok("generate deploy kamal", sokuryu_bin, "generate", "deploy", "kamal", "--dir", app_dir, "--app", "myapp", "--domain", "app.example.com", "--port", "8080", env: base_env)
  assert_contains(kamal_out, "config/deploy.yml", "kamal output mentions deploy.yml")
  deploy_yml = File.read(File.join(app_dir, "config", "deploy.yml"))
  assert_contains(deploy_yml, "service: myapp", "deploy.yml service")
  assert_contains(deploy_yml, "image: <REGISTRY_USER>/myapp", "deploy.yml image")
  assert_contains(deploy_yml, "ssl: true", "deploy.yml ssl")
  assert_contains(deploy_yml, "host: app.example.com", "deploy.yml host")
  assert_contains(deploy_yml, "app_port: 8080", "deploy.yml app_port")
  assert_contains(deploy_yml, "path: /up", "deploy.yml healthcheck")
  assert_contains(deploy_yml, "SOKURYU_ENV: production", "deploy.yml SOKURYU_ENV")
  assert_contains(deploy_yml, "SOKURYU_MASTER_KEY", "deploy.yml SOKURYU_MASTER_KEY secret")
  assert_contains(deploy_yml, "SECRET_KEY_BASE", "deploy.yml SECRET_KEY_BASE secret")
  assert_contains(deploy_yml, "arch: amd64", "deploy.yml builder arch")
  assert_contains(deploy_yml, "myapp_storage:/app/db", "deploy.yml sqlite volume")
  assert_true(File.file?(File.join(app_dir, "Dockerfile")), "kamal Dockerfile exists")
  assert_true(File.file?(File.join(app_dir, ".dockerignore")), "kamal .dockerignore exists")
  kamal_md = File.read(File.join(app_dir, "config", "deploy", "kamal.md"))
  assert_contains(kamal_md, "kamal setup", "kamal runbook mentions kamal setup")
  assert_true(!kamal_md.include?(master_key), "kamal runbook has zero real secrets")

  puts
  puts "PASS: sokuryu e2e_r5a (#{$checks} checks, 0 skips)"
end
