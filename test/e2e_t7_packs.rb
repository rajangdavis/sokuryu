#!/usr/bin/env ruby
# frozen_string_literal: true

# Offline end-to-end acceptance test for Sokuryu Wave T7A:
# - Declarative pack, service, interactor, and organizer generators + idempotency
# - Synced sokuryu-packs skill verification
# - Multi-pack r2r check, r2r inspect --catalog, r2r emit, and locked offline
#   cargo check -Dwarnings with mounted pack routes and CheckoutFlow.call
# - Compile-time negative refusal proofs: PACK_CYCLE, PACK_PRIVATE_SYMBOL,
#   PACK_DEP_MISSING, PACK_TABLE_WRITE_DENIED (HTTP) + MCP pack parity proof.
#
# Usage: ruby sokuryu/test/e2e_t7_packs.rb <sokuryu_bin> <r2r_bin>

require "fileutils"
require "open3"
require "tmpdir"

USAGE = "usage: ruby sokuryu/test/e2e_t7_packs.rb <sokuryu_bin> <r2r_bin>"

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
  assert_true(text.to_s.include?(needle), "#{label}: missing #{needle.inspect}\nGOT:\n#{text}")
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

def run_fail_with(label, expected_code, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  combined = "#{out}\n#{err}"
  assert_true(!status.success?, "#{label} must fail with #{expected_code}, but succeeded\n#{combined}")
  assert_contains(combined, expected_code, "#{label} reports #{expected_code}")
end

abort USAGE unless ARGV.length == 2
sokuryu_bin = File.expand_path(ARGV[0])
r2r_bin = File.expand_path(ARGV[1])
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")

base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-t7-") do |tmp|
  puts "== T7 1. scaffold + pack/service/interactor/organizer generators + idempotency =="
  run_ok("sokuryu new t7_shop", sokuryu_bin, "new", "t7_shop", "--dir", tmp, env: base_env)
  app_dir = File.join(tmp, "t7_shop")
  app_rbst = File.join(app_dir, "config", "application.rbst")
  assert_file(app_rbst, "config/application.rbst")

  gen_cmds = [
    ["pack", "accounts", "owns_tables:accounts"],
    ["pack", "billing", "depends_on:accounts", "owns_tables:invoices"],
    ["service", "LookupAccount", "pack:accounts", "account_id:i64", "export:true"],
    ["service", "CreateInvoice", "pack:billing", "account_id:i64", "amount_cents:i64", "export:true"],
    ["interactor", "ChargeCard", "pack:billing", "invoice_id:string", "amount_cents:i64"],
    [
      "organizer", "CheckoutFlow", "pack:billing",
      "steps:CreateInvoice,ChargeCard", "account_id:i64", "amount_cents:i64",
      "transactional:true", "export:true"
    ],
  ]

  gen_cmds.each do |args|
    run_ok("sokuryu generate #{args.join(' ')}", sokuryu_bin, "generate", *args, "--dir", app_dir, env: base_env)
  end

  # Re-running every generator must be idempotent (no duplicate use_dsl, mount, or exports).
  gen_cmds.each do |args|
    run_ok("idempotent sokuryu generate #{args.join(' ')}", sokuryu_bin, "generate", *args, "--dir", app_dir, env: base_env)
  end

  accounts_pack = File.join(app_dir, "packs", "accounts", "pack.rbst")
  billing_pack = File.join(app_dir, "packs", "billing", "pack.rbst")
  lookup_svc = File.join(app_dir, "packs", "accounts", "services", "lookup_account.rbst")
  create_svc = File.join(app_dir, "packs", "billing", "services", "create_invoice.rbst")
  charge_svc = File.join(app_dir, "packs", "billing", "services", "charge_card.rbst")
  checkout_org = File.join(app_dir, "packs", "billing", "services", "checkout_flow.rbst")

  [accounts_pack, billing_pack, lookup_svc, create_svc, charge_svc, checkout_org].each { |p| assert_file(p) }
  %w[models services controllers views].each do |sub|
    assert_true(Dir.exist?(File.join(app_dir, "packs", "billing", sub)), "packs/billing/#{sub} dir exists")
  end

  app_src = File.read(app_rbst)
  assert_eq(app_src.scan('use_dsl "packs/accounts/pack.rbst"').length, 1, "accounts pack use_dsl once")
  assert_eq(app_src.scan('use_dsl "packs/billing/pack.rbst"').length, 1, "billing pack use_dsl once")
  assert_eq(app_src.scan('use_dsl "packs/billing/services/checkout_flow.rbst"').length, 1, "checkout_flow use_dsl once")
  assert_eq(app_src.scan('mount :accounts, at: "/accounts"').length, 1, "mount :accounts once")
  assert_eq(app_src.scan('mount :billing, at: "/billing"').length, 1, "mount :billing once")

  accounts_src = File.read(accounts_pack)
  assert_contains(accounts_src, "owns_tables [:accounts]", "accounts owns_tables")
  assert_contains(accounts_src, "exports [:LookupAccount]", "accounts exports LookupAccount")

  billing_src = File.read(billing_pack)
  assert_contains(billing_src, "owns_tables [:invoices]", "billing owns_tables")
  assert_contains(billing_src, "depends_on [:accounts]", "billing depends_on accounts")
  assert_contains(billing_src, "exports [:CreateInvoice, :CheckoutFlow]", "billing exports CreateInvoice and CheckoutFlow")
  assert_true(!billing_src.include?("ChargeCard"), "private interactor ChargeCard is not exported")
  assert_eq(billing_src.scan("CreateInvoice").length, 1, "CreateInvoice exported once")
  assert_eq(billing_src.scan("CheckoutFlow").length, 1, "CheckoutFlow exported once")
  assert_eq(billing_src.scan(/^\s*exports\s+\[/).length, 1, "billing has a single exports directive")

  # Standalone service (no pack:) lands under app/services/ and wires use_dsl once.
  run_ok("standalone service PingCheck", sokuryu_bin, "generate", "service", "PingCheck", "--dir", app_dir, env: base_env)
  ping_svc = File.join(app_dir, "app", "services", "ping_check.rbst")
  assert_file(ping_svc, "app/services/ping_check.rbst")
  assert_contains(File.read(ping_svc), "service :PingCheck do", "standalone PingCheck declaration")
  assert_eq(File.read(app_rbst).scan('use_dsl "app/services/ping_check.rbst"').length, 1, "standalone PingCheck use_dsl once")

  # Negative path: organizer without steps must fail cleanly.
  run_fail_with("organizer EmptyFlow without steps", "requires at least one step", sokuryu_bin, "generate", "organizer", "EmptyFlow", "pack:billing", "--dir", app_dir, env: base_env)

  File.write(accounts_pack, File.read(accounts_pack).lines.reject { |l| l.lstrip.start_with?("exports ") }.join)
  run_ok("insert missing exports inside non-traces pack", sokuryu_bin, "generate", "service", "LookupAccount", "pack:accounts", "account_id:i64", "export:true", "--dir", app_dir, env: base_env)
  accounts_remerged = File.read(accounts_pack)
  assert_contains(accounts_remerged, "exports [:LookupAccount]", "re-inserted exports in accounts pack")
  assert_true(accounts_remerged.index("pack :accounts do") < accounts_remerged.index("exports [:LookupAccount]"), "exports inserted inside pack :accounts block")

  puts "== T7 2. r2r check + r2r inspect --catalog + sokuryu routes =="
  run_ok("r2r check generated multi-pack app", r2r_bin, "check", app_rbst, env: base_env)

  catalog_out, = run_ok("r2r inspect --catalog", r2r_bin, "inspect", "--catalog", app_rbst, env: base_env)
  %w[accounts billing LookupAccount CreateInvoice ChargeCard CheckoutFlow].each do |sym|
    assert_contains(catalog_out, sym, "catalog lists #{sym}")
  end

  routes_out, = run_ok("sokuryu routes", sokuryu_bin, "routes", "--dir", app_dir, env: base_env)
  assert_contains(routes_out, "/billing/health", "sokuryu routes resolves mounted /billing/health")
  assert_contains(routes_out, "/accounts/health", "sokuryu routes resolves mounted /accounts/health")

  puts "== T7 3. route calling CheckoutFlow.call + r2r emit + cargo check --locked --offline -Dwarnings =="
  checkout_route = <<~RUBY
      post "/checkout" do
        CheckoutFlow.call(account_id: 7, amount_cents: 1500)
      end
  RUBY
  last_end = app_src.rindex(/^end\s*$/)
  fail_test("missing closing end in config/application.rbst") if last_end.nil?
  File.write(app_rbst, app_src[0...last_end] + checkout_route + app_src[last_end..])

  run_ok("r2r check app with CheckoutFlow.call route", r2r_bin, "check", app_rbst, env: base_env)

  emit_dir = File.join(app_dir, "build", "t7-emit")
  run_ok("r2r build --emit-only t7", r2r_bin, "build", "--emit-only", app_rbst, "-o", emit_dir, env: base_env)

  %w[Cargo.toml Cargo.lock src/main.rs src/routes.rs src/services.rs].each do |rel|
    assert_file(File.join(emit_dir, rel), "emitted #{rel}")
  end

  services_rs = File.read(File.join(emit_dir, "src", "services.rs"))
  routes_rs = File.read(File.join(emit_dir, "src", "routes.rs"))
  assert_contains(services_rs, "pub async fn lookup_account", "emitted lookup_account service")
  assert_contains(services_rs, "pub async fn create_invoice", "emitted create_invoice service")
  assert_contains(services_rs, "pub async fn charge_card", "emitted charge_card interactor")
  assert_contains(services_rs, "pub async fn checkout_flow", "emitted checkout_flow organizer")
  assert_contains(services_rs, "Transactional organizer boundary", "transactional organizer emitted")
  assert_contains(routes_rs, "/billing/health", "mounted /billing/health route emitted")
  assert_contains(routes_rs, "crate::services::checkout_flow", "CheckoutFlow.call lowered in routes.rs")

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

  puts "== T7 4. sokuryu skills verify + sokuryu-packs skill sync =="
  skills_proj = File.join(tmp, "skills-t7")
  FileUtils.mkdir_p(skills_proj)
  run_ok("install skills", sokuryu_bin, "skills", "install", "--agent", "opencode", "--project", "--dir", skills_proj, env: base_env)
  run_ok("verify skills", sokuryu_bin, "skills", "verify", "--agent", "opencode", "--project", "--dir", skills_proj, env: base_env)
  installed_pack_skill = File.read(File.join(skills_proj, ".opencode", "skills", "sokuryu-packs", "SKILL.md"))
  repo_pack_skill = File.read(File.expand_path("../skills/sokuryu-packs/SKILL.md", __dir__))
  assert_eq(installed_pack_skill, repo_pack_skill, "embedded sokuryu-packs skill matches repo SKILL.md")
  %w[owns_tables depends_on exports organizer call_service PACK_TABLE_WRITE_DENIED calls_service].each do |kw|
    assert_contains(installed_pack_skill, kw, "sokuryu-packs skill documents #{kw}")
  end

  puts "== T7 5. compile-time negative refusal proofs (HTTP) =="
  neg_dir = File.join(tmp, "neg")
  FileUtils.mkdir_p(neg_dir)

  cycle_rbst = File.join(neg_dir, "cycle.rbst")
  File.write(cycle_rbst, <<~RUBY)
    application "neg_cycle" do
      pack :accounts do
        depends_on [:billing]
      end
      pack :billing do
        depends_on [:accounts]
      end
    end
  RUBY
  run_fail_with("HTTP PACK_CYCLE", "PACK_CYCLE", r2r_bin, "check", cycle_rbst, env: base_env)

  private_rbst = File.join(neg_dir, "private_sym.rbst")
  File.write(private_rbst, <<~RUBY)
    application "neg_private" do
      pack :accounts do
        service :InternalAudit do
          output :string
          call do
            "secret"
          end
        end
      end
      pack :billing do
        depends_on [:accounts]
        service :StealAudit do
          output :string
          call do
            call_service :InternalAudit
          end
        end
      end
    end
  RUBY
  run_fail_with("HTTP PACK_PRIVATE_SYMBOL", "PACK_PRIVATE_SYMBOL", r2r_bin, "check", private_rbst, env: base_env)

  dep_missing_rbst = File.join(neg_dir, "dep_missing.rbst")
  File.write(dep_missing_rbst, <<~RUBY)
    application "neg_dep_missing" do
      pack :accounts do
        exports [:LookupAccount]
        service :LookupAccount do
          output :string
          call do
            "ok"
          end
        end
      end
      pack :billing do
        service :UnwiredCall do
          output :string
          call do
            call_service :LookupAccount
          end
        end
      end
    end
  RUBY
  run_fail_with("HTTP PACK_DEP_MISSING", "PACK_DEP_MISSING", r2r_bin, "check", dep_missing_rbst, env: base_env)

  table_write_rbst = File.join(neg_dir, "table_write.rbst")
  File.write(table_write_rbst, <<~RUBY)
    application "neg_table_write" do
      database :sqlite, ":memory:"
      table :accounts do
        column :id, :i64, primary_key: true
        column :name, :string
      end
      pack :accounts do
        owns_tables [:accounts]
        exports [:Account]
        model :Account, table: :accounts
      end
      pack :billing do
        depends_on [:accounts]
        post "/mutate" do
          Account.create(name: "hacked")
        end
      end
    end
  RUBY
  run_fail_with("HTTP PACK_TABLE_WRITE_DENIED", "PACK_TABLE_WRITE_DENIED", r2r_bin, "check", table_write_rbst, env: base_env)

  puts "== T7 6. MCP pack parity proof (valid multi-pack + PACK_TABLE_WRITE_DENIED) =="
  mcp_ok_rbst = File.join(neg_dir, "mcp_valid.rbst")
  File.write(mcp_ok_rbst, <<~RUBY)
    mcp "billing_mcp" do
      auth do
        scope :billing_write, bit: 0
      end
      pack :accounts do
        owns_tables [:accounts]
        exports [:VerifyAccount]
      end
      pack :billing do
        owns_tables [:invoices]
        depends_on [:accounts]
        exports [:charge_invoice]
        tool :charge_invoice, description: "Charge invoice", writes_tables: [:invoices], calls_service: :VerifyAccount do
          "charged"
        end
      end
    end
  RUBY
  run_ok("r2r check valid multi-pack MCP", r2r_bin, "check", mcp_ok_rbst, env: base_env)

  mcp_bad_rbst = File.join(neg_dir, "mcp_write_denied.rbst")
  File.write(mcp_bad_rbst, <<~RUBY)
    mcp "billing_mcp_bad" do
      pack :accounts do
        owns_tables [:accounts]
        exports [:accounts]
      end
      pack :billing do
        owns_tables [:invoices]
        depends_on [:accounts]
        tool :hijack_account, description: "Cross-pack table write", writes_tables: [:accounts] do
          "nope"
        end
      end
    end
  RUBY
  run_fail_with("MCP PACK_TABLE_WRITE_DENIED", "PACK_TABLE_WRITE_DENIED", r2r_bin, "check", mcp_bad_rbst, env: base_env)

  puts
  puts "PASS: sokuryu e2e_t7_packs (#{$checks} checks, 0 skips)"
end
