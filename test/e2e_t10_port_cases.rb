# frozen_string_literal: true

require "fileutils"
require "json"

def run_port_unit_parity_cases(tmp, base_env)
  r2r_bin = base_env["R2R_BIN"]
  units = File.join(tmp, "units")
  FileUtils.mkdir_p(units)

  my_shop = File.join(units, "my_shop", "My-Shop\"! 2026")
  write_file(my_shop, "Gemfile", "source \"https://rubygems.org\"\ngem \"rails\"\ngem \"mysql2\"\ngem \"devise\"\n")
  write_file(my_shop, "app/models/user.rb", "class User < ApplicationRecord\n  has_secure_password\nend\n")
  write_file(my_shop, "app/models/session.rb", "class Session < ApplicationRecord\nend\n")
  my_out, = run_ok("units starter rails mysql", $sokuryu_bin, "port", "inspect", "rails", my_shop, "--format", "json", env: base_env)
  my = JSON.parse(my_out)["starter_rbst"]
  assert_contains(my, 'application "my_shop_2026", version: "0.1.0" do', "unit starter rails app slug")
  assert_contains(my, "set :rust, :none", "unit starter rails rust none")
  assert_contains(my, 'database :mysql, env: "DATABASE_URL", existing_db: true', "unit starter rails mysql url")
  assert_not_contains(my, "path:", "unit starter rails mysql omits sqlite path")
  assert_contains(my, 'legacy_session :rails_cookie, cookie: "_my_shop_2026_session"', "unit starter rails devise cookie precedence")
  assert_not_contains(my, "legacy_session :rails8", "unit starter rails devise beats rails8")
  assert_contains(my, 'render plain: "ok", status: :ok', "unit starter rails up route")
  check_rbst_oracle(r2r_bin, tmp, "units_my_shop", my)

  legacy = File.join(units, "legacy", "---")
  write_file(legacy, "Gemfile", "gem \"bcrypt\"\ngem \"jwt\"\n")
  write_file(legacy, "app/models/api_key.rb", "class ApiKey\n  has_secure_password\nend\n")
  legacy_out, = run_ok("units starter legacy app name", $sokuryu_bin, "port", "inspect", "rails", legacy, "--format", "json", env: base_env)
  legacy_starter = JSON.parse(legacy_out)["starter_rbst"]
  assert_contains(legacy_starter, 'application "legacy_app", version: "0.1.0" do', "unit starter empty slug -> legacy_app")
  assert_not_contains(legacy_starter, "legacy_session :rails_cookie", "unit starter bcrypt/jwt omits cookie session")
  assert_not_contains(legacy_starter, "legacy_session :rails8", "unit starter bcrypt/jwt omits rails8")

  shop = File.join(units, "shop", "99shop")
  write_file(shop, "composer.json", '{"require":{"laravel/framework":"^11.0","laravel/fortify":"^1.0"},"require-dev":{"laravel/breeze":"^2.0"}}')
  write_file(shop, "routes/web.php", "<?php\nRoute::get('/up', fn () => 'ok');\n")
  shop_out, = run_ok("units starter laravel digit slug", $sokuryu_bin, "port", "inspect", "laravel", shop, "--format", "json", env: base_env)
  shop_starter = JSON.parse(shop_out)["starter_rbst"]
  assert_contains(shop_starter, 'application "app_99shop", version: "0.1.0" do', "unit starter laravel digit prefix")
  assert_contains(shop_starter, 'database :sqlite, path: "db/development.sqlite3", env: "DATABASE_PATH", existing_db: true', "unit starter laravel sqlite path")
  assert_not_contains(shop_starter, "legacy_session :laravel_sanctum", "unit starter breeze-only omits sanctum")
  assert_contains(shop_starter, "proxy_fallback", "unit starter laravel proxy fallback")

  roi = File.join(units, "roi")
  write_file(roi, "config/routes.rb", <<~'RB')
    Rails.application.routes.draw do
      get "/up", to: "health#up"
      get "/about", to: "pages#about"
      get "/users/:id", to: "users#show"
      get "/posts/:id", to: "posts#show"
      get "/logout", to: "sessions#destroy"
      get "/sign_out", to: "sessions#out"
      get "/items/destroy", to: "items#destroy"
      get "/items/delete", to: "items#delete"
      post "/orders", to: "orders#create"
      devise_for :users
    end
  RB
  roi_out, = run_ok("units roi split", $sokuryu_bin, "port", "inspect", "rails", roi, "--format", "json", env: base_env)
  ranking = JSON.parse(roi_out)["roi_ranking"]
  assert_true(ranking["high"].any? { |i| i["name"] == "GET /up" && i["reason"].include?("API/health") }, "unit roi high health")
  assert_true(ranking["high"].any? { |i| i["name"] == "GET /about" && i["reason"].include?("static GET leaf") }, "unit roi high static leaf")
  %w[GET\ /logout GET\ /sign_out GET\ /items/destroy GET\ /items/delete GET\ /users/:id GET\ /posts/:id].each do |bad|
    assert_false(ranking["high"].any? { |i| i["name"] == bad }, "unit roi high excludes #{bad}")
    assert_true(ranking["medium"].any? { |i| i["name"] == bad }, "unit roi medium holds #{bad}")
  end
  assert_true(ranking["defer"].any? { |i| i["name"] == "DEVISE /users" }, "unit roi defer devise")

  dom = File.join(units, "domain")
  write_file(dom, "routes/web.php", "<?php\nRoute::domain('admin.example.com')->group(function () {\n    Route::get('/panel', 'AdminController@index');\n});\nRoute::get('/bad\x1b[31mroute', 'BadController@show');\nRoute::get('/sep\u2028line', 'SepController@show');\n")
  write_file(dom, "routes/api.php", "x" * (2 * 1024 * 1024 + 16))
  FileUtils.mkdir_p(File.join(dom, "app/Models"))
  File.symlink("..", File.join(dom, "app/Models/loop"))
  dom_text, = run_ok("units boundary text", $sokuryu_bin, "port", "inspect", "laravel", dom, env: base_env)
  assert_not_contains(dom_text, "\x1b", "unit boundary escapes raw esc in text")
  assert_contains(dom_text, "\\x1b[31mroute", "unit boundary renders literal esc marker")
  assert_contains(dom_text, "2 file(s) skipped", "unit boundary counts skipped files")
  assert_contains(dom_text, "domain route: engine/edge surface stays behind proxy_fallback", "unit boundary domain route warning")
  assert_not_contains(dom_text, "No dynamic metaprogramming", "unit boundary omits false clean bill")
  dom_json_out, = run_ok("units boundary json", $sokuryu_bin, "port", "inspect", "laravel", dom, "--format", "json", env: base_env)
  dom_json = JSON.parse(dom_json_out)
  assert_contains(dom_json_out, "\\u2028", "unit boundary escapes json line separator")
  assert_true(dom_json["boundary_warnings"].any? { |w| w.include?("2 file(s) skipped") }, "unit boundary json skipped warning")

  rails_full = File.join(units, "rails_full")
  write_file(rails_full, "config/routes.rb", <<~'RB')
    Rails.application.routes.draw do
      root to: "pages#home" # home
      get "/health", to: "health#show"
      resources :posts, only: [:index, :show] do
        get "/preview", to: "posts#preview"
      end
      namespace :admin do
        get "/dashboard", to: "dash#show"
        resources :users
      end
      post "/api/orders", to: "orders#create"
      mount Sidekiq::Web => "/jobs"
    end
  RB
  write_file(rails_full, "db/schema.rb", "ActiveRecord::Schema.define do\n  create_table \"posts\" do |t|\n  end\n  create_table :users do |t|\n  end\nend\n")
  write_file(rails_full, "db/migrate/001_create_posts.rb", "class CreatePosts < ActiveRecord::Migration[7.1]\nend\n")
  write_file(rails_full, "db/migrate/002_create_users.rb", "class CreateUsers < ActiveRecord::Migration[7.1]\nend\n")
  write_file(rails_full, "app/models/post.rb", "class Post < ApplicationRecord\nend\n")
  write_file(rails_full, "app/models/user.rb", "class User < ApplicationRecord\n  has_secure_password\n  define_method(:label) { name }\nend\n")
  write_file(rails_full, "app/models/concerns/searchable.rb", "module Searchable\nend\n")
  write_file(rails_full, "app/controllers/posts_controller.rb", "class PostsController < ApplicationController\nend\n")
  write_file(rails_full, "app/controllers/concerns/trackable.rb", "module Trackable\nend\n")
  write_file(rails_full, "app/views/posts/index.html.erb", "<h1>Posts</h1>\n")
  write_file(rails_full, "app/views/posts/.keep", "")
  write_file(rails_full, "app/views/posts/.DS_Store", "junk")
  write_file(rails_full, "app/views/posts/logo.png", "png")
  write_file(rails_full, "app/jobs/report_job.rb", "class ReportJob\nend\n")
  write_file(rails_full, "app/mailers/user_mailer.rb", "class UserMailer\nend\n")
  write_file(rails_full, "app/channels/room_channel.rb", "class RoomChannel\nend\n")
  write_file(rails_full, "packs/billing/package.yml", "enforce_dependencies: true\n")
  write_file(rails_full, "Gemfile", "gem \"rails\"\ngem \"pg\"\ngem \"devise\"\ngem \"solid_queue\"\ngem \"turbo-rails\"\ngem \"activeadmin\"\n")
  external_pack = File.join(units, "external_pack")
  write_file(external_pack, "package.yml", "enforce_dependencies: true\n")
  begin
    File.symlink(external_pack, File.join(rails_full, "packs/escape"))
  rescue NotImplementedError, Errno::EPERM
    nil
  end
  full_text, = run_ok("units rails inventory text", $sokuryu_bin, "port", "inspect", "rails", rails_full, env: base_env)
  assert_contains(full_text, "GET /", "unit rails GET /")
  assert_contains(full_text, "GET /health", "unit rails GET /health")
  assert_contains(full_text, "GET /admin/dashboard", "unit rails namespaced get")
  assert_contains(full_text, "RESOURCES /admin/users", "unit rails namespaced resource")
  assert_contains(full_text, "RESOURCES /posts", "unit rails resource")
  assert_contains(full_text, "GET /preview", "unit rails nested route")
  assert_contains(full_text, 'database :postgres, env: "DATABASE_URL", existing_db: true', "unit rails postgres starter")
  assert_contains(full_text, 'legacy_session :rails_cookie, cookie: "_', "unit rails devise cookie")
  assert_not_contains(full_text, "legacy_session :rails8", "unit rails not rails8")
  assert_contains(full_text, "mount:/jobs", "unit rails mounted engine")
  full_json_out, = run_ok("units rails inventory json", $sokuryu_bin, "port", "inspect", "rails", rails_full, "--format", "json", env: base_env)
  full_inv = JSON.parse(full_json_out)["inventory"]
  assert_true(full_inv["models"].include?("post") && full_inv["models"].include?("user"), "unit rails json models")
  assert_eq(full_inv["tables"], ["posts", "users"], "unit rails json tables")
  assert_false(full_inv["packs"].include?("escape"), "unit rails external pack symlink excluded")
  assert_false(full_inv["models"].include?("searchable"), "unit rails json excludes concerns")
  assert_eq(full_inv["controllers"], ["posts_controller"], "unit rails json controllers")
  assert_eq(full_inv["views"], 1, "unit rails json views")
  assert_eq(full_inv["skipped_files"], 0, "unit rails json skipped")

  inline = File.join(units, "inline")
  write_file(inline, "config/routes.rb", "Rails.application.routes.draw do\n  namespace :admin do resources :users end\n  scope \"/v1\" do\n    devise_for :accounts\n    match \"/legacy\", to: \"legacy#show\", via: :all\n    get \"/stats\", to: \"stats#show\"\n  end\nend\n")
  inline_text, = run_ok("units rails inline blocks", $sokuryu_bin, "port", "inspect", "rails", inline, env: base_env)
  assert_contains(inline_text, "RESOURCES /admin/users", "unit inline namespace resource")
  assert_contains(inline_text, "DEVISE /v1/accounts", "unit inline scoped devise_for")
  assert_contains(inline_text, "MATCH /v1/legacy", "unit inline scoped match")
  assert_contains(inline_text, "GET /v1/stats", "unit inline scoped get")
  assert_contains(inline_text, "legacy_session :rails_cookie", "unit inline devise cookie")

  bare = File.join(units, "bare_bcrypt")
  write_file(bare, "Gemfile", "gem \"bcrypt\"\ngem \"jwt\"\n")
  write_file(bare, "app/models/api_key.rb", "class ApiKey\n  has_secure_password\nend\n")
  bare_text, = run_ok("units rails bare bcrypt", $sokuryu_bin, "port", "inspect", "rails", bare, env: base_env)
  assert_not_contains(bare_text, "rails8_native_auth", "unit bare bcrypt not native auth")
  assert_not_contains(bare_text, "legacy_session :rails8", "unit bare bcrypt no rails8")
  assert_not_contains(bare_text, "legacy_session :rails_cookie", "unit bare bcrypt no cookie session")
  r8 = File.join(units, "rails8_native")
  write_file(r8, "app/controllers/concerns/authentication.rb", "module Authentication\nend\n")
  r8_text, = run_ok("units rails8 native auth", $sokuryu_bin, "port", "inspect", "rails", r8, env: base_env)
  assert_contains(r8_text, "legacy_session :rails8", "unit rails8 native session")

  lim = File.join(units, "limits")
  write_file(lim, "config/routes.rb", "a" * (2 * 1024 * 1024 + 16))
  FileUtils.mkdir_p(File.join(lim, "app/models"))
  File.symlink("..", File.join(lim, "app/models/loop"))
  lim_text, = run_ok("units rails skip limits", $sokuryu_bin, "port", "inspect", "rails", lim, env: base_env)
  assert_contains(lim_text, "file(s) skipped", "unit limits skip oversized and symlink loop")
  assert_not_contains(lim_text, "No dynamic metaprogramming", "unit limits omits false clean bill")
  out, err = run_fail("units bad substrate", $sokuryu_bin, "port", "inspect", "django", lim, env: base_env)
  combined = out + "\n" + err
  assert_contains(combined, "rails", "unit bad substrate lists rails")
  assert_contains(combined, "laravel", "unit bad substrate lists laravel")
  out, err = run_fail("units bad format", $sokuryu_bin, "port", "inspect", "rails", lim, "--format", "yaml", env: base_env)
  combined = out + "\n" + err
  assert_contains(combined, "text", "unit bad format lists text")
  assert_contains(combined, "json", "unit bad format lists json")

  empty = File.join(units, "empty")
  FileUtils.mkdir_p(empty)
  empty_text, = run_ok("units empty dir honesty", $sokuryu_bin, "port", "inspect", "rails", empty, env: base_env)
  assert_contains(empty_text, "No rails application files detected", "unit empty dir honest warning")
  assert_not_contains(empty_text, "No dynamic metaprogramming", "unit empty dir omits false clean bill")

  lar_full = File.join(units, "laravel_full")
  write_file(lar_full, "routes/web.php", <<~'PHP')
    <?php
    Route::get('/health', fn () => 'ok');
    Route::resource('posts', 'PostController');
    Route::prefix('api')->group(function () {
      Route::get('/ping', fn () => 'pong');
      Route::prefix('v2')->group(function () {
        Route::get('', [IndexController::class, 'index']);
      });
      Route::middleware(['auth'])->prefix('v2')->group(function () {
        Route::get('/users/{id}', 'UserController@show');
      });
    });
  PHP
  write_file(lar_full, "routes/api.php", "<?php\nRoute::apiResource('users', 'UserController');\nRoute::post('/orders', 'OrderController@store');\n")
  write_file(lar_full, "routes/channels.php", "<?php\nBroadcast::channel('orders.{orderId}', fn ($u) => true);\n")
  write_file(lar_full, "database/migrations/2024_01_01_000001_create_posts.php", "<?php\nSchema::create('posts', function ($t) {});\n")
  write_file(lar_full, "database/migrations/2024_01_01_000002_create_users.php", "<?php\nSchema::create('users', function ($t) {});\n")
  write_file(lar_full, "app/Models/Post.php", "<?php\nclass Post {}\n")
  write_file(lar_full, "app/Models/User.php", "<?php\nclass User {}\n")
  write_file(lar_full, "app/Http/Controllers/PostController.php", "<?php\nclass PostController {}\n")
  write_file(lar_full, "app/Http/Requests/StorePostRequest.php", "<?php\nclass StorePostRequest {}\n")
  write_file(lar_full, "resources/views/posts/index.blade.php", "<h1>Posts</h1>\n")
  write_file(lar_full, "app/Jobs/SyncJob.php", "<?php\nclass SyncJob {}\n")
  write_file(lar_full, "app/Mail/WelcomeMail.php", "<?php\nclass WelcomeMail {}\n")
  write_file(lar_full, "app/Policies/PostPolicy.php", "<?php\nclass PostPolicy {}\n")
  write_file(lar_full, "app/Events/PostCreated.php", "<?php\nclass PostCreated {}\n")
  write_file(lar_full, "composer.json", '{"require":{"php":"^8.2","laravel/framework":"^11.0","laravel/sanctum":"^4.0"},"require-dev":{"phpunit/phpunit":"^11.0","laravel/dusk":"^8.0","laravel/telescope":"^5.0"}}')
  write_file(lar_full, ".env.example", "APP_ENV=local\nDB_CONNECTION=pgsql\n")
  lar_text, = run_ok("units laravel inventory text", $sokuryu_bin, "port", "inspect", "laravel", lar_full, env: base_env)
  assert_contains(lar_text, "GET /api/ping", "unit laravel nested prefix get")
  assert_contains(lar_text, "GET /api/v2/users/{id}", "unit laravel deep prefix route")
  assert_contains(lar_text, "channels (1): orders.{orderId}", "unit laravel channels")
  assert_contains(lar_text, 'database :postgres, env: "DATABASE_URL", existing_db: true', "unit laravel postgres env")
  assert_contains(lar_text, "legacy_session :laravel_sanctum", "unit laravel sanctum")
  assert_not_contains(lar_text, "telescope introspection", "unit laravel require-dev telescope excluded")
  lar_json_out, = run_ok("units laravel inventory json", $sokuryu_bin, "port", "inspect", "laravel", lar_full, "--format", "json", env: base_env)
  lar_inv = JSON.parse(lar_json_out)["inventory"]
  assert_eq(lar_inv["dynamic_flags"], [], "unit laravel json dynamic flags empty")
  assert_true(lar_inv["routes"].include?("GET /api/v2"), "unit laravel empty-string prefix root")
  assert_eq(lar_inv["channels"], ["orders.{orderId}"], "unit laravel json channels")
  assert_eq(lar_inv["skipped_files"], 0, "unit laravel json skipped")

  breeze = File.join(units, "breeze_legacy")
  write_file(breeze, "app/User.php", "<?php\nclass User {}\n")
  write_file(breeze, "composer.json", '{"require":{"laravel/framework":"^7.0","laravel/fortify":"^1.0"},"require-dev":{"laravel/breeze":"^1.0","laravel/telescope":"^4.0"}}')
  breeze_text, = run_ok("units laravel breeze legacy models", $sokuryu_bin, "port", "inspect", "laravel", breeze, env: base_env)
  assert_contains(breeze_text, "models (1): User", "unit breeze pre-laravel8 models fallback")
  assert_contains(breeze_text, "breeze", "unit breeze auth signal")
  assert_contains(breeze_text, "fortify", "unit fortify auth signal")
  assert_not_contains(breeze_text, "legacy_session :laravel_sanctum", "unit breeze no sanctum session")
  assert_not_contains(breeze_text, "telescope introspection", "unit breeze excludes telescope")
  sanctum = File.join(units, "sanctum_trait")
  write_file(sanctum, "app/User.php", "<?php\nuse Laravel\\Sanctum\\HasApiTokens;\nclass User { use HasApiTokens; }\n")
  sanctum_text, = run_ok("units laravel sanctum trait", $sokuryu_bin, "port", "inspect", "laravel", sanctum, env: base_env)
  assert_contains(sanctum_text, "legacy_session :laravel_sanctum", "unit sanctum trait session")

  mal = File.join(units, "malformed")
  write_file(mal, "composer.json", '{"require":{"laravel/sanctum":')
  FileUtils.mkdir_p(File.join(mal, "routes"))
  File.binwrite(File.join(mal, "routes/web.php"), [0xff, 0xfe, 0x00].pack("C*"))
  mal_text, = run_ok("units laravel malformed composer binary", $sokuryu_bin, "port", "inspect", "laravel", mal, env: base_env)
  assert_contains(mal_text, "auth: sanctum", "unit malformed composer still detects sanctum")
  assert_contains(mal_text, "legacy_session :laravel_sanctum", "unit malformed composer sanctum session")
  assert_contains(mal_text, "1 file(s) skipped", "unit binary routes file skipped")
  assert_not_contains(mal_text, "No laravel application files detected", "unit malformed auth-only not empty")
  assert_not_contains(mal_text, "No dynamic metaprogramming", "unit malformed omits false clean bill")
end
