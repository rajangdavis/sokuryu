#!/usr/bin/env ruby
# frozen_string_literal: true

# Live end-to-end acceptance test for Wave T7B-2:
# - collector generator + dogfooded /sokuryu/traces Pack idempotency and locked build
# - standalone r2r-otel-collector OTLP/HTTP ingest into SQLite WAL + zero-JS UI
# - sokuryu mcp query_traces + capture_trace_regression deterministic replay seed
# - synced embedded sokuryu-app / sokuryu-packs / sokuryu-verify skills
#
# Usage: ruby sokuryu/test/e2e_t7b_otel.rb <sokuryu_bin> <r2r_bin> <collector_bin>

require "fileutils"
require "json"
require "net/http"
require "open3"
require "socket"
require "timeout"
require "tmpdir"
require "zlib"

USAGE = "usage: ruby sokuryu/test/e2e_t7b_otel.rb <sokuryu_bin> <r2r_bin> <collector_bin>"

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

def free_port
  server = TCPServer.new("127.0.0.1", 0)
  port = server.addr[1]
  server.close
  port
end

def http_get(port, path)
  Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: 10) do |http|
    http.request(Net::HTTP::Get.new(path))
  end
end

def http_post_json(port, path, payload) = http_post_bytes(port, path, "application/json", JSON.generate(payload))
def http_post_bytes(port, path, ctype, body)
  Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: 10) do |http|
    req = Net::HTTP::Post.new(path); req["Content-Type"] = ctype; req.body = body; http.request(req)
  end
end
def pb_varint(num)
  n = num & 0xFFFF_FFFF_FFFF_FFFF; out = +""
  loop { b = n & 0x7F; n >>= 7; out << (n > 0 ? (b | 0x80) : b).chr(Encoding::ASCII_8BIT); break if n == 0 }
  out
end
def pb_tag(f, w) = pb_varint((f << 3) | w)
def pb_bytes(f, raw) = pb_tag(f, 2) + pb_varint(raw.bytesize) + raw.b
def pb_kv(k, v)
  any = v.is_a?(String) ? pb_bytes(1, v) : v.is_a?(Integer) ? pb_tag(3, 0) + pb_varint(v) : pb_tag(2, 0) + pb_varint(v ? 1 : 0)
  pb_bytes(1, k) + pb_bytes(2, any)
end
def otlp_proto_req(svc, tid, sid, name, kind:, start_ns:, end_ns:, status_code:, status_msg: nil, attrs: {})
  sp = pb_bytes(1, [tid].pack("H*")) + pb_bytes(2, [sid].pack("H*")) + pb_bytes(5, name) + pb_tag(6, 0) + pb_varint(kind) + pb_tag(7, 1) + [start_ns].pack("Q<") + pb_tag(8, 1) + [end_ns].pack("Q<")
  attrs.each { |k, v| sp += pb_bytes(9, pb_kv(k, v)) }
  sp += pb_bytes(15, (status_msg ? pb_bytes(2, status_msg) : "".b) + pb_tag(3, 0) + pb_varint(status_code))
  pb_bytes(1, pb_bytes(1, pb_bytes(1, pb_kv("service.name", svc))) + pb_bytes(2, pb_bytes(2, sp)))
end
def r2r1_frame(payload, flags: 0x01)
  head = "R2R1".b + [1, flags].pack("CC") + pb_varint(payload.bytesize) + payload.b
  head + [Zlib.crc32(head)].pack("N")
end

def wait_health(port, wait_thr, stderr_io)
  deadline = Time.now + 20
  loop do
    unless wait_thr.alive?
      detail = begin
        stderr_io.read
      rescue StandardError
        ""
      end
      fail_test("collector exited before /health responded\nSTDERR:\n#{detail}")
    end
    begin
      res = http_get(port, "/health")
      return res if res.code == "200"
    rescue Errno::ECONNREFUSED, Errno::ECONNRESET, EOFError, IOError, Net::OpenTimeout, Net::ReadTimeout
      nil
    end
    fail_test("collector /health did not become ready") if Time.now > deadline
    sleep 0.05
  end
end

def stop_process(pid, wait_thr)
  return if pid.nil? || wait_thr.nil?
  (Process.kill("TERM", pid) rescue nil)
  Timeout.timeout(5) { wait_thr.join } rescue ((Process.kill("KILL", pid) rescue nil); wait_thr.join(2))
  wait_thr.join(1) if wait_thr.alive?
end

def mcp_span(trace, span_id, parent, name, kind, start_ns, end_ns, status, message: nil)
  entry = {
    "traceId" => trace,
    "spanId" => span_id,
    "name" => name,
    "kind" => kind,
    "startTimeUnixNano" => start_ns.to_s,
    "endTimeUnixNano" => end_ns.to_s,
    "attributes" => [{ "key" => "e2e.span", "value" => { "stringValue" => name } }],
    "status" => message ? { "code" => status, "message" => message } : { "code" => status },
  }
  entry["parentSpanId"] = parent if parent
  entry
end

def resource_spans(service, spans)
  {
    "resource" => { "attributes" => [{ "key" => "service.name", "value" => { "stringValue" => service } }] },
    "scopeSpans" => [{ "scope" => { "name" => "sokuryu-e2e", "version" => "0.1.0" }, "spans" => spans }],
  }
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
    text.empty? ? "" : " (stderr: #{text[0, 1000]})"
  rescue IO::WaitReadable, EOFError, IOError
    ""
  end
end

def with_mcp(bin, dir, env)
  wait_thread = nil
  Open3.popen3(env, bin, "mcp", chdir: dir) do |stdin, stdout, stderr, wait|
    wait_thread = wait
    begin
      yield McpStdio.new(stdin, stdout, stderr)
    ensure
      [stdin, stdout, stderr].each { |io| (io.close unless io.closed?) rescue IOError }
    end
  end
ensure
  if wait_thread&.alive?
    Process.kill("TERM", wait_thread.pid) rescue Errno::ESRCH
    wait_thread.join(5)
  end
end

def mcp_payload(response, label)
  assert_true(response["error"].nil?, "#{label} returned a JSON-RPC error: #{response['error'].inspect}")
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
    fail_test("#{label} returned non-JSON text: #{e.message}\n#{body}")
  end
end

def mcp_error(response, label)
  assert_true(response["error"].nil?, "#{label} returned a JSON-RPC error: #{response['error'].inspect}")
  result = response["result"]
  assert_true(result.is_a?(Hash), "#{label} returned no result object")
  assert_true(result["isError"] == true, "#{label} should report isError=true")
  true
end

abort USAGE unless ARGV.length == 3

sokuryu_bin = File.expand_path(ARGV[0])
r2r_bin = File.expand_path(ARGV[1])
collector_bin = File.expand_path(ARGV[2])
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")
assert_true(File.executable?(collector_bin), "collector binary exists")

base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-t7b-") do |tmp|
  puts "== T7B 1. collector generator + /sokuryu/traces Pack generator + locked build =="
  run_ok("sokuryu new obs_demo", sokuryu_bin, "new", "obs_demo", "--dir", tmp, env: base_env)
  app_dir = File.join(tmp, "obs_demo")
  app_rbst = File.join(app_dir, "config", "application.rbst")
  pack_path = File.join(app_dir, "packs", "traces", "pack.rbst")
  assert_file(app_rbst, "config/application.rbst")

  run_ok("sokuryu generate telemetry collector", sokuryu_bin, "generate", "telemetry", "collector", "--dir", app_dir, env: base_env)
  assert_file(pack_path, "packs/traces/pack.rbst")
  pack_src = File.read(pack_path)
  app_src = File.read(app_rbst)
  assert_contains(pack_src, "pack :traces do", "traces pack manifest")
  assert_contains(pack_src, "owns_tables [:otel_spans]", "traces pack owns otel_spans")
  assert_contains(app_src, 'use_dsl "packs/traces/pack.rbst"', "traces pack use_dsl")
  assert_contains(app_src, 'mount :traces, at: "/sokuryu/traces"', "traces pack mount")
  assert_contains(app_src, "collector: true", "collector telemetry option")
  migrations = Dir.glob(File.join(app_dir, "db", "migrate", "*_create_otel_spans.sql"))
  assert_eq(migrations.length, 1, "one otel_spans migration")
  ddl = File.read(migrations.first)
  %w[trace_id span_id parent_span_id service_name status_code attributes_json].each do |column|
    assert_contains(ddl, column, "otel_spans migration has #{column}")
  end

  run_ok("idempotent sokuryu generate telemetry collector", sokuryu_bin, "generate", "telemetry", "collector", "--dir", app_dir, env: base_env)
  assert_eq(File.read(app_rbst), app_src, "application.rbst unchanged on rerun")
  assert_eq(File.read(pack_path), pack_src, "pack.rbst unchanged on rerun")
  assert_eq(Dir.glob(File.join(app_dir, "db", "migrate", "*_create_otel_spans.sql")).length, 1, "single migration on rerun")

  run_ok("sokuryu new pack_demo", sokuryu_bin, "new", "pack_demo", "--dir", tmp, env: base_env)
  pack_app = File.join(tmp, "pack_demo")
  run_ok("sokuryu generate pack traces", sokuryu_bin, "generate", "pack", "traces", "--dir", pack_app, env: base_env)
  pack_app_rbst = File.join(pack_app, "config", "application.rbst")
  assert_file(File.join(pack_app, "packs", "traces", "pack.rbst"))
  assert_contains(File.read(pack_app_rbst), 'mount :traces, at: "/sokuryu/traces"', "pack traces generator mounts /sokuryu/traces")
  assert_contains(File.read(pack_app_rbst), "collector: true", "pack traces generator enables collector")

  run_ok("r2r check collector app", r2r_bin, "check", app_rbst, env: base_env)
  run_ok("r2r check pack traces app", r2r_bin, "check", pack_app_rbst, env: base_env)

  # Upgrading an existing plain telemetry :otel line preserves service name on a single line.
  run_ok("sokuryu new upgrade_demo", sokuryu_bin, "new", "upgrade_demo", "--dir", tmp, env: base_env)
  up_app = File.join(tmp, "upgrade_demo")
  up_rbst = File.join(up_app, "config", "application.rbst")
  run_ok("plain telemetry otel", sokuryu_bin, "generate", "telemetry", "otel", "--dir", up_app, env: base_env)
  File.write(up_rbst, File.read(up_rbst).sub('service: "upgrade_demo"', 'service: "custom_svc"'))
  run_ok("upgrade telemetry to collector", sokuryu_bin, "generate", "telemetry", "collector", "--dir", up_app, env: base_env)
  up_src = File.read(up_rbst)
  assert_eq(up_src.scan(/^\s*telemetry :otel/).length, 1, "upgraded app has single telemetry :otel line")
  assert_contains(up_src, 'service: "custom_svc"', "upgrade preserves service name")
  assert_contains(up_src, "collector: true", "upgrade adds collector: true")
  run_ok("r2r check upgraded telemetry app", r2r_bin, "check", up_rbst, env: base_env)

  # `sokuryu generate pack traces owns_tables:custom` must fall through to t7_gen, not the OTel traces preset.
  run_ok("sokuryu new custom_traces", sokuryu_bin, "new", "custom_traces", "--dir", tmp, env: base_env)
  ct_app = File.join(tmp, "custom_traces")
  run_ok("pack traces with custom owns_tables", sokuryu_bin, "generate", "pack", "traces", "owns_tables:custom", "--dir", ct_app, env: base_env)
  ct_pack = File.read(File.join(ct_app, "packs", "traces", "pack.rbst"))
  ct_rbst = File.read(File.join(ct_app, "config", "application.rbst"))
  assert_contains(ct_pack, "owns_tables [:custom]", "custom traces pack uses t7_gen owns_tables")
  assert_true(!ct_pack.include?("otel_spans") && !ct_rbst.include?("collector: true"), "custom traces pack skips OTel preset")

  emit_dir = File.join(app_dir, "build", "t7b-emit")
  run_ok("r2r build --emit-only collector app", r2r_bin, "build", "--emit-only", app_rbst, "-o", emit_dir, env: base_env)
  assert_file(File.join(emit_dir, "src", "otel_collector.rs"), "emitted otel_collector.rs")
  assert_contains(File.read(File.join(emit_dir, "src", "otel_collector.rs")), "COLLECTOR_MOUNT_PREFIX", "emitted collector module")
  cargo_env = base_env.merge(
    "RUSTFLAGS" => "-Dwarnings",
    "CARGO_TARGET_DIR" => ENV["CARGO_TARGET_DIR"] || File.join(tmp, "cargo-target")
  )
  run_ok(
    "cargo check generated collector app --locked --offline -Dwarnings",
    "cargo", "check", "--locked", "--offline", "--manifest-path", File.join(emit_dir, "Cargo.toml"),
    env: cargo_env
  )
  puts "  generator + locked cargo check: ok"

  puts "== T7B 2. standalone collector HTTP + SQLite WAL =="
  error_trace = "4bf92f3577b34da6a3ce929d0e0e4736"
  ok_trace = "00f067aa0ba902b7d5b3b7d2c1e4f6a8"
  root_span = "a0a1a2a3a4a5a6a7"
  sql_span = "b0b1b2b3b4b5b6b7"
  job_span = "c0c1c2c3c4c5c6c7"
  ok_span = "d0d1d2d3d4d5d6d7"

  error_spans = [
    mcp_span(error_trace, root_span, nil, "GET /orders", 2,
             1_700_000_000_000_000_000, 1_700_000_000_500_000_000, 1),
    mcp_span(error_trace, sql_span, root_span, "SELECT orders", 3,
             1_700_000_000_050_000_000, 1_700_000_000_150_000_000, 1),
    mcp_span(error_trace, job_span, root_span, "charge_card", 5,
             1_700_000_000_200_000_000, 1_700_000_001_200_000_000, 2,
             message: "card gateway timeout"),
  ]
  ok_spans = [
    mcp_span(ok_trace, ok_span, nil, "POST /charge", 2,
             1_700_000_002_000_000_000, 1_700_000_002_100_000_000, 1),
  ]
  payload = {
    "resourceSpans" => [
      resource_spans("checkout-web", error_spans),
      resource_spans("billing&ops", ok_spans),
    ],
  }

  collector_db = File.join(tmp, "collector.sqlite3")
  port = free_port
  collector_pid = nil
  collector_wait = nil
  collector_ios = []
  begin
    stdin, stdout, stderr, wait_thr = Open3.popen3(
      {
        "BIND" => "127.0.0.1",
        "PORT" => port.to_s,
        "OTEL_DB_PATH" => collector_db,
        "SOKURYU_OTEL_LOG" => "off",
      },
      collector_bin,
      chdir: tmp
    )
    collector_pid = wait_thr.pid
    collector_wait = wait_thr
    collector_ios = [stdin, stdout, stderr]
    stdin.close

    health = wait_health(port, wait_thr, stderr)
    assert_eq(health.code, "200", "GET /health status")
    assert_eq(health.body, "ok", "GET /health body")

    ingest = http_post_json(port, "/v1/traces", payload)
    assert_eq(ingest.code, "200", "POST /v1/traces status")
    accepted = JSON.parse(ingest.body)["accepted"].to_i
    assert_true(accepted >= 4, "POST /v1/traces accepted all spans (got #{accepted})")

    list_html = http_get(port, "/sokuryu/traces")
    assert_eq(list_html.code, "200", "GET /sokuryu/traces status")
    assert_eq(list_html["cache-control"], "no-store", "traces UI Cache-Control")
    assert_true(!list_html.body.downcase.include?("<script"), "traces UI is zero-JS")
    assert_contains(list_html.body, "checkout-web", "traces UI lists checkout-web")
    assert_contains(list_html.body, "billing&amp;ops", "traces UI escapes service names")
    assert_contains(list_html.body, "GET /orders", "traces UI shows root span")
    assert_contains(list_html.body, error_trace[0, 12], "traces UI shows error trace id")

    all_json = JSON.parse(http_get(port, "/sokuryu/traces.json").body)
    all_ids = all_json["traces"].map { |entry| entry["trace_id"] }
    assert_true(all_ids.include?(error_trace), "traces.json includes error trace")
    assert_true(all_ids.include?(ok_trace), "traces.json includes healthy trace")

    err_html = http_get(port, "/sokuryu/traces?status=error")
    assert_eq(err_html.code, "200", "GET /sokuryu/traces?status=error status")
    assert_contains(err_html.body, "GET /orders", "error filter keeps error trace")
    assert_contains(err_html.body, "ERROR", "error filter renders ERROR status")

    err_json = JSON.parse(http_get(port, "/sokuryu/traces.json?status=error").body)
    err_traces = err_json["traces"]
    err_match = err_traces.find { |entry| entry["trace_id"] == error_trace }
    assert_true(!err_match.nil?, "status=error includes the error trace")
    assert_true(err_match["error_count"].to_i >= 1, "status=error error_count")
    assert_true(err_traces.none? { |entry| entry["trace_id"] == ok_trace }, "status=error excludes the healthy trace")

    encoded_service = URI.encode_www_form_component("billing&ops")
    svc_json = JSON.parse(http_get(port, "/sokuryu/traces.json?service=#{encoded_service}").body)
    assert_eq(svc_json["traces"].length, 1, "service filter returns one trace")
    assert_eq(svc_json["traces"][0]["service_name"], "billing&ops", "service filter encoded name")
    assert_eq(svc_json["traces"][0]["trace_id"], ok_trace, "service filter trace id")
    svc_html = http_get(port, "/sokuryu/traces?service=#{encoded_service}")
    assert_eq(svc_html.code, "200", "GET /sokuryu/traces?service=... status")

    detail_html = http_get(port, "/sokuryu/traces/#{error_trace}")
    assert_eq(detail_html.code, "200", "GET /sokuryu/traces/<id> status")
    assert_contains(detail_html.body, "3 spans", "waterfall header span count")
    %w[GET\ /orders SELECT\ orders charge_card SERVER CLIENT CONSUMER ERROR].each do |needle|
      assert_contains(detail_html.body, needle.tr("\\ ", " "), "waterfall renders #{needle}")
    end

    detail_json = JSON.parse(http_get(port, "/sokuryu/traces/#{error_trace}.json").body)
    assert_eq(detail_json["spans"].length, 3, "trace detail JSON span count")
    job = detail_json["spans"].find { |span| span["name"] == "charge_card" }
    assert_true(!job.nil?, "trace detail JSON includes charge_card")
    assert_eq(job["status"], "ERROR", "trace detail JSON job status")
    assert_eq(job["status_message"], "card gateway timeout", "trace detail JSON job message")

    assert_file(collector_db, "collector sqlite database")
    assert_true(File.size(collector_db) > 0, "collector sqlite database is non-empty")
    header = File.binread(collector_db, 100)
    assert_eq(header.getbyte(18), 2, "collector sqlite is in WAL journal mode")

    puts "== T7B 2b. OTLP protobuf + R2R1 spool wire ingest =="
    proto_trace = "11223344556677889900aabbccddeeff"
    proto_body = otlp_proto_req(
      "proto-edge", proto_trace, "1020304050607080", "POST /v1/checkout",
      kind: 2, start_ns: 1_700_000_005_000_000_000, end_ns: 1_700_000_005_250_000_000,
      status_code: 2, status_msg: "upstream 503",
      attrs: { "http.method" => "POST", "http.status_code" => 503, "retryable" => true }
    )
    pb_resp = http_post_bytes(port, "/v1/traces", "application/x-protobuf", proto_body)
    assert_eq(pb_resp.code, "200", "POST /v1/traces protobuf status")
    assert_contains(pb_resp["content-type"], "application/x-protobuf", "protobuf response Content-Type")
    assert_eq(pb_resp.body.to_s, "", "protobuf response empty ExportTraceServiceResponse")
    pb_detail = JSON.parse(http_get(port, "/sokuryu/traces/#{proto_trace}.json").body)
    assert_eq(pb_detail["spans"].length, 1, "protobuf trace span count")
    pb_sp = pb_detail["spans"][0]
    assert_eq(pb_sp["service_name"], "proto-edge", "protobuf span service_name")
    assert_eq(pb_sp["name"], "POST /v1/checkout", "protobuf span name")
    assert_eq(pb_sp["kind"], "SERVER", "protobuf span kind")
    assert_eq(pb_sp["status"], "ERROR", "protobuf span status")
    assert_eq(pb_sp["status_message"], "upstream 503", "protobuf span status_message")
    pb_attrs = JSON.parse(pb_sp["attributes_json"])
    assert_eq(pb_attrs["http.method"], "POST", "protobuf attr string")
    assert_eq(pb_attrs["http.status_code"], 503, "protobuf attr int")
    assert_eq(pb_attrs["retryable"], true, "protobuf attr bool")

    r2r1_trace = "fedcba98765432100123456789abcdef"
    r2r1_payload = otlp_proto_req(
      "r2r1-spool", r2r1_trace, "8877665544332211", "spool.replay",
      kind: 5, start_ns: 1_700_000_006_000_000_000, end_ns: 1_700_000_006_040_000_000,
      status_code: 1, attrs: { "batch.seq" => 7 }
    )
    r2r1_wire = r2r1_frame(r2r1_payload)
    r2r1_resp = http_post_bytes(port, "/v1/traces", "application/x-r2r1-spans", r2r1_wire)
    assert_eq(r2r1_resp.code, "200", "POST /v1/traces R2R1 status")
    assert_eq(JSON.parse(r2r1_resp.body)["accepted"], 1, "R2R1 accepted count")
    r2r1_detail = JSON.parse(http_get(port, "/sokuryu/traces/#{r2r1_trace}.json").body)
    assert_eq(r2r1_detail["spans"][0]["service_name"], "r2r1-spool", "R2R1 span service_name")
    assert_eq(r2r1_detail["spans"][0]["name"], "spool.replay", "R2R1 span name")
    assert_eq(JSON.parse(r2r1_detail["spans"][0]["attributes_json"])["batch.seq"], 7, "R2R1 attr int")

    bad_pb = http_post_bytes(port, "/v1/traces", "application/x-protobuf", "\xFF\xFF\xFF".b)
    assert_eq(bad_pb.code, "400", "corrupt protobuf rejected with 400")
    flipped = r2r1_wire.dup
    flipped.setbyte(flipped.bytesize - 1, flipped.getbyte(flipped.bytesize - 1) ^ 0x01)
    bad_crc = http_post_bytes(port, "/v1/traces", "application/x-r2r1-spans", flipped)
    assert_eq(bad_crc.code, "400", "R2R1 bad CRC rejected with 400")
    ghost_trace = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    ghost_wire = r2r1_frame(otlp_proto_req("ghost", ghost_trace, "1111111111111111", "nope", kind: 1, start_ns: 1, end_ns: 2, status_code: 0)) + flipped
    assert_eq(http_post_bytes(port, "/v1/traces", "application/x-r2r1-spans", ghost_wire).code, "400", "R2R1 partial-corrupt spool rejected")
    assert_eq(http_get(port, "/sokuryu/traces/#{ghost_trace}.json").code, "404", "R2R1 fail-closed commits zero partial rows")

    puts "== T7B 3. sokuryu mcp query_traces + capture_trace_regression =="
    mcp_dir = File.join(tmp, "mcp-workspace")
    FileUtils.mkdir_p(mcp_dir)
    mcp_env = {
      "SOKURYU_AUTH_SECRET" => "sokuryu-e2e-t7b-secret-" + ("c" * 40),
      "SOKURYU_MCP_TOKEN" => nil,
    }
    captured = nil
    with_mcp(sokuryu_bin, tmp, mcp_env) do |client|
      init = client.request("initialize", {
        "protocolVersion" => "2025-03-26",
        "capabilities" => {},
        "clientInfo" => { "name" => "sokuryu-e2e-t7b", "version" => "0.1.0" },
      })
      assert_eq(init.dig("result", "serverInfo", "name"), "sokuryu", "MCP serverInfo.name")
      client.notify("notifications/initialized")

      query = client.request("tools/call", {
        "name" => "query_traces",
        "arguments" => { "dir" => mcp_dir, "db_path" => collector_db, "status" => "error", "trace_id" => error_trace },
      })
      query_payload = mcp_payload(query, "query_traces")
      assert_eq(query_payload["trace_count"].to_i, 1, "query_traces error trace count")
      trace = query_payload["traces"][0]
      assert_eq(trace["trace_id"], error_trace, "query_traces trace id")
      assert_eq(trace["service"], "checkout-web", "query_traces service")
      assert_true(trace["error_count"].to_i >= 1, "query_traces error_count")
      assert_eq(trace["span_count"].to_i, 3, "query_traces span_count")

      escape_link = File.join(mcp_dir, "escape.sqlite3")
      File.symlink(collector_db, escape_link) unless File.exist?(escape_link)
      mcp_error(client.request("tools/call", { "name" => "query_traces", "arguments" => { "dir" => mcp_dir, "db_path" => "escape.sqlite3" } }), "query_traces symlink escape")
      mcp_error(client.request("tools/call", { "name" => "query_traces", "arguments" => { "dir" => mcp_dir, "db_path" => collector_db, "trace_id" => "zzzz" } }), "query_traces non-hex trace_id")
      mcp_error(client.request("tools/call", { "name" => "query_traces", "arguments" => { "dir" => mcp_dir, "db_path" => collector_db, "status" => "bogus" } }), "query_traces invalid status")

      capture = client.request("tools/call", {
        "name" => "capture_trace_regression",
        "arguments" => { "dir" => mcp_dir, "db_path" => collector_db, "trace_id" => error_trace },
      })
      captured = mcp_payload(capture, "capture_trace_regression")
      assert_eq(captured["trace_id"], error_trace, "capture trace id")
      assert_eq(captured["span_count"].to_i, 3, "capture span count")
      assert_eq(captured["error_count"].to_i, 1, "capture error count")
      assert_contains(captured["written"], "laws/regressions/trace_", "capture relative path")
    end

    seed_path = File.join(mcp_dir, captured["written"])
    assert_file(seed_path, "laws/regressions/trace seed")
    seed = JSON.parse(File.read(seed_path))
    assert_true(seed["seed"].to_s.match?(/\A0x[0-9a-f]{16}\z/), "regression seed hex format")
    assert_true(seed["steps"].is_a?(Integer), "regression steps integer")
    assert_true(seed["payload_hex"].to_s.match?(/\A(?:[0-9a-f]{2})+\z/), "regression payload_hex even-length hex")
    assert_eq(seed["trace_id"], error_trace, "regression trace_id")
    assert_eq(seed["span_count"].to_i, 3, "regression span_count")
    assert_eq(seed["error_count"].to_i, 1, "regression error_count")

    with_mcp(sokuryu_bin, tmp, mcp_env) do |client|
      client.request("initialize", {
        "protocolVersion" => "2025-03-26",
        "capabilities" => {},
        "clientInfo" => { "name" => "sokuryu-e2e-t7b-2", "version" => "0.1.0" },
      })
      client.notify("notifications/initialized")
      again = client.request("tools/call", {
        "name" => "capture_trace_regression",
        "arguments" => { "dir" => mcp_dir, "db_path" => collector_db, "trace_id" => error_trace },
      })
      again_payload = mcp_payload(again, "capture_trace_regression repeat")
      assert_eq(again_payload["written"], captured["written"], "repeat capture path")
    end
    seed_again = JSON.parse(File.read(seed_path))
    assert_eq(seed_again["seed"], seed["seed"], "repeat capture deterministic seed")
    assert_eq(seed_again["payload_hex"], seed["payload_hex"], "repeat capture deterministic payload_hex")

    puts "== T7B 4. synced embedded skills =="
    skills_dir = File.join(tmp, "skills")
    FileUtils.mkdir_p(skills_dir)
    run_ok("sokuryu skills install", sokuryu_bin, "skills", "install", "--agent", "all", "--project", "--dir", skills_dir, env: base_env)
    verify_out, = run_ok("sokuryu skills verify", sokuryu_bin, "skills", "verify", "--agent", "all", "--project", "--dir", skills_dir, env: base_env)
    assert_contains(verify_out, "verified 6 Sokuryu skill file(s)", "skills verify count")

    repo_skills = File.expand_path("../skills", __dir__)
    %w[sokuryu-app sokuryu-packs sokuryu-verify].each do |name|
      installed = File.read(File.join(skills_dir, ".opencode", "skills", name, "SKILL.md"))
      assert_eq(installed, File.read(File.join(repo_skills, name, "SKILL.md")), "embedded #{name} skill matches repo")
    end
    app_skill = File.read(File.join(skills_dir, ".opencode", "skills", "sokuryu-app", "SKILL.md"))
    %w[collector r2r-otel-collector SOKURYU_TRACES_ALLOW_PROD ALTER\ TABLE\ r2r_jobs\ ADD\ COLUMN\ traceparent\ TEXT].each do |needle|
      assert_contains(app_skill, needle.tr("\\ ", " "), "sokuryu-app skill documents #{needle}")
    end
    packs_skill = File.read(File.join(skills_dir, ".opencode", "skills", "sokuryu-packs", "SKILL.md"))
    ['mount :traces, at: "/sokuryu/traces"', "owns_tables [:otel_spans]", "sokuryu generate pack traces"].each do |needle|
      assert_contains(packs_skill, needle, "sokuryu-packs skill documents #{needle}")
    end
    verify_skill = File.read(File.join(skills_dir, ".opencode", "skills", "sokuryu-verify", "SKILL.md"))
    %w[query_traces capture_trace_regression laws/regressions/ r2r\ sim r2r\ law].each do |needle|
      assert_contains(verify_skill, needle.tr("\\ ", " "), "sokuryu-verify skill documents #{needle}")
    end
  ensure
    stop_process(collector_pid, collector_wait)
    collector_ios.each { |io| (io.close unless io.closed?) rescue nil }
  end

  puts
  puts "PASS: sokuryu e2e_t7b_otel (#{$checks} checks, 0 skips)"
end
