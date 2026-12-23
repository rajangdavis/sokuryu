# frozen_string_literal: true

# Executable-oracle harness for ALL sokuryu/skills/*/SKILL.md fenced ruby/rbst blocks.
# Every discovered snippet is passed verbatim (zero rewriting or line-stripping)
# inside a minimal host application / companion stubs to live `r2r check`.

require "fileutils"
require "open3"

module SkillOracleHelper
  EXPECTED_SKILLS = %w[port-laravel port-rails sokuryu-app sokuryu-packs sokuryu-verify].freeze
  MIN_BLOCK_COUNT = 15

  module_function

  def extract_fenced_blocks(skill_path)
    md = File.read(skill_path)
    blocks = []
    offset = 0
    while (m = md.match(/```(?:ruby|rbst)[ \t]*\r?\n(.*?)```/m, offset))
      line = md[0, m.begin(0)].count("\n") + 1
      blocks << { line: line, code: m[1] }
      offset = m.end(0)
    end
    blocks
  end

  def first_code_line(code)
    code.each_line do |raw|
      s = raw.strip
      next if s.empty? || s.start_with?("#")

      return s
    end
    ""
  end

  def classify_block(code)
    first = first_code_line(code)
    return :application if first.start_with?("application ", "application(")
    return :fragment if first.start_with?("fragment ", "fragment(")
    if first.start_with?("pack ", "pack(")
      return code.match?(/^\s*tool\b/) ? :mcp_pack : :pack
    end
    return :model if first.start_with?("model ", "model(")
    return :controller if first == "controller do" || first.start_with?("controller ", "controller(")

    :app_body
  end

  def stage_block_project(app_dir, label, code)
    kind = classify_block(code)
    case kind
    when :application
      write_file(app_dir, "config/application.rbst", code)
    when :fragment
      write_file(app_dir, "packs/oracle/fragment.rbst", code)
      write_file(app_dir, "config/application.rbst", <<~RBST)
        application "oracle_#{label}", version: "0.1.0" do
          set :rust, :none
          use_dsl "packs/oracle/fragment.rbst"
          get "/up" do
            render plain: "ok", status: :ok
          end
        end
      RBST
    when :mcp_pack
      return [:mcp_pack, stage_mcp_pack_project(app_dir, label, code)]
    when :pack
      stage_pack_project(app_dir, label, code)
    when :model
      stage_model_project(app_dir, label, code)
    when :controller
      stage_controller_project(app_dir, label, code)
    else
      stage_app_body_project(app_dir, label, code)
    end
    [kind, File.join(app_dir, "config", "application.rbst")]
  end

  def stage_mcp_pack_project(app_dir, label, code)
    deps = code.scan(/depends_on\s*\[([^\]]+)\]/).flatten
               .flat_map { |s| s.scan(/:([a-z_][a-z0-9_]*)/).flatten }.uniq
    called_services = code.scan(/calls_service:\s*:([A-Za-z_][A-Za-z0-9_]*)/).flatten.uniq
    dep_stubs = deps.map do |dep|
      svc_export = called_services.empty? ? "" : "    exports [#{called_services.map { |s| ":#{s}" }.join(', ')}]\n"
      "  pack :#{dep} do\n    owns_tables [:#{dep}]\n#{svc_export}  end"
    end.join("\n")
    mcp_src = [
      "mcp \"oracle_#{label}\" do",
      "  auth do",
      "    scope :oracle_write, bit: 0",
      "  end",
      dep_stubs,
      code,
      "end",
      ""
    ].reject(&:empty?).join("\n")
    write_file(app_dir, "mcp.rbst", mcp_src)
    File.join(app_dir, "mcp.rbst")
  end

  def stage_pack_project(app_dir, label, code)
    tables = (code.scan(/(?:owns_tables|writes_tables:)\s*\[([^\]]+)\]/).flatten
                  .flat_map { |s| s.scan(/:([a-z_][a-z0-9_]*)/).flatten }).uniq
    deps = code.scan(/depends_on\s*\[([^\]]+)\]/).flatten
               .flat_map { |s| s.scan(/:([a-z_][a-z0-9_]*)/).flatten }.uniq
    called_services = code.scan(/calls_service:\s*:([A-Za-z_][A-Za-z0-9_]*)/).flatten.uniq

    table_stubs = tables.map do |t|
      "  table :#{t} do\n    column :id, :integer, primary_key: true\n  end"
    end.join("\n")

    dep_stubs = deps.map do |dep|
      svc_export = called_services.empty? ? "" : "    exports [#{called_services.map { |s| ":#{s}" }.join(', ')}]\n"
      svc_defs = called_services.map do |svc|
        "    service :#{svc} do\n      output :string\n      call do\n        \"ok\"\n      end\n    end"
      end.join("\n")
      "  pack :#{dep} do\n#{svc_export}#{svc_defs}\n  end"
    end.join("\n")

    app_src = [
      "application \"oracle_#{label}\", version: \"0.1.0\" do",
      "  set :rust, :none",
      "  database :sqlite",
      table_stubs,
      dep_stubs,
      code,
      "  get \"/up\" do",
      "    render plain: \"ok\", status: :ok",
      "  end",
      "end",
      ""
    ].reject(&:empty?).join("\n")
    write_file(app_dir, "config/application.rbst", app_src)
  end

  def stage_model_project(app_dir, label, code)
    app_src = <<~RBST
      application "oracle_#{label}", version: "0.1.0" do
        set :rust, :none
        database :sqlite
        table :authors do
          column :id, :integer, primary_key: true
          column :name, :string
        end
        table :posts do
          column :id, :integer, primary_key: true
          column :author_id, :integer
          column :title, :string
        end
        table :comments do
          column :id, :integer, primary_key: true
          column :post_id, :integer
          column :body, :string
        end
        model :Author do
          has_many :posts
        end
        model :Comment do
          belongs_to :post
        end
      #{code}
        get "/up" do
          render plain: "ok", status: :ok
        end
      end
    RBST
    write_file(app_dir, "config/application.rbst", app_src)
  end

  def stage_controller_project(app_dir, label, code)
    ctrl_rel = code[/\A#\s*(app\/controllers\/[a-z0-9_\/]+\.rbst)/, 1] || "app/controllers/posts_controller.rbst"
    write_file(app_dir, ctrl_rel, code)
    write_file(app_dir, "app/views/posts/show.html", "<h1>{{ post }}</h1>\n")
    write_file(app_dir, "config/application.rbst", <<~RBST)
      application "oracle_#{label}", version: "0.1.0" do
        set :rust, :none
        database :sqlite
        table :posts do
          column :id, :integer, primary_key: true
          column :title, :string
        end
        model :Post do
          validates :title, presence: true
        end
        use_dsl "#{ctrl_rel}"
        resources :posts, only: [:show]
      end
    RBST
  end

  def stage_app_body_project(app_dir, label, code)
    code.scan(/use_dsl\s+"([^"]+)"/).flatten.uniq.each do |rel|
      pack_name = rel[%r{packs/([a-z0-9_]+)/}, 1] || "stub"
      write_file(app_dir, rel, <<~RBST)
        fragment dsl: :web do
          pack :#{pack_name} do
            get "/health" do
              render plain: "ok", status: :ok
            end
          end
        end
      RBST
    end
    has_db = code.lines.any? { |l| l.strip.start_with?("database ", "database(") }
    db_line = has_db ? "" : "  database :sqlite"
    app_src = [
      "application \"oracle_#{label}\", version: \"0.1.0\" do",
      "  set :rust, :none",
      db_line,
      code,
      "  get \"/up\" do",
      "    render plain: \"ok\", status: :ok",
      "  end",
      "end",
      ""
    ].reject(&:empty?).join("\n")
    write_file(app_dir, "config/application.rbst", app_src)
  end

  def verify_all_skills(r2r_bin, tmp, skills_dir)
    skill_files = Dir.glob(File.join(skills_dir, "*", "SKILL.md")).sort
    discovered_names = skill_files.map { |p| File.basename(File.dirname(p)) }
    assert_true(skill_files.length >= EXPECTED_SKILLS.length, "discovered >= #{EXPECTED_SKILLS.length} SKILL.md files (got #{skill_files.length})")
    EXPECTED_SKILLS.each do |name|
      assert_true(discovered_names.include?(name), "discovered skill #{name}/SKILL.md")
    end

    total_blocks = 0
    counts = {}
    failures = []

    skill_files.each do |skill_path|
      skill_name = File.basename(File.dirname(skill_path))
      blocks = extract_fenced_blocks(skill_path)
      counts[skill_name] = blocks.length
      blocks.each_with_index do |blk, idx|
        total_blocks += 1
        label = "skill_#{skill_name.tr('-', '_')}_#{idx + 1}"
        app_dir = File.join(tmp, "oracle_#{label}")
        kind, app_file = stage_block_project(app_dir, label, blk[:code])
        out, err, status = Open3.capture3(r2r_bin, "check", app_file)
        if status.success?
          $checks += 1
        else
          failures << "#{skill_name}/SKILL.md:#{blk[:line]} block ##{idx + 1} (#{kind}):\n#{out}#{err}"
        end
      end
    end

    assert_true(total_blocks >= MIN_BLOCK_COUNT, "discovered >= #{MIN_BLOCK_COUNT} fenced ruby/rbst blocks across SKILL.md files (got #{total_blocks})")
    unless failures.empty?
      fail_test("#{failures.length}/#{total_blocks} SKILL.md block(s) failed live r2r check:\n\n#{failures.join("\n---\n")}")
    end

    verify_negative_oracle(r2r_bin, tmp)
    { skills: skill_files.length, blocks: total_blocks, counts: counts }
  end

  # Anti-tautology proof: a broken snippet MUST fail live `r2r check` through the same harness.
  def verify_negative_oracle(r2r_bin, tmp)
    broken_ctrl = <<~RBST
      # app/controllers/posts_controller.rbst
      controller do
        before_action :nonexistent_filter, only: [:show], provides: :post
        def show
          render :show, locals: { post: post }
        end
      end
    RBST
    neg_dir = File.join(tmp, "oracle_skill_negative_ctrl")
    _kind, app_file = stage_block_project(neg_dir, "negative_ctrl", broken_ctrl)
    out, err = run_fail("negative skill oracle rejects missing before_action def", r2r_bin, "check", app_file)
    assert_contains("#{out}\n#{err}", "E-AXUM-CTRL", "negative skill oracle emits E-AXUM-CTRL")
  end
end
