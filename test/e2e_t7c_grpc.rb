#!/usr/bin/env ruby
# frozen_string_literal: true
# Live RFC 9113 h2c + gRPC wire E2E for the generated OTLP collector.
# Usage: ruby sokuryu/test/e2e_t7c_grpc.rb <sokuryu_bin> <r2r_bin> <collector_bin>

require "json"; require "net/http"; require "open3"
require "socket"; require "timeout"; require "tmpdir"

USAGE = "usage: ruby sokuryu/test/e2e_t7c_grpc.rb <sokuryu_bin> <r2r_bin> <collector_bin>"
$checks = 0

def fail_test(msg) = (warn "FAIL: #{msg}"; exit 1)
def assert_true(cond, label) = (fail_test(label) unless cond; $checks += 1)
def assert_eq(got, want, label) = got == want ? $checks += 1 : fail_test("#{label}: expected #{want.inspect}, got #{got.inspect}")
def assert_contains(text, needle, label) = assert_true(text.to_s.include?(needle), "#{label}: missing #{needle.inspect}")

def run_ok(label, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  fail_test("#{label} failed (#{status.exitstatus})\nCMD: #{cmd.join(' ')}\nSTDOUT:\n#{out}\nSTDERR:\n#{err}") unless status.success?
  [out, err]
end

def free_port = (server = TCPServer.new("127.0.0.1", 0); port = server.addr[1]; server.close; port)
def http_get(port, path) = Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: 10) { |http| http.request(Net::HTTP::Get.new(path)) }

def wait_until(label, seconds = 20)
  deadline = Time.now + seconds
  loop do
    return if yield
    fail_test("#{label} did not become ready") if Time.now > deadline
    sleep 0.05
  end
end

def wait_health(port, wait_thr, stderr)
  wait_until("collector /health") do
    fail_test("collector exited before /health\nSTDERR:\n#{stderr.read}") unless wait_thr.alive?
    http_get(port, "/health").code == "200"
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET, EOFError, IOError, Net::OpenTimeout, Net::ReadTimeout
    false
  end
end

def wait_tcp(port)
  wait_until("gRPC listener #{port}", 10) do
    TCPSocket.new("127.0.0.1", port).close
    true
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET
    false
  end
end

def stop_process(pid, wait_thr)
  return if pid.nil? || wait_thr.nil?
  (Process.kill("TERM", pid) rescue nil)
  begin
    Timeout.timeout(5) { wait_thr.join }
  rescue Timeout::Error
    (Process.kill("KILL", pid) rescue nil)
    wait_thr.join(2)
  end
  wait_thr.join(1) if wait_thr.alive?
end

def pb_varint(num)
  n = num & 0xFFFF_FFFF_FFFF_FFFF
  return "\x00".b if n.zero?
  out = +"".b
  while n.positive?
    byte = n & 0x7F
    n >>= 7
    out << (n.positive? ? (byte | 0x80) : byte).chr(Encoding::ASCII_8BIT)
  end
  out
end

def pb_varint_decode(bytes, pos)
  value = shift = 0
  loop do
    byte = bytes.getbyte(pos) or fail_test("truncated hpack varint")
    pos += 1
    value |= (byte & 0x7F) << shift
    return [value, pos] if (byte & 0x80).zero?
    shift += 7
    fail_test("hpack varint overflow") if shift > 63
  end
end

def pb_tag(field, wire) = pb_varint((field << 3) | wire)
def pb_bytes(field, raw) = pb_tag(field, 2) + pb_varint(raw.bytesize) + raw.b
def pb_kv(key, value) = pb_bytes(1, key) + pb_bytes(2, value.is_a?(String) ? pb_bytes(1, value) : pb_tag(3, 0) + pb_varint(value))

def otlp_grpc_request(trace_hex, span_hex, service, name)
  span = pb_bytes(1, [trace_hex].pack("H*")) + pb_bytes(2, [span_hex].pack("H*")) +
         pb_bytes(5, name) + pb_tag(6, 0) + pb_varint(2) +
         pb_tag(7, 1) + [1_700_000_000_000_000_000].pack("Q<") +
         pb_tag(8, 1) + [1_700_000_000_500_000_000].pack("Q<") +
         pb_bytes(15, pb_tag(3, 0) + pb_varint(1))
  pb_bytes(1, pb_bytes(1, pb_bytes(1, pb_kv("service.name", service))) + pb_bytes(2, pb_bytes(2, span)))
end

HPACK_STATIC = { 8 => [":status", "200"], 12 => [":status", "400"], 13 => [":status", "404"] }.freeze
PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".b
GRPC_PATH = "/opentelemetry.proto.collector.trace.v1.TraceService/Export"

def hpack_encode(fields) = fields.map { |name, value| "\x00".b << pb_varint(name.bytesize) << name.b << pb_varint(value.bytesize) << value.b }.join

def hpack_literal(bytes, pos)
  len, pos = pb_varint_decode(bytes, pos)
  [bytes.byteslice(pos, len), pos + len]
end

def hpack_decode(block)
  fields = []
  pos = 0
  while pos < block.bytesize
    first = block.getbyte(pos)
    if (first & 0x80) != 0
      fields << (HPACK_STATIC[first & 0x7F] or fail_test(format("unknown hpack index %d", first & 0x7F)))
      pos += 1
    elsif first.zero?
      name, pos = hpack_literal(block, pos + 1)
      value, pos = hpack_literal(block, pos)
      fields << [name, value]
    else
      fail_test(format("unsupported hpack byte 0x%02x", first))
    end
  end
  fields
end

def h2_frame(type, flags, stream, payload = "".b)
  len = payload.bytesize
  [(len >> 16) & 0xFF, (len >> 8) & 0xFF, len & 0xFF, type, flags,
   (stream >> 24) & 0xFF, (stream >> 16) & 0xFF, (stream >> 8) & 0xFF, stream & 0xFF].pack("C9") + payload.b
end

def read_frame(sock)
  head = sock.read(9)
  fail_test("connection closed while reading h2 frame") if head.nil? || head.bytesize != 9
  len = (head.getbyte(0) << 16) | (head.getbyte(1) << 8) | head.getbyte(2)
  type = head.getbyte(3); flags = head.getbyte(4)
  stream = [head.getbyte(5), head.getbyte(6), head.getbyte(7), head.getbyte(8)].pack("C4").unpack1("N") & 0x7FFF_FFFF
  payload = len.zero? ? "".b : sock.read(len)
  fail_test("short h2 frame payload") if payload.nil? || payload.bytesize != len
  [type, flags, stream, payload]
end

def grpc_call(port, path, payload, compressed: false, split: false, send_ping: false)
  sock = TCPSocket.new("127.0.0.1", port)
  sock.sync = true
  sock.write(PREFACE)
  sock.write(h2_frame(0x4, 0, 0))
  type, = read_frame(sock)
  fail_test("expected server SETTINGS, got frame type #{type}") unless type == 0x4
  sock.write(h2_frame(0x4, 0x1, 0))
  sock.write(h2_frame(0x6, 0, 0, "pingpong".b)) if send_ping
  headers = hpack_encode([[":method", "POST"], [":scheme", "http"], [":path", path],
                          ["content-type", "application/grpc"], ["te", "trailers"]])
  sock.write(h2_frame(0x1, 0x4, 1, headers))
  frame = [compressed ? 1 : 0].pack("C") + [payload.bytesize].pack("N") + payload.b
  if split && frame.bytesize > 8
    half = frame.bytesize / 2
    sock.write(h2_frame(0x0, 0x0, 1, frame.byteslice(0, half)))
    sock.write(h2_frame(0x0, 0x1, 1, frame.byteslice(half..)))
  else
    sock.write(h2_frame(0x0, 0x1, 1, frame))
  end
  response = { headers: [], data: [], trailers: [], ping_ack: nil }
  loop do
    frame_type, flags, _stream, body = read_frame(sock)
    case frame_type
    when 0x6 then response[:ping_ack] = body if (flags & 0x1) != 0
    when 0x0 then response[:data] << body
    when 0x1
      if (flags & 0x1) != 0
        response[:trailers] << hpack_decode(body)
        break
      end
      response[:headers] << hpack_decode(body)
    when 0x7 then break
    end
  end
  sock.close
  response
end

def header_value(response, name) = (response[:headers].first || []).to_h[name]
def grpc_status(response) = (response[:trailers].first || []).to_h["grpc-status"]
def trace_ids(port)
  JSON.parse(http_get(port, "/sokuryu/traces.json").body)["traces"].reject { |entry| entry["service_name"] == "r2r-otel-collector" }.map { |entry| entry["trace_id"] }
end

abort USAGE unless ARGV.length == 3

sokuryu_bin = File.expand_path(ARGV[0])
r2r_bin = File.expand_path(ARGV[1])
collector_bin = File.expand_path(ARGV[2])
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists"); assert_true(File.executable?(r2r_bin), "r2r binary exists"); assert_true(File.executable?(collector_bin), "collector binary exists")
base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-t7c-grpc-") do |tmp|
  puts "== T7C 1. generator .proto contract oracle =="
  run_ok("sokuryu new grpc_demo", sokuryu_bin, "new", "grpc_demo", "--dir", tmp, env: base_env)
  app_dir = File.join(tmp, "grpc_demo")
  run_ok("sokuryu generate telemetry collector", sokuryu_bin, "generate", "telemetry", "collector", "--dir", app_dir, env: base_env)
  trace_path = File.join(app_dir, "packs/traces/proto/otlp_trace.proto")
  authz_path = File.join(app_dir, "packs/traces/proto/envoy_ext_authz.proto")
  trace = File.read(trace_path); authz = File.read(authz_path)
  assert_contains(trace, 'syntax = "proto3";', "otlp_trace syntax")
  assert_contains(trace, "service TraceService", "otlp_trace service"); assert_contains(trace, "bytes trace_id = 1;", "otlp_trace trace_id")
  assert_contains(trace, "bytes span_id = 2;", "otlp_trace span_id"); assert_contains(trace, "string name = 5;", "otlp_trace name")
  assert_contains(trace, "uint32 dropped_attributes_count = 2;", "otlp_trace resource dropped_attributes_count")
  assert_contains(trace, "Status status = 15;", "otlp_trace status")
  assert_contains(authz, 'syntax = "proto3";', "envoy authz syntax"); assert_contains(authz, "service Authorization", "envoy authz service")
  assert_contains(authz, "AttributeContext attributes = 1;", "envoy authz attributes")
  assert_contains(authz, "HttpStatus status = 1;", "envoy authz HttpStatus submessage")
  assert_contains(authz, "int32 code = 1;", "envoy authz code")
  run_ok("idempotent generate", sokuryu_bin, "generate", "telemetry", "collector", "--dir", app_dir, env: base_env)
  assert_eq(File.read(trace_path), trace, "otlp_trace unchanged")
  assert_eq(File.read(authz_path), authz, "envoy authz unchanged")

  # Cross-crate drift oracle: validate proto3 syntax/field uniqueness and sync with r2r-otel.
  parse_proto3 = lambda do |src, label|
    cleaned = src.gsub(%r{//[^\n]*}, "")
    assert_true(cleaned.lstrip.start_with?('syntax = "proto3";'), "#{label}: starts with proto3 syntax")
    assert_eq(cleaned.count("{"), cleaned.count("}"), "#{label}: balanced braces")
    assert_true(cleaned.count("{") > 0, "#{label}: has message/service blocks")
    stack = []
    scopes = {}
    seen_nums = {}
    cleaned.scan(/[^{};]+|[{}]|;/).each do |tok|
      t = tok.strip
      next if t.empty? || t == ";"
      if t == "{"
        fail_test("#{label}: unexpected {") if stack.empty?
      elsif t == "}"
        fail_test("#{label}: unmatched }") if stack.empty?
        stack.pop
      elsif (m = t.match(/\A(message|enum|oneof|service)\s+([A-Za-z_]\w*)\z/))
        stack.push([m[1], m[2]])
      else
        owner = stack.reject { |k, _| k == "oneof" }
        next if owner.empty? || owner.last[0] == "service"
        next unless (fm = t.match(/\b([A-Za-z_]\w*)\s*=\s*(\d+)\s*\z/))
        scope_key = owner.map { |_, n| n }.join(".")
        fname = fm[1]; fnum = fm[2].to_i
        seen_nums[scope_key] ||= {}
        assert_true(!seen_nums[scope_key].key?(fnum), "#{label}: duplicate field number #{fnum} in #{scope_key}")
        seen_nums[scope_key][fnum] = fname
        (scopes[scope_key] ||= {})[fname] = fnum
      end
    end
    assert_true(stack.empty?, "#{label}: closed all proto blocks")
    scopes
  end
  assets_dir = File.expand_path("../assets/otel", __dir__)
  trace_asset = File.read(File.join(assets_dir, "otlp_trace.proto"))
  authz_asset = File.read(File.join(assets_dir, "envoy_ext_authz.proto"))
  sql_asset = File.read(File.join(assets_dir, "otel_spans.sqlite.sql"))
  assert_eq(trace, trace_asset, "generated otlp_trace.proto matches asset")
  assert_eq(authz, authz_asset, "generated envoy_ext_authz.proto matches asset")
  trace_scopes = parse_proto3.call(trace_asset, "sokuryu/assets/otel/otlp_trace.proto")
  authz_scopes = parse_proto3.call(authz_asset, "sokuryu/assets/otel/envoy_ext_authz.proto")
  r2r_otel_src = File.expand_path("../../r2r/crates/r2r-otel/src", __dir__)
  emit_coll_rs = File.join(r2r_otel_src, "emit_collector.rs")
  proto_schema_rs = File.join(r2r_otel_src, "proto_schema.rs")
  if File.exist?(emit_coll_rs)
    m = File.read(emit_coll_rs).match(/OTEL_SPANS_SQLITE_DDL:\s*&str\s*=\s*r##"(.*?)"##;/m)
    assert_true(!m.nil?, "extracted OTEL_SPANS_SQLITE_DDL from r2r-otel")
    assert_eq(sql_asset, m[1], "sokuryu otel_spans.sqlite.sql matches r2r-otel OTEL_SPANS_SQLITE_DDL verbatim")
  end
  if File.exist?(proto_schema_rs)
    ps = File.read(proto_schema_rs)
    extract_fn = lambda do |fn_name|
      m = ps.match(/pub fn #{fn_name}\(\) -> &'static str \{\s*r#"(.*?)"#\s*\}/m)
      assert_true(!m.nil?, "extracted #{fn_name} from r2r-otel proto_schema.rs")
      m[1]
    end
    %w[emit_otlp_trace_service_proto emit_otlp_trace_proto].each do |fn_name|
      parse_proto3.call(extract_fn.call(fn_name), fn_name).each do |scope, fields|
        fields.each { |f, n| assert_eq(trace_scopes.dig(scope, f), n, "otlp_trace.proto #{scope}.#{f} == #{n}") }
      end
    end
    parse_proto3.call(extract_fn.call("emit_envoy_ext_authz_proto"), "emit_envoy_ext_authz_proto").each do |scope, fields|
      fields.each { |f, n| assert_eq(authz_scopes.dig(scope, f), n, "envoy_ext_authz.proto #{scope}.#{f} == #{n}") }
    end
  end

  puts "== T7C 2. live h2c gRPC ingest into SQLite =="
  http_port = free_port
  grpc_port = free_port
  grpc_port = free_port while grpc_port == http_port
  trace_hex = "5f9b3c1d2e4a6b8c9d0e1f2a3b4c5d6e"; span_hex = "0123456789abcdef"
  payload = otlp_grpc_request(trace_hex, span_hex, "grpc-gateway", "grpc.checkout")
  pid = wait_thr = nil
  begin
    stdin, _stdout, stderr, wait_thr = Open3.popen3(
      { "BIND" => "127.0.0.1", "PORT" => http_port.to_s, "OTLP_GRPC_PORT" => grpc_port.to_s,
        "OTLP_GRPC_BIND" => "127.0.0.1", "OTEL_DB_PATH" => File.join(tmp, "grpc.sqlite3"), "SOKURYU_OTEL_LOG" => "off" },
      collector_bin, chdir: tmp
    )
    pid = wait_thr.pid
    stdin.close
    wait_health(http_port, wait_thr, stderr)
    wait_tcp(grpc_port)

    ok = grpc_call(grpc_port, GRPC_PATH, payload, split: true, send_ping: true)
    assert_eq(ok[:ping_ack], "pingpong".b, "PING echoed with ACK")
    assert_eq(header_value(ok, ":status"), "200", "gRPC :status")
    assert_eq(ok[:data].first, "\x00".b * 5, "empty ExportTraceServiceResponse"); assert_eq(grpc_status(ok), "0", "gRPC status")
    ids = trace_ids(http_port)
    assert_true(ids.include?(trace_hex), "trace stored in SQLite")
    detail = JSON.parse(http_get(http_port, "/sokuryu/traces/#{trace_hex}.json").body)
    span = detail["spans"].find { |entry| entry["span_id"] == span_hex }
    assert_true(!span.nil?, "span_id stored in SQLite")
    assert_eq(span["name"], "grpc.checkout", "span name"); assert_eq(span["service_name"], "grpc-gateway", "span service")
    assert_eq(span["kind"], "SERVER", "span kind")
    span_count = detail["spans"].length

    puts "== T7C 3. negative gRPC paths =="
    bad = grpc_call(grpc_port, GRPC_PATH, "\xFF\xFF\xFF".b)
    assert_eq(grpc_status(bad), "3", "corrupt protobuf => INVALID_ARGUMENT")
    assert_eq(trace_ids(http_port).length, ids.length, "corrupt protobuf stored no trace")
    compressed = grpc_call(grpc_port, GRPC_PATH, payload, compressed: true)
    assert_eq(grpc_status(compressed), "3", "compressed flag => INVALID_ARGUMENT")
    assert_eq(trace_ids(http_port).length, ids.length, "compressed frame stored no trace")
    unknown = grpc_call(grpc_port, "/unknown.Service/Method", payload)
    assert_eq(grpc_status(unknown), "12", "unknown path => UNIMPLEMENTED")
    assert_eq(trace_ids(http_port).length, ids.length, "unknown path stored no trace")
    after = JSON.parse(http_get(http_port, "/sokuryu/traces/#{trace_hex}.json").body)
    assert_eq(after["spans"].length, span_count, "span count unchanged by failures")
  ensure
    stop_process(pid, wait_thr)
  end
end

puts "PASS: e2e_t7c_grpc (#{$checks} checks)"
