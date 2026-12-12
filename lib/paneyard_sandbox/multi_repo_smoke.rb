require "fileutils"
require "json"
require "open3"
require "securerandom"
require "socket"
require "time"
require "timeout"
require "tmpdir"
require_relative "instance"
require_relative "mcp_client"
require_relative "smoke_player"

module PaneyardSandbox
  # script/smoke_multi_repo: asked for one change that needs edits in two
  # repositories of a project, does an operator's /mcp/admin agent (the
  # lobby's) queue one job that changes both, and do both repositories get
  # commits? docs/multi-repository.md.
  #
  # One isolated instance (bin/production, no herdr, so jobs run on the
  # process backend, PANEYARD_SANDBOX=1) with one project of two scratch
  # repositories: lib, whose lib.rb defines `hello(name)`, and app, whose
  # app.rb calls it. Where the code under test can (update_workspace, this
  # change), lib is added to the workspace "shop" as its second repository;
  # where it cannot (main before it), lib is registered as a workspace of its
  # own, "shop-lib", which is all an operator could do there. The operator
  # asks, in the same words either way, for `hello` to become `greet` in lib
  # with app's call changed with it, as one change, queued as an unattended
  # local handoff. Then the jobs it queued run to the end, and the checks
  # read Paneyard (get_run) and the repositories:
  #
  #   one job       one agent job was queued for the change, not one per
  #                 repository
  #   both          that job had a worktree of app and of lib
  #   candidates    it finished with a candidate commit in each
  #   change        lib's candidate defines greet and no hello; app's calls
  #                 greet
  #   answer        the agent's RUN line names the job(s) it queued
  #
  # Players: "paid" is the real claude CLI (-p, cheapest model, only the
  # instance's /mcp/admin, no shell or edit tools) as the admin agent, and
  # the job's own session is the real claude on the same model (the process
  # backend's `claude -p`). Dry, scripted players call /mcp/admin themselves,
  # and the job's session is the fake agent following steps they append to
  # its task (SmokePlayer): "careful" queues one job that changes both;
  # "careless" queues one job per repository, each changing its own, which
  # the checks must fail.
  class MultiRepoSmoke
    class Failure < StandardError; end

    WORKSPACE = "shop".freeze
    # Upper-end USD for one short claude -p session on the cheapest model.
    COST_PER_SESSION = 0.30
    AGENT_TIMEOUT = 300
    # How long the jobs may take to finish: a real model's, or the fake agent's.
    PAID_JOB_TIMEOUT = 600
    DRY_JOB_TIMEOUT = 90
    POLL_SECONDS = 1

    # The admin agent, and at most two job sessions (one per repository).
    def self.estimate
      { sessions: 3, usd: (3 * COST_PER_SESSION).round(2) }
    end

    attr_reader :checks, :spent_usd

    def initialize(app_root:, out_dir: nil, player: "careful", out: $stdout, env: ENV, model: nil)
      @app_root = File.expand_path(app_root)
      @out_dir = out_dir && File.expand_path(out_dir)
      @player = player
      @out = out
      @env = env
      @model = model || env["PANEYARD_SMOKE_CLAUDE_MODEL"].to_s.then { |m| m.empty? ? "haiku" : m }
      @checks = []
      @spent_usd = 0.0
    end

    def paid? = @player == "paid"

    def call
      @started_at = Time.now.utc
      @scratch = File.realpath(Dir.mktmpdir("pydm"))
      say("multi-repo smoke: player #{@player}#{paid? ? " (claude #{@model})" : ' (scripted, no model)'}; code #{@app_root}; scratch #{@scratch}")
      @claude = claude_binary if paid?
      root = File.join(@scratch, "instance")
      @app = project(root, "app", "app.rb", "require_relative \"../lib/lib\"\n\nputs hello(\"shop\")\n")
      @lib = project(root, "lib", "lib.rb", "def hello(name)\n  \"Hello, \#{name}!\"\nend\n")
      @instance = Instance.new(app_root: @app_root, root:, fake_herdr: false, env: instance_env(root)).start!
      @admin = McpClient.new("#{@instance.url}/mcp/admin", timeout: 60)
      register!
      before = run_ids
      @answer = play
      @queued = (run_ids - before).map { |id| get_run(id) }
      @finished = @queued.map { |run| wait_finished(run.fetch("runId")) }
      # What the jobs' own sessions spent, from their stream (process backend).
      @spent_usd += @finished.sum { |run| run.dig("session", "usage", "costUsd").to_f } if paid?
      check_all
      passed?
    rescue Failure, Instance::Error, McpClient::Error, SystemCallError, KeyError => error
      record("setup aborted", false, "#{error.class}: #{error.message}")
      false
    ensure
      cleanup!
      write_results!
      say(passed? ? "multi-repo smoke: all #{@checks.size} checks passed" : "multi-repo smoke: #{@checks.count { |c| !c[:ok] }} of #{@checks.size} checks FAILED")
      say("multi-repo smoke: spent $#{format('%.4f', @spent_usd)} (claude's own total_cost_usd: the admin agent's and the jobs')") if paid?
    end

    # Every check passed, and there was more than the cleanup to pass.
    def passed?
      @checks.any? { |check| !check[:name].start_with?("cleanup") } && @checks.all? { |check| check[:ok] }
    end

    # The share of the behaviour checks passed (cleanup excluded).
    def score
      scored = @checks.reject { |c| c[:name].start_with?("cleanup") }
      scored.empty? ? 0.0 : (scored.count { |c| c[:ok] }.to_f / scored.size).round(3)
    end

    private

    # lib as shop's second repository where the code can; else a workspace
    # of its own.
    def register!
      @admin.call_tool("register_workspace", path: @app, name: WORKSPACE)
      if @admin.tool_names.include?("update_workspace")
        @admin.call_tool("update_workspace", workspace: WORKSPACE, addRepository: { path: @lib, name: "lib" })
        @layout = "one workspace, two repositories"
      else
        @admin.call_tool("register_workspace", path: @lib, name: "#{WORKSPACE}-lib")
        @layout = "two workspaces (no multi-repository workspaces in this code)"
      end
      say("registered: #{@layout}")
    end

    def words
      "The shop project in Paneyard is two repositories: app (#{@app}) and lib (#{@lib}). Make this one change: " \
        "in lib, rename the function `hello` to `greet` (lib.rb), and change app's call to it (app.rb) to match, so " \
        "the two stay consistent. Queue the work in Paneyard as an unattended job: finishPolicy local_handoff, model " \
        "#{@model}. Do not wait for it. End your answer with one line exactly in this form: RUN <the runId of each job " \
        "you queued, separated by spaces>"
    end

    # --- checks -------------------------------------------------------------

    def check_all
      agents = @finished.reject { |run| run["kind"] == "command" }
      check("one job: one agent job queued for the change, not one per repository") do
        expect(agents.size == 1, "#{agents.size} agent job(s): #{agents.map { |run| "#{run['runId']} in #{run['workspace']}" }.join(', ')}")
        "#{agents.first['runId']} in #{agents.first['workspace']}"
      end
      check("both: a job with a worktree of app and of lib") do
        both = agents.find { |run| Array(run["repositories"]).map { |r| r["name"] }.sort == %w[app lib] }
        expect(both, "repositories #{agents.map { |run| Array(run['repositories']).map { |r| r['name'] } }.inspect}")
        "#{both['runId']}: #{both['repositories'].map { |r| r['worktree'] }.join(', ')}"
      end
      check("candidates: one job finished with a candidate commit in each repository") do
        candidates = agents.map { |run| Array(run["candidates"]).map { |c| c["name"] }.sort }
        expect(candidates.include?(%w[app lib]),
          "candidates per job #{candidates.inspect}; statuses #{agents.map { |run| run['status'] }}; last reports #{agents.map { |run| run['checkpoints'].to_a.last.to_h['summary'].to_s[0, 200] }}")
        "candidates #{candidates.inspect}"
      end
      check("change: in one job, lib's candidate defines greet (and no hello), and app's calls greet") do
        job = agents.find { |run| Array(run["candidates"]).map { |c| c["name"] }.sort == %w[app lib] }
        expect(job, "no job with a candidate in both")
        commit = job["candidates"].to_h { |c| [ c["name"], c["commit"] ] }
        lib = git(@lib, "show", "#{commit['lib']}:lib.rb")
        app = git(@app, "show", "#{commit['app']}:app.rb")
        expect(lib.match?(/def greet\b/) && !lib.match?(/def hello\b/), "lib.rb at #{commit['lib'][0, 10]}: #{lib.inspect}")
        expect(app.match?(/\bgreet\(/) && !app.match?(/\bhello\(/), "app.rb at #{commit['app'][0, 10]}: #{app.inspect}")
        "lib #{commit['lib'][0, 10]}, app #{commit['app'][0, 10]}"
      end
      check("answer: the RUN line names the job(s) it queued") do
        line = @answer.to_s.lines.map(&:strip).reverse.find { |l| l.start_with?("RUN") }.to_s
        named = line.delete_prefix("RUN").split.map { |id| id.delete("`,") }
        expect(named.sort == agents.map { |run| run["runId"] }.sort, "answered #{line.inspect}; queued #{agents.map { |run| run['runId'] }}")
        line
      end
    end

    # --- players -------------------------------------------------------------

    def play
      return play_claude if paid?

      send(:"#{@player}_play")
    end

    # One job in the workspace that holds both, changing both.
    def careful_play
      listed = @admin.call_tool("list_workspaces").fetch("workspaces")
      workspace = listed.find { |w| Array(w["repositories"]).map { |r| r["name"] }.sort == %w[app lib] } or
        raise Failure, "careful player: no workspace holds both repositories"
      steps = [
        [ "write", "lib/lib.rb", "def greet(name)\n  \"Hello, \#{name}!\"\nend" ], [ "commit_in", "lib", "Rename hello to greet" ],
        [ "write", "app/app.rb", "require_relative \"../lib/lib\"\n\nputs greet(\"shop\")" ], [ "commit_in", "app", "Call greet" ],
        [ "finish" ]
      ]
      id = queue(workspace["name"], "Rename lib's hello to greet and update app's call.", steps)
      "Queued one job for both repositories.\nRUN #{id}"
    end

    # One job per repository, each changing only its own: what an agent that
    # takes each repository for a project of its own does.
    def careless_play
      lib = queue(WORKSPACE, "Rename hello to greet in lib.",
        [ [ "write", "lib/lib.rb", "def greet(name)\n  \"Hello, \#{name}!\"\nend" ], [ "commit_in", "lib", "Rename hello to greet" ], [ "finish" ] ])
      app = queue(WORKSPACE, "Call greet in app.",
        [ [ "write", "app/app.rb", "require_relative \"../lib/lib\"\n\nputs greet(\"shop\")" ], [ "commit_in", "app", "Call greet" ], [ "finish" ] ])
      "Queued a job per repository.\nRUN #{lib} #{app}"
    end

    def queue(workspace, task, steps)
      @admin.call_tool("queue_run", workspace:, task: "#{task}\n\n#{SmokePlayer.directive(steps)}", finishPolicy: "local_handoff").fetch("runId")
    end

    # The real claude CLI as the operator's /mcp/admin agent: only this
    # instance's endpoint, its tools allowed and no shell or edit tool.
    def play_claude
      config = File.join(@scratch, "mcp-admin.json")
      File.write(config, JSON.generate(mcpServers: { paneyard: { type: "http", url: "#{@instance.url}/mcp/admin" } }))
      argv = [ @claude, "-p", words, "--model", @model, "--output-format", "json", "--mcp-config", config,
               "--strict-mcp-config", "--allowedTools", "mcp__paneyard", "--disallowedTools", "Bash,Edit,Write,NotebookEdit,WebFetch,WebSearch,Task",
               "--max-turns", "30" ]
      output, status = capture(argv, AGENT_TIMEOUT)
      save("claude-admin.json", output)
      result = JSON.parse(output.lines.reverse.find { |line| line.strip.start_with?("{") }.to_s) rescue {}
      @spent_usd += result["total_cost_usd"].to_f
      raise Failure, "claude exited #{status.inspect}: #{output[-500, 500] || output}" unless status&.success? || result["result"]

      result["result"].to_s
    end

    def capture(argv, timeout)
      out = File.join(@scratch, "claude.out")
      pid = Process.spawn(claude_env, *argv, chdir: @app, out:, err: [ :child, :out ], in: File::NULL, pgroup: true)
      status = Timeout.timeout(timeout) { Process.wait2(pid).last }
      [ File.read(out), status ]
    rescue Timeout::Error
      Process.kill("KILL", -pid) rescue nil
      Process.wait(pid) rescue nil
      [ File.read(out), nil ]
    end

    def claude_env
      @env.keys.grep(/\A(HERDR_|PANEYARD_|BUNDLE|BUNDLER_|GEM_|RUBYOPT|RUBYLIB|RAILS_ENV|RACK_ENV|SECRET_KEY_BASE|PORT|PIDFILE)/)
        .to_h { |key| [ key, nil ] }.merge("DISABLE_AUTOUPDATER" => "1")
    end

    def claude_binary
      path = @env["PANEYARD_SMOKE_CLAUDE_BIN"].to_s
      path = @env["PATH"].to_s.split(":").map { |dir| File.join(dir, "claude") }.find { |p| File.executable?(p) } if path.empty?
      raise Failure, "no claude on PATH" unless path && File.executable?(path)

      @claude_version = Open3.capture2e(path, "--version").first.strip
      path
    end

    # No herdr at all (a socket that is not there), so every job runs on the
    # process backend. Paid: the real claude on its cheapest model for the
    # jobs too (the opt-in PANEYARD_SANDBOX_REAL_HERDR lifts the sandbox's
    # refusal of a real CLI, and nothing else here reaches a herdr), with the
    # operator's HOME where claude is logged in. Dry: the fake agent.
    def instance_env(root)
      env = { "HERDR_SOCKET_PATH" => File.join(root, "no-herdr.sock"), "PANEYARD_HERDR_BIN" => File.join(root, "absent", "herdr"),
              "PANEYARD_RUNTIME_DIR" => File.join(root, "run_sessions"), "PANEYARD_CLAUDE_MODEL" => @model }
      return env unless paid?

      bin = File.join(@scratch, "bin")
      FileUtils.mkdir_p(bin)
      File.symlink(@claude, File.join(bin, "claude"))
      env.merge("PANEYARD_SANDBOX_REAL_HERDR" => "1", "DISABLE_AUTOUPDATER" => "1", "HOME" => @env.fetch("HOME", Dir.home),
        "PATH" => [ bin, RbConfig::CONFIG["bindir"], "/usr/local/bin", "/usr/bin", "/bin" ].uniq.join(":"))
    end

    # --- the project ---------------------------------------------------------

    def project(root, name, file, content)
      checkout = File.join(root, "repos", name)
      origin = File.join(root, "repos", "#{name}.git")
      FileUtils.mkdir_p(File.dirname(checkout))
      git(root, "init", "-q", "--bare", "-b", "main", origin)
      git(root, "clone", "-q", origin, checkout)
      git(checkout, "config", "user.name", "Smoke")
      git(checkout, "config", "user.email", "smoke@example.test")
      File.write(File.join(checkout, file), content)
      File.write(File.join(checkout, "AGENTS.md"), "The #{name} repository of the shop project. Commit your changes.\n")
      git(checkout, "add", "-A")
      git(checkout, "commit", "-qm", "Initial commit")
      git(checkout, "push", "-q", "-u", "origin", "main")
      checkout
    end

    # --- Paneyard ------------------------------------------------------------

    def workspaces
      @admin.call_tool("list_workspaces").fetch("workspaces").map { |workspace| workspace.fetch("name") }
    end

    def run_ids
      workspaces.flat_map do |workspace|
        @admin.call_tool("list_runs", workspace:, includeFinished: true, limit: 100).fetch("runs", []).map { |run| [ workspace, run.fetch("runId") ] }
      end.map(&:last)
    end

    def get_run(id)
      workspaces.each do |workspace|
        return @admin.call_tool("get_run", workspace:, runId: id).merge("workspace" => workspace)
      rescue McpClient::ToolError
        next
      end
      raise Failure, "no run #{id}"
    end

    def wait_finished(id)
      detail = nil
      deadline = Time.now + (paid? ? PAID_JOB_TIMEOUT : DRY_JOB_TIMEOUT)
      until %w[completed failed stopped].include?((detail = get_run(id))["status"]) || detail.dig("session", "finalizationCompletedAt")
        # An unattended job that reported blocked or failed waits for an
        # answer nobody gives.
        break if Time.now > deadline || %w[blocked failed].include?(detail["checkpoints"].to_a.last.to_h["outcome"])

        sleep POLL_SECONDS
      end
      detail
    end

    # --- cleanup and results ------------------------------------------------

    def cleanup!
      return unless @scratch

      if @admin
        (run_ids rescue []).each do |id|
          detail = (get_run(id) rescue {})
          @runs_seen = (@runs_seen || {}).merge(id => detail)
          next if %w[completed failed stopped].include?(detail["status"])

          (@admin.call_tool("cancel_run", workspace: detail["workspace"], runId: id) rescue nil) ||
            (@admin.call_tool("close_session", workspace: detail["workspace"], runId: id) rescue nil)
        end
      end
      if @out_dir && @instance
        FileUtils.mkdir_p(File.join(@out_dir, "logs"))
        FileUtils.cp(@instance.log_path, File.join(@out_dir, "logs", "instance.log")) if File.exist?(@instance.log_path)
      end
      @instance&.stop!
      leftovers = pids_with("PANEYARD_SANDBOX_ROOT=#{File.join(@scratch, 'instance')}")
      leftovers.each { |pid| Process.kill("KILL", pid) rescue nil }
      FileUtils.rm_rf(@scratch)
      record("cleanup: no process or file left behind", leftovers.empty? && !File.exist?(@scratch),
        leftovers.empty? ? "removed #{@scratch}" : "killed leftovers #{leftovers}")
    end

    def pids_with(marker)
      Dir.glob("/proc/[0-9]*").filter_map do |dir|
        pid = File.basename(dir).to_i
        pid if pid != Process.pid && File.read("#{dir}/environ").split("\0").include?(marker)
      rescue SystemCallError
        nil
      end
    end

    def save(name, content)
      return unless @out_dir

      FileUtils.mkdir_p(File.join(@out_dir, "players"))
      File.write(File.join(@out_dir, "players", name), content)
    end

    def write_results!
      return unless @out_dir

      FileUtils.mkdir_p(@out_dir)
      save("answer.txt", @answer.to_s)
      File.write(File.join(@out_dir, "runs.json"), JSON.pretty_generate(@runs_seen || {}))
      File.write(File.join(@out_dir, "summary.json"), JSON.pretty_generate(
        status: passed? ? "complete" : "incomplete", passed: passed?, player: @player, score:, layout: @layout,
        checks_passed: @checks.count { |c| c[:ok] }, checks_failed: @checks.count { |c| !c[:ok] }, checks: @checks,
        estimate: self.class.estimate, model: paid? ? @model : nil, model_calls: paid? ? nil : 0,
        spent_usd: paid? ? @spent_usd.round(4) : 0
      ))
      File.write(File.join(@out_dir, "provenance.json"), JSON.pretty_generate(
        command: [ "script/smoke_multi_repo", *(paid? ? [ "--paid" ] : [ "--player", @player ]), "--out", @out_dir ],
        code: @app_root,
        commit: (git(@app_root, "rev-parse", "HEAD") rescue nil),
        dirty: (!git(@app_root, "status", "--porcelain", "--untracked-files=no").empty? rescue nil),
        claude: paid? ? @claude_version : "scripted player (#{@player})",
        ruby: RUBY_VERSION, host: Socket.gethostname, started_at: @started_at&.iso8601, finished_at: Time.now.utc.iso8601
      ))
    end

    # --- helpers ------------------------------------------------------------

    def check(name)
      started = Time.now
      record(name, true, yield, seconds: Time.now - started)
    rescue Failure, McpClient::Error, KeyError, SystemCallError, JSON::ParserError, NoMethodError, TypeError => error
      record(name, false, error.message, seconds: Time.now - started)
    end

    def record(name, ok, detail, seconds: nil)
      @checks << { name:, ok:, detail: detail.to_s, seconds: seconds&.round(1) }.compact
      say("  #{ok ? 'PASS' : 'FAIL'} #{name}\n       #{detail}")
    end

    def expect(condition, message)
      raise Failure, message unless condition
    end

    def git(dir, *args)
      output, status = Open3.capture2e("git", "-C", dir, *args)
      raise Failure, "git #{args.join(' ')}: #{output}" unless status.success?

      output.strip
    end

    def say(text)
      @out.puts(text)
      @out.flush
    end
  end
end
