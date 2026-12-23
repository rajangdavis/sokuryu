#!/usr/bin/env ruby
# frozen_string_literal: true

# Offline E2E + live r2r-check executable oracle for Wave T10B:
# legacy port inspection (Rails + Laravel), boundary honesty, terminal-escape
# sanitization, porting skill packs (verify + tamper + --force), and MCP resources.
# Usage: ruby sokuryu/test/e2e_t10_port.rb <sokuryu_bin> <r2r_bin>

require "fileutils"
require "json"
require "open3"
require "timeout"
require "tmpdir"
require_relative "skill_oracle_helper"
require_relative "e2e_t10_port_cases"

USAGE = "usage: ruby sokuryu/test/e2e_t10_port.rb <sokuryu_bin> <r2r_bin>"

$checks = 0

def fail_test(message)
  warn "FAIL: #{message}"
  exit 1
end

def assert_true(condition, label)
  fail_test(label) unless condition
  $checks += 1
end

def assert_false(condition, label)
  fail_test(label) if condition
  $checks += 1
end

def assert_eq(got, want, label)
  assert_true(got == want, "#{label}: expected #{want.inspect}, got #{got.inspect}")
end

def assert_contains(text, needle, label)
  assert_true(text.to_s.include?(needle), "#{label}: missing #{needle.inspect}")
end

def assert_not_contains(text, needle, label)
  assert_false(text.to_s.include?(needle), "#{label}: unexpectedly contained #{needle.inspect}")
end

def run_ok(label, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  unless status.success?
    fail_test("#{label} failed (exit #{status.exitstatus})\nCMD: #{cmd.join(' ')}\nSTDOUT:\n#{out}\nSTDERR:\n#{err}")
  end
  $checks += 1
  [out, err]
end

def run_fail(label, *cmd, env: {})
  out, err, status = Open3.capture3(env, *cmd)
  fail_test("#{label} unexpectedly succeeded\nSTDOUT:\n#{out}\nSTDERR:\n#{err}") if status.success?
  $checks += 1
  [out, err]
end

def write_file(root, rel, body)
  path = File.join(root, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, body)
end

def check_rbst_oracle(r2r_bin, tmp, label, rbst_source)
  app_dir = File.join(tmp, "oracle_#{label}")
  app_file = File.join(app_dir, "config", "application.rbst")
  write_file(app_dir, "config/application.rbst", "#{rbst_source}\n")
  run_ok("r2r check #{label}", r2r_bin, "check", app_file)
end


def build_rails_devise_repo(root)
  write_file(root, "Gemfile", <<~GEMFILE)
    source "https://rubygems.org"
    gem "rails", "~> 8.0"
    gem "pg"
    gem "devise"
    gem "sidekiq"
    gem "turbo-rails"
  GEMFILE
  write_file(root, "config/routes.rb", <<~RB)
    Rails.application.routes.draw do
      root to: "pages#home"
      get "/up", to: "health#up"
      get "/health", to: "health#show"
      get "/logout", to: "sessions#destroy"
      resources :posts
      post "/posts/:id/publish", to: "posts#publish"
      devise_for :users
      namespace :admin do resources :users end
    end
  RB
  write_file(root, "db/schema.rb", <<~RB)
    ActiveRecord::Schema.define(version: 2024_01_01_000000) do
      create_table "posts", force: :cascade do |t|
        t.string "title"
      end
      create_table "users", force: :cascade do |t|
        t.string "email"
      end
    end
  RB
  write_file(root, "db/migrate/001_create_posts.rb", "class CreatePosts < ActiveRecord::Migration[8.0]; end\n")
  write_file(root, "app/models/post.rb", "class Post < ApplicationRecord\nend\n")
  # Stray has_secure_password alongside Devise must still resolve to :rails_cookie (NOT :rails8).
  write_file(root, "app/models/user.rb", "class User < ApplicationRecord\n  has_secure_password\nend\n")
  write_file(root, "app/models/concerns/searchable.rb", "module Searchable\nend\n")
  write_file(root, "app/controllers/posts_controller.rb", "class PostsController < ApplicationController\nend\n")
  write_file(root, "app/controllers/health_controller.rb", "class HealthController < ApplicationController\nend\n")
  write_file(root, "app/controllers/concerns/trackable.rb", "module Trackable\nend\n")
  write_file(root, "app/views/posts/index.html.erb", "<h1>Posts</h1>\n")
  write_file(root, "app/views/posts/.keep", "")
  write_file(root, "app/jobs/digest_job.rb", "class DigestJob < ApplicationJob\nend\n")
end

def build_rails8_repo(root)
  write_file(root, "Gemfile", <<~GEMFILE)
    source "https://rubygems.org"
    gem "rails", "~> 8.0"
    gem "sqlite3"
  GEMFILE
  write_file(root, "config/routes.rb", <<~RB)
    Rails.application.routes.draw do
      root to: "pages#home"
      get "/up", to: "health#up"
    end
  RB
  write_file(root, "app/controllers/concerns/authentication.rb", "module Authentication\nend\n")
  write_file(root, "app/controllers/pages_controller.rb", "class PagesController < ApplicationController\nend\n")
  write_file(root, "app/models/session.rb", "class Session < ApplicationRecord\nend\n")
  write_file(root, "app/models/user.rb", "class User < ApplicationRecord\n  has_secure_password\nend\n")
end

def build_laravel_sanctum_repo(root)
  write_file(root, "composer.json", <<~JSON)
    {
      "require": {
        "laravel/framework": "^11.0",
        "laravel/sanctum": "^4.0"
      },
      "require-dev": {
        "phpunit/phpunit": "^11.0",
        "laravel/dusk": "^8.0",
        "laravel/telescope": "^5.0"
      }
    }
  JSON
  write_file(root, ".env", "APP_NAME=legacy\nDB_CONNECTION=mysql\n")
  write_file(root, "routes/web.php", <<~PHP)
    <?php

    use Illuminate\Support\Facades\Route;

    Route::get('/', [HomeController::class, 'index']);
    Route::get('/up', fn () => 'ok');
    Route::get('/logout', [AuthController::class, 'logout']);
    Route::resource('posts', PostController::class);
    Route::post('/posts/{post}/publish', [PostController::class, 'publish']);
    Route::prefix('v1')->group(function () {
        Route::get('/orders', [OrderController::class, 'index']);
        Route::resource('items', ItemController::class);
    });
    Route::middleware('auth')->group(function () {
        Route::get('/settings', [SettingsController::class, 'edit']);
    });
  PHP
  write_file(root, "routes/channels.php", <<~PHP)
    <?php

    use Illuminate\Support\Facades\Broadcast;

    Broadcast::channel('orders.{orderId}', fn ($user, $orderId) => true);
  PHP
  write_file(root, "database/migrations/2024_01_01_000000_create_posts.php", <<~PHP)
    <?php
    Schema::create('posts', function ($table) {
    });
  PHP
  write_file(root, "app/Models/Post.php", "<?php\nclass Post extends Model {}\n")
  write_file(root, "app/Models/User.php", "<?php\nclass User extends Model {}\n")
  write_file(root, "app/Http/Controllers/PostController.php", "<?php\nclass PostController {}\n")
  write_file(root, "app/Http/Controllers/HomeController.php", "<?php\nclass HomeController {}\n")
  write_file(root, "app/Jobs/SendDigest.php", "<?php\nclass SendDigest {}\n")
  write_file(root, "app/Policies/PostPolicy.php", "<?php\nclass PostPolicy {}\n")
  write_file(root, "resources/views/posts/index.blade.php", "<h1>Posts</h1>\n")
end

def build_laravel_breeze_repo(root)
  write_file(root, "composer.json", <<~JSON)
    {
      "require": {
        "laravel/framework": "^11.0",
        "laravel/fortify": "^1.0"
      },
      "require-dev": {
        "laravel/breeze": "^2.0",
        "phpunit/phpunit": "^11.0",
        "laravel/telescope": "^5.0"
      }
    }
  JSON
  write_file(root, "routes/web.php", <<~PHP)
    <?php
    Route::get('/up', fn () => 'ok');
  PHP
  write_file(root, "app/Models/User.php", "<?php\nclass User {}\n")
end

def build_hostile_ansi_repo(root)
  write_file(root, "config/routes.rb", <<~RB)
    Rails.application.routes.draw do
      get "/bad\x1b[31mroute", to: "bad#show"
    end
  RB
  write_file(root, "app/models/evil_\x1b[31m_model.rb", "class EvilModel < ApplicationRecord\nend\n")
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
      fail_test("MCP server closed stdout while waiting for #{method}") if line.nil?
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

def with_mcp(env, dir)
  wait_thread = nil
  Open3.popen3(env, $sokuryu_bin, "mcp", chdir: dir) do |stdin, stdout, stderr, wait|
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

abort USAGE if ARGV.length < 2

$sokuryu_bin = File.expand_path(ARGV[0].to_s)
r2r_bin = File.expand_path(ARGV[1].to_s)
assert_true(File.executable?($sokuryu_bin), "sokuryu binary exists")
assert_true(File.executable?(r2r_bin), "r2r binary exists")
base_env = { "R2R_BIN" => r2r_bin }

Dir.mktmpdir("sokuryu-e2e-t10-") do |tmp|
  rails_dir = File.join(tmp, "legacy_rails")
  rails8_dir = File.join(tmp, "rails8_app")
  laravel_dir = File.join(tmp, "legacy_laravel")
  laravel_breeze_dir = File.join(tmp, "laravel_breeze")
  empty_dir = File.join(tmp, "empty_repo")
  hostile_dir = File.join(tmp, "hostile_ansi")

  build_rails_devise_repo(rails_dir)
  build_rails8_repo(rails8_dir)
  build_laravel_sanctum_repo(laravel_dir)
  build_laravel_breeze_repo(laravel_breeze_dir)
  FileUtils.mkdir_p(empty_dir)
  build_hostile_ansi_repo(hostile_dir)

  puts "== T10 1. sokuryu port inspect rails (Devise + concerns + namespace + r2r check oracle) =="
  rails_text, = run_ok("port inspect rails", $sokuryu_bin, "port", "inspect", "rails", rails_dir, env: base_env)
  assert_contains(rails_text, "Port inspection: rails", "rails text header")
  assert_contains(rails_text, "GET /", "rails root route")
  assert_contains(rails_text, "GET /up", "rails /up route")
  assert_contains(rails_text, "RESOURCES /posts", "rails posts resource")
  assert_contains(rails_text, "RESOURCES /admin/users", "rails namespaced admin users resource")
  assert_contains(rails_text, "namespace:admin", "rails admin namespace container")
  assert_contains(rails_text, 'proxy_fallback "http://127.0.0.1:3000"', "rails proxy fallback")
  assert_contains(rails_text, 'legacy_session :rails_cookie, cookie: "_legacy_rails_session"', "rails devise cookie session")
  assert_not_contains(rails_text, "legacy_session :rails8", "devise + has_secure_password must not emit :rails8")
  assert_contains(rails_text, "existing_db: true", "rails existing db")

  rails_json_out, = run_ok("port inspect rails json", $sokuryu_bin, "port", "inspect", "rails", rails_dir, "--format", "json", env: base_env)
  rails = JSON.parse(rails_json_out)
  rails_inv = rails["inventory"]
  assert_eq(rails["substrate"], "rails", "rails json substrate")
  assert_eq(rails_inv["signals"]["database"], "postgres", "rails json database signal")
  assert_true(rails_inv["routes"].include?("GET /"), "rails root to: pages#home -> GET /")
  assert_true(rails_inv["routes"].include?("RESOURCES /admin/users"), "rails inline namespace prefixes /admin/users")
  assert_false(rails_inv["routes"].include?("RESOURCES /users"), "rails namespace does not emit unprefixed /users")
  assert_true(rails_inv["signals"]["auth"].include?("devise"), "rails devise_for detected in auth signals")
  assert_true(rails_inv["containers"].include?("devise:users"), "rails devise_for container recorded")
  assert_true(rails_inv["routes"].include?("DEVISE /users"), "rails devise_for route recorded")
  assert_true(rails_inv["models"].include?("post") && rails_inv["models"].include?("user"), "rails models include post and user")
  assert_false(rails_inv["models"].include?("searchable"), "rails app/models/concerns excluded from models")
  assert_true(rails_inv["controllers"].include?("posts_controller"), "rails controllers include posts_controller")
  assert_false(rails_inv["controllers"].include?("trackable"), "rails app/controllers/concerns excluded from controllers")
  assert_eq(rails_inv["views"], 1, "rails .keep excluded from view count")
  assert_true(rails_inv["tables"].include?("posts"), "rails json tables include posts")
  assert_contains(rails["starter_rbst"], 'legacy_session :rails_cookie, cookie: "_legacy_rails_session"', "rails starter devise session")
  assert_not_contains(rails["starter_rbst"], "legacy_session :rails8", "rails starter devise must not emit :rails8")
  assert_true(rails["roi_ranking"]["high"].any? { |item| item["name"] == "GET /up" }, "rails ROI high includes GET /up")
  assert_false(rails["roi_ranking"]["high"].any? { |item| item["name"] == "GET /logout" }, "rails ROI high excludes destructive GET /logout")
  assert_true(rails["roi_ranking"]["medium"].any? { |item| item["name"] == "GET /logout" }, "rails ROI medium holds destructive GET /logout")
  check_rbst_oracle(r2r_bin, tmp, "rails_devise", rails["starter_rbst"])
  puts "  Rails Devise inventory, scanner precision, ROI, and live r2r check oracle: ok"

  puts "== T10 2. sokuryu port inspect rails (pure Rails 8 auth + r2r check oracle) =="
  rails8_json_out, = run_ok("port inspect rails8 json", $sokuryu_bin, "port", "inspect", "rails", rails8_dir, "--format", "json", env: base_env)
  rails8 = JSON.parse(rails8_json_out)
  assert_true(rails8["inventory"]["signals"]["auth"].include?("rails8_native_auth"), "rails8 native auth detected")
  assert_false(rails8["inventory"]["signals"]["auth"].include?("devise"), "rails8 has no devise")
  assert_false(rails8["inventory"]["controllers"].include?("authentication"), "rails8 authentication concern excluded from controllers")
  assert_contains(rails8["starter_rbst"], "legacy_session :rails8", "rails8 starter emits :rails8")
  assert_not_contains(rails8["starter_rbst"], "legacy_session :rails_cookie", "rails8 starter does not emit :rails_cookie")
  check_rbst_oracle(r2r_bin, tmp, "rails8_native", rails8["starter_rbst"])
  puts "  Rails 8 native auth starter and live r2r check oracle: ok"

  puts "== T10 3. sokuryu port inspect laravel (Sanctum + Breeze-only + r2r check oracle) =="
  laravel_text, = run_ok("port inspect laravel", $sokuryu_bin, "port", "inspect", "laravel", laravel_dir, env: base_env)
  assert_contains(laravel_text, "Port inspection: laravel", "laravel text header")
  assert_contains(laravel_text, "database: mysql", "laravel database signal")
  assert_contains(laravel_text, "prefix:v1", "laravel prefix:v1 container")
  assert_contains(laravel_text, "GET /v1/orders", "laravel prefixed GET /v1/orders")
  assert_contains(laravel_text, "RESOURCES /v1/items", "laravel prefixed RESOURCES /v1/items")
  assert_contains(laravel_text, 'proxy_fallback "http://127.0.0.1:8000"', "laravel proxy fallback")
  assert_contains(laravel_text, "legacy_session :laravel_sanctum", "laravel sanctum session")

  laravel_json_out, = run_ok("port inspect laravel json", $sokuryu_bin, "port", "inspect", "laravel", laravel_dir, "--format", "json", env: base_env)
  laravel = JSON.parse(laravel_json_out)
  laravel_inv = laravel["inventory"]
  assert_eq(laravel["substrate"], "laravel", "laravel json substrate")
  assert_eq(laravel_inv["signals"]["database"], "mysql", "laravel json database signal")
  assert_true(laravel_inv["signals"]["auth"].include?("sanctum"), "laravel json auth signal includes sanctum")
  assert_true(laravel_inv["routes"].include?("GET /v1/orders"), "laravel Route::prefix('v1') prefixes /v1/orders")
  assert_true(laravel_inv["routes"].include?("RESOURCES /v1/items"), "laravel Route::prefix('v1') prefixes /v1/items")
  assert_false(laravel_inv["routes"].include?("GET /orders"), "laravel does not emit unprefixed /orders")
  assert_false(laravel_inv["routes"].include?("RESOURCES /items"), "laravel does not emit unprefixed /items")
  assert_true(laravel_inv["channels"].include?("orders.{orderId}"), "laravel routes/channels.php populates channels")
  assert_eq(laravel_inv["dynamic_flags"], [], "laravel require-dev packages excluded from dynamic_flags")
  laravel_warnings = laravel["boundary_warnings"].join("\n").downcase
  %w[phpunit dusk telescope].each do |dev_pkg|
    assert_not_contains(laravel_warnings, dev_pkg, "laravel require-dev #{dev_pkg} not in boundary_warnings")
  end
  assert_true(laravel_inv["tables"].include?("posts"), "laravel json tables include posts")
  assert_true(laravel["roi_ranking"]["high"].any? { |item| item["name"] == "GET /up" }, "laravel ROI high includes GET /up")
  assert_false(laravel["roi_ranking"]["high"].any? { |item| item["name"] == "GET /logout" }, "laravel ROI high excludes destructive GET /logout")
  assert_contains(laravel["starter_rbst"], "legacy_session :laravel_sanctum", "laravel sanctum starter session")
  check_rbst_oracle(r2r_bin, tmp, "laravel_sanctum", laravel["starter_rbst"])

  breeze_json_out, = run_ok("port inspect laravel breeze json", $sokuryu_bin, "port", "inspect", "laravel", laravel_breeze_dir, "--format", "json", env: base_env)
  breeze = JSON.parse(breeze_json_out)
  assert_true(breeze["inventory"]["signals"]["auth"].include?("breeze"), "breeze auth detected")
  assert_true(breeze["inventory"]["signals"]["auth"].include?("fortify"), "fortify auth detected")
  assert_false(breeze["inventory"]["signals"]["auth"].include?("sanctum"), "breeze-only has no sanctum")
  assert_eq(breeze["inventory"]["dynamic_flags"], [], "breeze-only require-dev packages excluded from dynamic_flags")
  assert_not_contains(breeze["starter_rbst"], "legacy_session :laravel_sanctum", "breeze-only must not emit :laravel_sanctum")
  assert_contains(breeze["starter_rbst"], "# legacy_session:", "breeze-only emits honest session comment")
  check_rbst_oracle(r2r_bin, tmp, "laravel_breeze", breeze["starter_rbst"])
  puts "  Laravel Sanctum + Breeze-only scanners, require-dev exclusion, and live r2r check oracles: ok"

  puts "== T10 4. All SKILL.md ruby/rbst code blocks live r2r check oracle =="
  skills_dir = File.expand_path("../skills", __dir__)
  skill_oracle = SkillOracleHelper.verify_all_skills(r2r_bin, tmp, skills_dir)
  puts "  #{skill_oracle[:skills]} SKILL.md files, #{skill_oracle[:blocks]}/#{skill_oracle[:blocks]} fenced ruby/rbst blocks pass live r2r check: ok"

  puts "== T10 5. boundary honesty, empty dir, ANSI escape sanitization, and negative CLI paths =="
  empty_rails_text, = run_ok("port inspect empty rails text", $sokuryu_bin, "port", "inspect", "rails", empty_dir, env: base_env)
  assert_not_contains(empty_rails_text, "No dynamic metaprogramming or mounted engines detected", "empty rails text omits false clean-bill warning")
  assert_contains(empty_rails_text, "No rails application files detected", "empty rails text emits honest empty warning")

  empty_rails_json_out, = run_ok("port inspect empty rails json", $sokuryu_bin, "port", "inspect", "rails", empty_dir, "--format", "json", env: base_env)
  empty_rails = JSON.parse(empty_rails_json_out)
  assert_false(empty_rails["boundary_warnings"].any? { |w| w.include?("No dynamic metaprogramming") }, "empty rails json omits false clean-bill warning")
  assert_true(empty_rails["boundary_warnings"].any? { |w| w.include?("No rails application files detected") }, "empty rails json includes honest empty warning")

  empty_laravel_json_out, = run_ok("port inspect empty laravel json", $sokuryu_bin, "port", "inspect", "laravel", empty_dir, "--format", "json", env: base_env)
  empty_laravel = JSON.parse(empty_laravel_json_out)
  assert_false(empty_laravel["boundary_warnings"].any? { |w| w.include?("No dynamic metaprogramming") }, "empty laravel json omits false clean-bill warning")
  assert_true(empty_laravel["boundary_warnings"].any? { |w| w.include?("No laravel application files detected") }, "empty laravel json includes honest empty warning")

  hostile_text, = run_ok("port inspect hostile ansi text", $sokuryu_bin, "port", "inspect", "rails", hostile_dir, env: base_env)
  assert_not_contains(hostile_text, "\x1b", "hostile ANSI escape sequences stripped/escaped in text output")
  hostile_json_out, = run_ok("port inspect hostile ansi json", $sokuryu_bin, "port", "inspect", "rails", hostile_dir, "--format", "json", env: base_env)
  hostile_parsed = JSON.parse(hostile_json_out)
  assert_eq(hostile_parsed["substrate"], "rails", "hostile ANSI json parses cleanly")

  out, err = run_fail("port inspect missing dir", $sokuryu_bin, "port", "inspect", "rails", File.join(tmp, "missing_repo"), env: base_env)
  assert_contains("#{out}\n#{err}", "does not exist", "missing directory error")

  out, err = run_fail("port inspect django", $sokuryu_bin, "port", "inspect", "django", rails_dir, env: base_env)
  combined = "#{out}\n#{err}"
  assert_contains(combined, "rails", "invalid substrate lists rails")
  assert_contains(combined, "laravel", "invalid substrate lists laravel")

  out, err = run_fail("skills list bad pack", $sokuryu_bin, "skills", "list", "--pack", "bogus", env: base_env)
  combined = "#{out}\n#{err}"
  assert_contains(combined, "core", "invalid list --pack mentions core")
  assert_contains(combined, "porting", "invalid list --pack mentions porting")

  out, err = run_fail("skills install bad pack", $sokuryu_bin, "skills", "install", "--pack", "bogus", "--agent", "opencode", "--project", "--dir", tmp, env: base_env)
  combined = "#{out}\n#{err}"
  assert_contains(combined, "core", "invalid install --pack mentions core")
  assert_contains(combined, "porting", "invalid install --pack mentions porting")
  puts "  empty dir honesty, ANSI escaping, and negative CLI paths: ok"

  puts "== T10 6. porting skill pack install, verify, tamper failure, and --force recovery =="
  porting_out, = run_ok("skills list porting", $sokuryu_bin, "skills", "list", "--pack", "porting", "--format", "json", env: base_env)
  porting_names = JSON.parse(porting_out).map { |skill| skill["name"] }.sort
  assert_eq(porting_names, %w[port-laravel port-rails], "porting pack exact skill set")

  core_out, = run_ok("skills list core", $sokuryu_bin, "skills", "list", "--pack", "core", "--format", "json", env: base_env)
  core_names = JSON.parse(core_out).map { |skill| skill["name"] }.sort
  assert_eq(core_names, %w[sokuryu-app sokuryu-packs sokuryu-verify], "core pack exact skill set")

  all_out, = run_ok("skills list all", $sokuryu_bin, "skills", "list", "--pack", "all", "--format", "json", env: base_env)
  all_names = JSON.parse(all_out).map { |skill| skill["name"] }.sort
  assert_eq(all_names, %w[port-laravel port-rails sokuryu-app sokuryu-packs sokuryu-verify], "all pack exact skill set")

  install_root = File.join(tmp, "skills_project")
  FileUtils.mkdir_p(install_root)
  run_ok("skills install porting", $sokuryu_bin, "skills", "install", "--pack", "porting", "--agent", "opencode", "--project", "--dir", install_root, env: base_env)
  verify_out, = run_ok("skills verify porting", $sokuryu_bin, "skills", "verify", "--pack", "porting", "--agent", "opencode", "--project", "--dir", install_root, env: base_env)
  assert_contains(verify_out, "verified 2 Sokuryu skill file(s)", "porting verify count")
  %w[port-rails port-laravel].each do |name|
    installed = File.join(install_root, ".opencode", "skills", name, "SKILL.md")
    canonical = File.expand_path("../skills/#{name}/SKILL.md", __dir__)
    assert_true(File.file?(installed), "installed #{name}/SKILL.md")
    assert_true(File.binread(installed) == File.binread(canonical), "#{name}/SKILL.md is byte-identical to the repo copy")
  end

  tampered_skill = File.join(install_root, ".opencode", "skills", "port-rails", "SKILL.md")
  File.write(tampered_skill, "# tampered port-rails skill\n")
  out, err = run_fail("skills verify fails after tampering", $sokuryu_bin, "skills", "verify", "--pack", "porting", "--agent", "opencode", "--project", "--dir", install_root, env: base_env)
  assert_contains("#{out}\n#{err}", "DRIFT", "tampered port-rails triggers DRIFT failure")

  out, err = run_fail("skills install refuses overwrite without --force", $sokuryu_bin, "skills", "install", "--pack", "porting", "--agent", "opencode", "--project", "--dir", install_root, env: base_env)
  assert_contains("#{out}\n#{err}", "--force", "refused overwrite hints --force")

  run_ok("skills install porting --force", $sokuryu_bin, "skills", "install", "--pack", "porting", "--agent", "opencode", "--project", "--dir", install_root, "--force", env: base_env)
  verify_after, = run_ok("skills verify porting after --force", $sokuryu_bin, "skills", "verify", "--pack", "porting", "--agent", "opencode", "--project", "--dir", install_root, env: base_env)
  assert_contains(verify_after, "verified 2 Sokuryu skill file(s)", "porting verify passes after --force")
  canonical_rails = File.expand_path("../skills/port-rails/SKILL.md", __dir__)
  assert_true(File.binread(tampered_skill) == File.binread(canonical_rails), "port-rails/SKILL.md restored byte-identically after --force")
  puts "  skill pack exact sets, install, verify, tamper failure, and --force restore: ok"

  puts "== T10 7. MCP portfolio skill resources =="
  mcp_env = base_env.merge(
    "SOKURYU_AUTH_SECRET" => "sokuryu-e2e-t10-secret-" + ("c" * 48),
    "SOKURYU_MCP_TOKEN" => nil
  )
  with_mcp(mcp_env, tmp) do |client|
    client.request("initialize", {
      "protocolVersion" => "2025-03-26",
      "capabilities" => {},
      "clientInfo" => { "name" => "sokuryu-e2e-t10", "version" => "0.1.0" },
    })
    client.notify("notifications/initialized")
    resources = client.request("resources/list")
    uris = resources.dig("result", "resources").map { |resource| resource["uri"] }
    %w[sokuryu://skills/port-rails sokuryu://skills/port-laravel].each do |uri|
      assert_true(uris.include?(uri), "resources/list includes #{uri}")
    end
    rails_resource = client.request("resources/read", { "uri" => "sokuryu://skills/port-rails" })
    rails_md = rails_resource.dig("result", "contents", 0, "text")
    assert_contains(rails_md, "name: port-rails", "port-rails resource frontmatter")
    assert_contains(rails_md, "# Porting a Rails App to Sokuryu", "port-rails resource body")
    laravel_resource = client.request("resources/read", { "uri" => "sokuryu://skills/port-laravel" })
    laravel_md = laravel_resource.dig("result", "contents", 0, "text")
    assert_contains(laravel_md, "name: port-laravel", "port-laravel resource frontmatter")
    assert_contains(laravel_md, "# Porting a Laravel App to Sokuryu", "port-laravel resource body")
  end
  puts "  MCP resources/list + resources/read for both porting skills: ok"

  puts "== T10 8. port unit-test parity (11 former Rust unit cases via live CLI) =="
  run_port_unit_parity_cases(tmp, base_env)
  puts "  port unit parity across rails + laravel scanners, ROI, starter, and boundary honesty: ok"

  puts
  puts "PASS: sokuryu e2e_t10_port (#{$checks} checks, 0 skips)"
end
