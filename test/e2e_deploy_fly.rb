#!/usr/bin/env ruby
# frozen_string_literal: true
# Live E2E for Track B: sokuryu generate deploy fly (Fly.io, Squarespace DNS, MCP).
# Usage: ruby sokuryu/test/e2e_deploy_fly.rb <sokuryu_bin> <r2r_bin>

require "json"
require "open3"
require "timeout"
require "tmpdir"

$checks = 0

def fail_test(message)
  warn "FAIL: #{message}"
  exit 1
end

def assert_true(condition, label)
  fail_test(label) unless condition
  $checks += 1
end

def assert_contains(text, needle, label)
  assert_true(text.to_s.include?(needle), "#{label}: missing #{needle.inspect}")
end

def run_ok(label, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  unless status.success?
    fail_test("#{label} failed (#{status.exitstatus})\nCMD: #{cmd.join(' ')}\nSTDOUT:\n#{out}\nSTDERR:\n#{err}")
  end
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

# Minimal TOML section reader: enough to assert deterministic keys without a gem.
def toml_pairs(text)
  pairs = {}
  section = ""
  text.each_line do |raw|
    line = raw.strip
    next if line.empty? || line.start_with?("#")
    if line.start_with?("[") && line.end_with?("]")
      section = line
    elsif line.include?("=")
      key, value = line.split("=", 2)
      key = key.strip
      pairs[section.empty? ? key : "#{section}.#{key}"] = value.to_s.strip
    end
  end
  pairs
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
      fail_test("MCP closed stdout while waiting for #{method}") if line.nil?
      begin
        parsed = JSON.parse(line)
      rescue JSON::ParserError
        next
      end
      return parsed if parsed["id"] == id
    end
  rescue Timeout::Error
    fail_test("MCP #{method} timed out")
  end

  private

  def send_message(message)
    @stdin.puts(JSON.generate(message))
    @stdin.flush
  end
end

def with_mcp(bin, dir)
  env = { "SOKURYU_AUTH_SECRET" => "sokuryu-e2e-deploy-fly-secret-" + ("a" * 32) }
  Open3.popen3(env, bin, "mcp", chdir: dir) do |stdin, stdout, stderr, wait|
    begin
      yield McpStdio.new(stdin, stdout, stderr)
    ensure
      [stdin, stdout, stderr].each { |io| io.close unless io.closed? }
      if wait.alive?
        begin
          Process.kill("TERM", wait.pid)
        rescue Errno::ESRCH
          nil
        end
        wait.join(5)
      end
    end
  end
end

sokuryu_bin = File.expand_path(ARGV[0].to_s)
r2r_bin = File.expand_path(ARGV[1].to_s)
fail_test("usage: ruby sokuryu/test/e2e_deploy_fly.rb <sokuryu_bin> <r2r_bin>") if ARGV.length < 2
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")
base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-deploy-") do |tmp|
  puts "== B1. sqlite app generates a Fly deployment =="
  run_ok("new sqlite app", sokuryu_bin, "new", "demo_app", "--dir", tmp, env: base_env)
  app_dir = File.join(tmp, "demo_app")
  run_ok("deploy sqlite", sokuryu_bin, "generate", "deploy", "fly", "--dir", app_dir, env: base_env)
  fly_path = File.join(app_dir, "fly.toml")
  docker_path = File.join(app_dir, "Dockerfile")
  ignore_path = File.join(app_dir, ".dockerignore")
  runbook_path = File.join(app_dir, "config", "deploy", "fly.md")
  [fly_path, docker_path, ignore_path, runbook_path].each { |path| assert_true(File.file?(path), "generated #{path}") }
  pairs = toml_pairs(File.read(fly_path))
  assert_true(pairs["app"] == "\"demo-app\"", "fly app slug inferred from application name")
  assert_true(pairs["primary_region"] == "\"iad\"", "default region iad")
  assert_true(pairs["[env].DATABASE_PATH"] == "\"/data/demo-app.sqlite3\"", "sqlite DATABASE_PATH")
  assert_true(pairs["[http_service].internal_port"] == "8080", "internal port 8080")
  assert_true(pairs["[http_service].force_https"] == "true", "force_https")
  assert_true(pairs["[http_service].min_machines_running"] == "1", "sqlite keeps one machine")
  assert_true(pairs["[[http_service.checks]].path"] == "\"/up\"", "health check /up")
  assert_true(pairs["[mounts].source"] == "\"demo_app_data\"", "volume mounted for sqlite")
  assert_true(pairs["[mounts].destination"] == "\"/data\"", "volume destination /data")
  assert_true(pairs["[[vm]].memory"] == "\"256mb\"", "vm memory 256mb")
  docker = File.read(docker_path)
  assert_contains(docker, "FROM rust:1.85-slim-bookworm AS builder", "builder stage")
  assert_contains(docker, "FROM debian:bookworm-slim", "runtime stage")
  assert_contains(docker, "useradd --system --uid 10001", "non-root user id")
  assert_contains(docker, "USER sokuryu", "runs as sokuryu")
  assert_contains(docker, "HEALTHCHECK", "docker healthcheck")
  assert_contains(docker, "ENTRYPOINT [\"/usr/local/bin/demo-app\"]", "entrypoint")
  ignore = File.read(ignore_path)
  %w[target/ build/ .git/ config/master.key .env node_modules/].each do |needle|
    assert_contains(ignore, needle, "dockerignore excludes")
  end
  runbook = File.read(runbook_path)
  assert_contains(runbook, "fly volumes create demo_app_data", "runbook creates the volume")
  assert_contains(runbook, "fly secrets set SECRET_KEY_BASE", "runbook sets SECRET_KEY_BASE")
  assert_contains(runbook, "fly deploy", "runbook deploys")
  assert_contains(runbook, "```sh\n", "runbook uses standard markdown code fences")
  assert_true(!runbook.include?("`~"), "runbook has no broken fences")
  assert_true(!runbook.include?("config/master.key"), "runbook never prints key material")

  puts "== B2. custom domain + Squarespace DNS manifest =="
  run_ok("deploy squarespace", sokuryu_bin, "generate", "deploy", "fly", "--dir", app_dir,
         "--domain", "www.demo-app.example", "--dns", "squarespace", env: base_env)
  dns_path = File.join(app_dir, "config", "deploy", "squarespace_dns.json")
  assert_true(File.file?(dns_path), "squarespace json written")
  dns = JSON.parse(File.read(dns_path))
  assert_true(dns["provider"] == "squarespace", "dns provider")
  assert_true(dns["domain"] == "www.demo-app.example", "dns domain")
  records = dns.fetch("records")
  types = records.map { |record| record["type"] }
  assert_true(types.sort == %w[A AAAA CNAME], "A/AAAA/CNAME records")
  assert_true(records.map { |r| r["value"] }.include?("<FLY_IPV4>"), "ipv4 placeholder")
  assert_true(records.map { |r| r["value"] }.include?("<FLY_IPV6>"), "ipv6 placeholder")
  acme = records.find { |record| record["type"] == "CNAME" }
  assert_true(acme["value"] == "<FLY_ACME_TARGET>", "acme placeholder")
  assert_true(acme["fqdn"] == "_acme-challenge.www.demo-app.example", "acme fqdn")
  assert_true(!File.read(dns_path).downcase.include?("token"), "dns manifest has no credentials")
  runbook = File.read(runbook_path)
  assert_contains(runbook, "fly certs create www.demo-app.example", "runbook creates the certificate")
  assert_contains(runbook, "Squarespace Domains", "runbook has Squarespace steps")

  puts "== B3. overrides and idempotent re-run =="
  args = [sokuryu_bin, "generate", "deploy", "fly", "--dir", app_dir,
          "--app", "custom-app", "--region", "dfw", "--port", "3000"]
  run_ok("deploy overrides", *args, env: base_env)
  pairs = toml_pairs(File.read(fly_path))
  assert_true(pairs["app"] == "\"custom-app\"", "app override")
  assert_true(pairs["primary_region"] == "\"dfw\"", "region override")
  assert_true(pairs["[http_service].internal_port"] == "3000", "port override")
  tracked = [fly_path, docker_path, ignore_path, runbook_path, dns_path]
  before = tracked.map { |path| File.read(path) }
  run_ok("deploy rerun", *args, env: base_env)
  after = tracked.map { |path| File.read(path) }
  assert_true(before == after, "rerun is idempotent")

  puts "== B4. mysql and postgres skip the volume =="
  %w[mysql postgres].each do |backend|
    name = "#{backend}_app"
    run_ok("new #{backend}", sokuryu_bin, "new", name, "--dir", tmp, "--db", backend, env: base_env)
    dir = File.join(tmp, name)
    run_ok("deploy #{backend}", sokuryu_bin, "generate", "deploy", "fly", "--dir", dir, env: base_env)
    pairs = toml_pairs(File.read(File.join(dir, "fly.toml")))
    assert_true(pairs["[mounts].source"].nil?, "#{backend} mounts no volume")
    assert_true(pairs["[http_service].min_machines_running"] == "0", "#{backend} can scale to zero")
    assert_true(!pairs.key?("[env].DATABASE_PATH"), "#{backend} has no sqlite path")
    want_port = backend == "mysql" ? ":3306/" : ":5432/"
    md = File.read(File.join(dir, "config", "deploy", "fly.md"))
    assert_contains(md, "fly secrets set DATABASE_URL=\"#{backend}://", "#{backend} runbook sets DATABASE_URL")
    assert_contains(md, want_port, "#{backend} runbook uses default port")
  end

  puts "== B5. invalid options fail closed =="
  out, err = run_fail("deploy heroku", sokuryu_bin, "generate", "deploy", "heroku", "--dir", app_dir, env: base_env)
  assert_contains("#{out}#{err}", "fly", "provider error lists fly")
  out, err = run_fail("deploy bad region", sokuryu_bin, "generate", "deploy", "fly", "--dir", app_dir, "--region", "us", env: base_env)
  assert_contains("#{out}#{err}", "three lowercase", "region error explains the rule")
  out, err = run_fail("deploy bad domain", sokuryu_bin, "generate", "deploy", "fly", "--dir", app_dir, "--domain", "https://x.test", env: base_env)
  assert_contains("#{out}#{err}", "domain", "domain error names the field")
  run_fail("deploy numeric domain", sokuryu_bin, "generate", "deploy", "fly", "--dir", app_dir, "--domain", "1.2.3.4", env: base_env)
  run_fail("deploy newline smuggling", sokuryu_bin, "generate", "deploy", "fly", "--dir", app_dir, "--app", "good-app\nregion=sjc", env: base_env)
  run_fail("deploy flag on non-deploy", sokuryu_bin, "generate", "model", "Widget", "name:string", "--dir", app_dir, "--region", "iad", env: base_env)

  puts "== B6. live MCP generate_deploy call =="
  app_dir = File.join(tmp, "postgres_app")
  with_mcp(sokuryu_bin, app_dir) do |client|
    client.request("initialize", {
      "protocolVersion" => "2024-11-05",
      "capabilities" => {},
      "clientInfo" => { "name" => "sokuryu-e2e-deploy", "version" => "0" }
    })
    client.notify("notifications/initialized")
    response = client.request("tools/call", {
      "name" => "generate_deploy",
      "arguments" => { "dir" => ".", "provider" => "fly", "options" => "--region iad" }
    })
    assert_true(response["error"].nil?, "mcp call has no JSON-RPC error")
    result = response.fetch("result")
    assert_true(result["isError"] != true, "mcp call did not report isError")
    text = result.fetch("content").map { |entry| entry["text"] }.compact.first
    assert_contains(text, "fly.toml", "mcp result lists fly.toml")
    assert_contains(text, "postgres-app", "mcp result names the app")
  end
  assert_true(File.file?(File.join(app_dir, "fly.toml")), "mcp wrote fly.toml")

  puts
  puts "PASS: sokuryu e2e_deploy_fly (#{$checks} checks, 0 skips)"
end
