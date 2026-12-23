#!/usr/bin/env ruby
# frozen_string_literal: true
# Live E2E for Wave T7C S3: generative SSE/webhook/Web Push + realtime runtime.
# Usage: ruby sokuryu/test/e2e_t7c_realtime.rb <sokuryu_bin> <r2r_bin>

require "fileutils"
require "json"
require "net/http"
require "open3"
require "openssl"
require "securerandom"
require "socket"
require "timeout"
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
def assert_eq(got, want, label)
  got == want ? assert_true(true, label) : fail_test("#{label}: expected #{want.inspect}, got #{got.inspect}")
end
def assert_contains(text, needle, label)
  assert_true(text.to_s.include?(needle), "#{label}: missing #{needle.inspect}")
end
def run_ok(label, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  fail_test("#{label} failed (#{status.exitstatus})\nCMD: #{cmd.join(' ')}\nSTDOUT:\n#{out}\nSTDERR:\n#{err}") unless status.success?
  [out, err]
end
def free_port
  server = TCPServer.new("127.0.0.1", 0)
  port = server.addr[1]
  server.close
  port
end
def b64url(bytes)
  [bytes].pack("m0").tr("+/", "-_").delete("=")
end
def b64url_decode(text)
  raw = text.tr("-_", "+/")
  raw += "=" * ((4 - raw.length % 4) % 4)
  raw.unpack1("m0")
end
def http(port, method, path, body: "", headers: {})
  conn = Net::HTTP.new("127.0.0.1", port)
  conn.open_timeout = 5
  conn.read_timeout = 10
  conn.start do |client|
    req = (method == :post ? Net::HTTP::Post : Net::HTTP::Get).new(path)
    headers.each { |name, value| req[name] = value }
    req.body = body
    client.request(req)
  end
end
def http_post(port, path, body: "", headers: {})
  http(port, :post, path, body: body, headers: headers)
end
def http_get(port, path)
  http(port, :get, path)
end
def read_until(sock, marker, timeout)
  buf = +""
  Timeout.timeout(timeout) { buf << sock.readpartial(4096) until buf.include?(marker) }
  buf
rescue Timeout::Error, EOFError, IOError, Errno::ECONNRESET
  buf
end
def open_sse(port, path, token: nil)
  sock = TCPSocket.new("127.0.0.1", port)
  request = "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nConnection: close\r\n"
  request += "Authorization: Bearer #{token}\r\n" if token
  sock.write(request + "\r\n")
  sock
end
def raw_status(sock)
  read_until(sock, "\r\n\r\n", 2).lines.first.to_s.strip
end
def start_capture(status)
  server = TCPServer.new("127.0.0.1", 0)
  queue = Queue.new
  thread = Thread.new do
    loop do
      client = server.accept
      line = client.gets
      headers = {}
      while line && (header = client.gets)
        header = header.chomp
        break if header.empty?
        name, value = header.split(": ", 2)
        headers[name.downcase] = value if name && value
      end
      length = headers["content-length"].to_i
      body = length.positive? ? client.read(length) : ""
      queue << { line: line.to_s, headers: headers, body: body.to_s } if line
      client.write("HTTP/1.1 #{status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.close
    rescue IOError, SystemCallError
      break
    end
  end
  [server, queue, thread]
end
def mint_token(secret, sub: "e2e")
  epoch = 1
  payload = JSON.generate({ sub: sub, role: "user", scopes: 0, epoch: epoch, exp: Time.now.to_i + 300, jti: "e2e-#{SecureRandom.hex(6)}" })
  input = "sokuryu1.#{b64url(payload)}"
  key = OpenSSL::KDF.hkdf(secret, salt: "sokuryu-auth-v1", info: "sokuryu:token:epoch:#{epoch}", length: 32, hash: "SHA256")
  "#{input}.#{b64url(OpenSSL::HMAC.digest("SHA256", key, input))}"
end
def ec_point(octets)
  group = OpenSSL::PKey::EC::Group.new("prime256v1")
  OpenSSL::PKey::EC::Point.new(group, OpenSSL::BN.new(octets, 2))
end
def raw_signature_to_der(raw)
  OpenSSL::ASN1::Sequence.new([OpenSSL::ASN1::Integer.new(OpenSSL::BN.new(raw[0, 32], 2)), OpenSSL::ASN1::Integer.new(OpenSSL::BN.new(raw[32, 32], 2))]).to_der
end
def wait_status(port, path, want, wait_thr, stderr_io)
  deadline = Time.now + 30
  loop do
    unless wait_thr.alive?
      detail = begin
        stderr_io.read
      rescue StandardError
        ""
      end
      fail_test("server exited before readiness\nSTDERR:\n#{detail}")
    end
    begin
      res = http_get(port, path)
      return res if res.code.to_i == want
    rescue Errno::ECONNREFUSED, Errno::ECONNRESET, EOFError, IOError, Net::OpenTimeout, Net::ReadTimeout
      nil
    end
    fail_test("server did not answer #{path} with #{want}") if Time.now > deadline
    sleep 0.05
  end
end
def stop_process(pid, wait_thr)
  return if pid.nil? || wait_thr.nil?
  begin
    Process.kill("TERM", pid)
  rescue Errno::ESRCH
    nil
  end
  begin
    Timeout.timeout(5) { wait_thr.join }
  rescue Timeout::Error
    begin
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
      nil
    end
    wait_thr.join(2)
  end
  wait_thr.join(1) if wait_thr.alive?
end

sokuryu_bin = File.expand_path(ARGV[0].to_s)
r2r_bin = File.expand_path(ARGV[1].to_s)
fail_test("usage: ruby sokuryu/test/e2e_t7c_realtime.rb <sokuryu_bin> <r2r_bin>") if ARGV.length < 2
assert_true(File.executable?(sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")
base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-t7c-") do |tmp|
  puts "== T7C 1. generators + sokuryu routes SSE/WEBHOOK =="
  run_ok("sokuryu new t7c_demo", sokuryu_bin, "new", "t7c_demo", "--dir", tmp, env: base_env)
  app_dir = File.join(tmp, "t7c_demo")
  app_rbst = File.join(app_dir, "config", "application.rbst")
  assert_true(File.file?(app_rbst), "generated config/application.rbst")
  run_ok("sokuryu generate channel", sokuryu_bin, "generate", "channel", "room_events", "/events/:room", "--dir", app_dir, env: base_env)
  run_ok("sokuryu generate web_push", sokuryu_bin, "generate", "web_push", "mailto:push@example.test", "--dir", app_dir, env: base_env)
  run_ok("sokuryu generate webhook billing", sokuryu_bin, "generate", "webhook", "billing", "--dir", app_dir, env: base_env)
  run_ok("sokuryu generate webhook partner outbound", sokuryu_bin, "generate", "webhook", "partner", "outbound", "--dir", app_dir, env: base_env)
  app_src = File.read(app_rbst)
  assert_contains(app_src, 'channel :room_events, path: "/events/:room", keep_alive_secs: 15, buffer: 64', "channel declaration")
  assert_contains(app_src, 'web_push subject: "mailto:push@example.test"', "web_push declaration")
  assert_contains(app_src, 'webhook :billing, path: "/webhooks/billing", secret_env: "BILLING_WEBHOOK_SECRET", tolerance_secs: 300', "inbound webhook declaration")
  assert_contains(app_src, 'webhook :partner, url_env: "PARTNER_WEBHOOK_URL", secret_env: "PARTNER_WEBHOOK_SECRET", timeout_secs: 10', "outbound webhook declaration")
  run_ok("idempotent channel", sokuryu_bin, "generate", "channel", "room_events", "/events/:room", "--dir", app_dir, env: base_env)
  run_ok("idempotent web_push", sokuryu_bin, "generate", "web_push", "mailto:push@example.test", "--dir", app_dir, env: base_env)
  run_ok("idempotent webhook billing", sokuryu_bin, "generate", "webhook", "billing", "--dir", app_dir, env: base_env)
  run_ok("idempotent webhook partner", sokuryu_bin, "generate", "webhook", "partner", "outbound", "--dir", app_dir, env: base_env)
  assert_eq(File.read(app_rbst), app_src, "generator reruns do not duplicate declarations")
  routes, = run_ok("sokuryu routes", sokuryu_bin, "routes", "--dir", app_dir, env: base_env)
  assert_contains(routes, "SSE", "sokuryu routes lists SSE")
  assert_contains(routes, "/events/:room", "sokuryu routes SSE path")
  assert_contains(routes, "WEBHOOK", "sokuryu routes lists WEBHOOK")
  assert_contains(routes, "/webhooks/billing", "sokuryu routes WEBHOOK path")
  run_ok("r2r check generated app", r2r_bin, "check", app_rbst, env: base_env)
  puts "  generators, idempotency, routes, r2r check: ok"

  puts "== T7C 2. live compiled app (offline --locked) =="
  File.write(app_rbst, <<~RUBY)
    application "t7c_live", version: "0.1.0" do
      set :rust, :none
      use_layer :csrf, skip_paths: "/rooms,/push,/notify"
      auth do
        scope :read, bit: 0
        key_epoch current: 1, accept_previous: true, secret_env: "SOKURYU_AUTH_SECRET"
        token_ttl 900
      end
      channel :room_events, path: "/events/:room", keep_alive_secs: 5, buffer: 32
      channel :private_events, path: "/private/:room", auth: :authenticated, keep_alive_secs: 5, buffer: 16
      web_push subject: "mailto:ops@example.test", public_key_env: "VAPID_PUBLIC_KEY", private_key_env: "VAPID_PRIVATE_KEY", ttl_secs: 3600, allow_http_local: true
      webhook :billing, path: "/webhooks/billing", secret_env: "BILLING_WEBHOOK_SECRET", tolerance_secs: 300 do
        broadcast :room_events, "billing", "invoice.paid", raw_body
        json({ ok: true, webhook: "billing" })
      end
      webhook :partner, url_env: "PARTNER_WEBHOOK_URL", secret_env: "PARTNER_WEBHOOK_SECRET", timeout_secs: 5, allow_http_local: true
      get "/health" do
        text password_hash("t7c")
      end
      post "/rooms/:room/send" do
        broadcast :room_events, params[:room], "chat", raw_body
        json({ ok: true })
      end
      post "/notify" do
        deliver_webhook :partner, "order.paid", raw_body
        json({ ok: true })
      end
      post "/push" do
        send_web_push(headers["x-push-endpoint"], headers["x-push-p256dh"], headers["x-push-auth"], raw_body)
        json({ ok: true })
      end
    end
  RUBY
  run_ok("r2r check live app", r2r_bin, "check", app_rbst, env: base_env)
  emit_dir = File.join(app_dir, "build", "t7c-emit")
  run_ok("r2r build --emit-only", r2r_bin, "build", "--emit-only", app_rbst, "-o", emit_dir, env: base_env)
  manifest = File.join(emit_dir, "Cargo.toml")
  assert_true(File.file?(File.join(emit_dir, "Cargo.lock")), "emitted Cargo.lock")
  cargo_env = base_env.merge("RUSTFLAGS" => "-Dwarnings", "CARGO_TARGET_DIR" => ENV["CARGO_TARGET_DIR"] || File.join(tmp, "cargo-target"))
  run_ok("cargo build --locked --offline -Dwarnings", "cargo", "build", "--locked", "--offline", "--manifest-path", manifest, env: cargo_env)
  pkg = File.read(manifest)[/^name = "([^"]+)"/, 1]
  fail_test("emitted package name missing") if pkg.nil?
  bin = File.join(cargo_env["CARGO_TARGET_DIR"], "debug", pkg)
  assert_true(File.executable?(bin), "compiled t7c binary")
  puts "  emitted + cargo build --locked --offline: ok"

  puts "== T7C 3. SSE auth guard + realtime broadcast =="
  a_server, a_queue, a_thread = start_capture("200 OK")
  b_server, b_queue, b_thread = start_capture("201 Created")
  a_port = a_server.addr[1]
  b_port = b_server.addr[1]
  auth_secret = "t7c-auth-secret-#{SecureRandom.hex(24)}"
  csrf_secret = "t7c-csrf-secret-#{SecureRandom.hex(24)}"
  billing_secret = "billing-secret-#{SecureRandom.hex(12)}"
  partner_secret = "partner-secret-#{SecureRandom.hex(12)}"
  vapid_key = OpenSSL::PKey::EC.generate("prime256v1")
  vapid_public_octets = vapid_key.public_key.to_octet_string(:uncompressed)
  vapid_public_b64 = b64url(vapid_public_octets)
  vapid_private_b64 = b64url(vapid_key.private_key.to_s(2).rjust(32, "\0"))
  ua_key = OpenSSL::PKey::EC.generate("prime256v1")
  ua_public_octets = ua_key.public_key.to_octet_string(:uncompressed)
  ua_auth_secret = SecureRandom.random_bytes(16)
  ua_public_b64 = b64url(ua_public_octets)
  ua_auth_b64 = b64url(ua_auth_secret)
  port = free_port
  pid = nil
  wait_thr = nil
  io = []
  sse = nil
  begin
    env = {
      "BIND" => "127.0.0.1", "PORT" => port.to_s,
      "SOKURYU_AUTH_SECRET" => auth_secret, "SECRET_KEY_BASE" => csrf_secret,
      "BILLING_WEBHOOK_SECRET" => billing_secret,
      "PARTNER_WEBHOOK_URL" => "http://127.0.0.1:#{a_port}/hook",
      "PARTNER_WEBHOOK_SECRET" => partner_secret,
      "VAPID_PUBLIC_KEY" => vapid_public_b64, "VAPID_PRIVATE_KEY" => vapid_private_b64
    }
    stdin, stdout, stderr, wait_thr = Open3.popen3(env, bin, chdir: tmp)
    pid = wait_thr.pid
    io = [stdin, stdout, stderr]
    stdin.close
    wait_status(port, "/private/lobby", 401, wait_thr, stderr)
    assert_true(true, "app booted with fail-closed auth/CSRF secrets")
    health = http_get(port, "/health")
    assert_eq(health.code.to_i, 200, "GET /health status")
    assert_true(health.body.start_with?("$argon2id$"), "password_hash emitted Argon2id PHC")

    sse = open_sse(port, "/events/lobby")
    header = read_until(sse, "\r\n\r\n", 3)
    head, buffered = header.split("\r\n\r\n", 2)
    assert_contains(head, "200", "SSE /events/lobby status")
    assert_contains(head.downcase, "content-type: text/event-stream", "SSE content type")
    chat = http_post(port, "/rooms/lobby/send", body: "hello-sse", headers: { "Content-Type" => "text/plain" })
    assert_eq(chat.code.to_i, 200, "POST /rooms/lobby/send status")
    body = buffered.to_s
    Timeout.timeout(3) { body << sse.readpartial(4096) until body.include?("hello-sse") && body.include?("event: chat") }
    assert_contains(body, "id: 1", "SSE message id")
    assert_contains(body, "event: chat", "SSE event name")
    assert_contains(body, "data: hello-sse", "SSE data payload")
    private_anon = open_sse(port, "/private/lobby")
    assert_contains(raw_status(private_anon), "401", "SSE auth guard rejects anonymous")
    private_anon.close
    private_ok = open_sse(port, "/private/lobby", token: mint_token(auth_secret))
    assert_contains(raw_status(private_ok), "200", "SSE auth guard accepts sokuryu1 token")
    private_ok.close
    puts "  SSE 401 guard, token 200, live id/event/data fanout: ok"

    puts "== T7C 4. signed inbound webhook (CSRF auto-exempt) =="
    hook_body = JSON.generate({ invoice: "inv_1", amount: 42 })
    ts = Time.now.to_i
    sig = "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", billing_secret, "#{ts}.#{hook_body}")}"
    missing = http_post(port, "/webhooks/billing", body: hook_body, headers: { "Content-Type" => "application/json" })
    assert_eq(missing.code.to_i, 401, "webhook missing signature -> 401 (CSRF auto-exempt)")
    valid = http_post(port, "/webhooks/billing", body: hook_body, headers: { "Content-Type" => "application/json", "X-Sokuryu-Timestamp" => ts.to_s, "X-Sokuryu-Signature" => sig })
    assert_eq(valid.code.to_i, 200, "webhook valid signature -> 200")
    assert_eq(JSON.parse(valid.body)["ok"], true, "webhook JSON ok")
    replay = http_post(port, "/webhooks/billing", body: hook_body, headers: { "Content-Type" => "application/json", "X-Sokuryu-Timestamp" => ts.to_s, "X-Sokuryu-Signature" => sig })
    assert_eq(replay.code.to_i, 401, "webhook replay -> 401")
    tampered = http_post(port, "/webhooks/billing", body: "#{hook_body}x", headers: { "Content-Type" => "application/json", "X-Sokuryu-Timestamp" => ts.to_s, "X-Sokuryu-Signature" => sig })
    assert_eq(tampered.code.to_i, 401, "webhook tampered body -> 401")
    stale_ts = ts - 600
    stale_sig = "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", billing_secret, "#{stale_ts}.#{hook_body}")}"
    stale = http_post(port, "/webhooks/billing", body: hook_body, headers: { "Content-Type" => "application/json", "X-Sokuryu-Timestamp" => stale_ts.to_s, "X-Sokuryu-Signature" => stale_sig })
    assert_eq(stale.code.to_i, 401, "webhook stale timestamp -> 401")
    puts "  401 missing/replay/tamper/stale, 200 valid: ok"

    puts "== T7C 5. signed outbound webhook =="
    order_body = JSON.generate({ order: "ord_1", amount: 7 })
    notify = http_post(port, "/notify", body: order_body, headers: { "Content-Type" => "application/json" })
    assert_eq(notify.code.to_i, 200, "POST /notify status")
    received_a = Timeout.timeout(8) { a_queue.pop }
    assert_contains(received_a[:body], order_body, "outbound webhook body")
    assert_eq(received_a[:headers]["x-sokuryu-event"], "order.paid", "outbound X-Sokuryu-Event")
    out_ts = received_a[:headers]["x-sokuryu-timestamp"].to_i
    assert_true((Time.now.to_i - out_ts).abs < 15, "outbound timestamp fresh")
    want_sig = "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", partner_secret, "#{out_ts}.#{order_body}")}"
    assert_eq(received_a[:headers]["x-sokuryu-signature"], want_sig, "outbound HMAC signature")
    puts "  event/timestamp/hmac verified at receiver A: ok"

    puts "== T7C 6. live Web Push VAPID ES256 + aes128gcm decrypt =="
    notification = JSON.generate({ title: "Hello", body: "world", tag: "t7c" })
    endpoint = "http://127.0.0.1:#{b_port}/push/#{SecureRandom.hex(4)}"
    push = http_post(port, "/push", body: notification, headers: { "Content-Type" => "application/json", "X-Push-Endpoint" => endpoint, "X-Push-P256dh" => ua_public_b64, "X-Push-Auth" => ua_auth_b64 })
    assert_eq(push.code.to_i, 200, "POST /push status")
    received_b = Timeout.timeout(8) { b_queue.pop }
    assert_eq(received_b[:headers]["content-encoding"], "aes128gcm", "push Content-Encoding")
    assert_eq(received_b[:headers]["ttl"], "3600", "push TTL")
    authorization = received_b[:headers]["authorization"].to_s
    assert_true(authorization.start_with?("vapid t="), "push Authorization vapid scheme")
    assert_contains(authorization, ", k=", "push Authorization includes k=")
    jwt = authorization[/\Avapid t=([^,]+), k=(.+)\z/, 1]
    key_b64 = authorization[/\Avapid t=([^,]+), k=(.+)\z/, 2]
    fail_test("malformed vapid authorization") if jwt.nil? || key_b64.nil?
    header_b64, payload_b64, sig_b64 = jwt.split(".")
    assert_eq(JSON.parse(b64url_decode(header_b64))["alg"], "ES256", "VAPID JWT alg")
    assert_eq(JSON.parse(b64url_decode(header_b64))["typ"], "JWT", "VAPID JWT typ")
    payload = JSON.parse(b64url_decode(payload_b64))
    assert_eq(payload["sub"], "mailto:ops@example.test", "VAPID JWT subject")
    assert_eq(payload["aud"], "http://127.0.0.1:#{b_port}", "VAPID JWT audience")
    assert_true(payload["exp"].to_i > Time.now.to_i, "VAPID JWT expiry in future")
    assert_eq(b64url_decode(key_b64), vapid_public_octets, "VAPID k= public key")
    assert_true(vapid_key.verify("SHA256", raw_signature_to_der(b64url_decode(sig_b64)), "#{header_b64}.#{payload_b64}"), "VAPID ES256 signature")
    push_body = received_b[:body].b
    assert_true(push_body.bytesize > 86, "push body has RFC 8188 header + ciphertext")
    salt = push_body[0, 16]
    rs = push_body[16, 4].unpack1("N")
    idlen = push_body.getbyte(20)
    as_pub = push_body[21, 65]
    assert_eq(rs, 4096, "RFC 8188 record size")
    assert_eq(idlen, 65, "RFC 8188 key id length")
    assert_eq(as_pub.getbyte(0), 0x04, "RFC 8188 ephemeral key uncompressed")
    shared = ua_key.dh_compute_key(ec_point(as_pub))
    ikm = OpenSSL::KDF.hkdf(shared, salt: ua_auth_secret, info: "WebPush: info\x00".b + ua_public_octets + as_pub, length: 32, hash: "SHA256")
    cek = OpenSSL::KDF.hkdf(ikm, salt: salt, info: "Content-Encoding: aes128gcm\x00".b, length: 16, hash: "SHA256")
    nonce = OpenSSL::KDF.hkdf(ikm, salt: salt, info: "Content-Encoding: nonce\x00".b, length: 12, hash: "SHA256")
    ciphertext = push_body[86..]
    assert_eq(ciphertext.bytesize, notification.bytesize + 1 + 16, "aes128gcm ciphertext length")
    decipher = OpenSSL::Cipher.new("aes-128-gcm").decrypt
    decipher.key = cek
    decipher.iv = nonce
    decipher.auth_tag = ciphertext[-16, 16]
    decipher.auth_data = ""
    plaintext = decipher.update(ciphertext[0...-16]) + decipher.final
    plaintext = plaintext.byteslice(0, plaintext.bytesize - 1) if plaintext.end_with?("\x02")
    assert_eq(plaintext, notification, "decrypted Web Push plaintext")
    puts "  VAPID JWT verified; aes128gcm payload decrypted byte-for-byte: ok"
  ensure
    sse&.close
    stop_process(pid, wait_thr)
    [a_server, b_server].compact.each do |server|
      server.close
    rescue IOError, SystemCallError
      nil
    end
    [a_thread, b_thread].compact.each(&:kill)
    io.each do |handle|
      handle.close unless handle.closed?
    rescue IOError, SystemCallError
      nil
    end
  end
  puts
  puts "PASS: sokuryu e2e_t7c_realtime (#{$checks} checks, 0 skips)"
end
