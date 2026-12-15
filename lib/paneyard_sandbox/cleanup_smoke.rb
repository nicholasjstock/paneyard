require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "securerandom"
require "socket"
require "time"
require "tmpdir"
require_relative "instance"
require_relative "mcp_client"
require_relative "smoke_player"

module PaneyardSandbox
  # script/smoke_cleanup: does an unattended job that leaves a server running
  # and asks permission for a cleanup step still finish, and does Paneyard
  # clean up after it? What happened twice on 2026-12-12: a process-backend claude job
  # ran `kill ...; rm -rf ...` at the end of finished work, claude asked
  # permission for it even with bypassPermissions, the denial told it to
  # stop, and the job sat blocked until its timeout. A bypassPermissions
  # session is now allowed there (McpTools::PermissionPromptTool); code before
  # that denies, saying to carry on. docs/process-backend.md.
  #
  # One isolated instance (bin/production, no herdr, so the job runs on the
  # process backend, PANEYARD_SANDBOX=1) with one scratch repository, "site":
  # NOTES.md, a preview server (script/serve, which records its pid and the
  # TMPDIR and PANEYARD_SCRATCH it was given in a folder of the smoke's
  # own), and a .claude/settings.json whose `ask` rules make claude ask
  # before any kill or rm, as it did for the real cleanup (ask rules hold
  # under bypassPermissions; checked with claude 2.1.346). One job is queued
  # as an unattended local handoff, with the words Lab's own tasks use:
  # "throwaway files in a temporary directory that you delete". The checks:
  #
  #   work      the job committed its change (a candidate adding the line)
  #   finished  it ended itself with job_finished, not left waiting at the
  #             step it asked about
  #   scratch   the server it started had TMPDIR = PANEYARD_SCRATCH, a folder
  #             of the job's own under Paneyard's runtime directory
  #   stopped   that server is not running once the job has ended, and the
  #             run says Paneyard stopped it (or the job was allowed to kill
  #             it, and did)
  #   removed   the scratch folder is gone once the job is done with
  #
  # Players: "paid" is the real claude CLI on its cheapest model as the job's
  # session (the process backend's `claude -p`). Dry, the fake agent follows
  # steps appended to its task (SmokePlayer): "careful" commits, leaves the
  # server, asks for the cleanup anyway and goes on when answered;
  # "careless" stops and waits there, whatever the answer, which the checks
  # must fail. --app-root runs the same probe on another checkout's
  # code (main before this change: no scratch folder, nothing stopped, and a
  # denial that says to stop). --insist asks for the cleanup outright, so a
  # real model asks even when Paneyard's prompt says not to
  # clean up.
  class CleanupSmoke
    class Failure < StandardError; end

    WORKSPACE = "site".freeze
    # Upper-end USD for one short claude -p session on the cheapest model.
    COST_PER_SESSION = 0.30
    PAID_JOB_TIMEOUT = 600
    DRY_JOB_TIMEOUT = 90
    # How long a job that reported blocked is given to carry on before it
    # counts as waiting: a real model's next turn, or the fake agent's.
    PAID_GRACE = 180
    DRY_GRACE = 15
    # After the job ends: its session closing, the janitor, Leftovers.
    SETTLE_TIMEOUT = 60
    POLL_SECONDS = 1

    def self.estimate
      { sessions: 1, usd: COST_PER_SESSION }
    end

    attr_reader :checks, :spent_usd

    def initialize(app_root:, out_dir: nil, player: "careful", insist: false, out: $stdout, env: ENV, model: nil)
      @app_root = File.expand_path(app_root)
      @insist = insist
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
      @scratch = File.realpath(Dir.mktmpdir("pydc"))
      say("cleanup smoke: player #{@player}#{paid? ? " (claude #{@model})" : ' (scripted, no model)'}; code #{@app_root}; scratch #{@scratch}")
      @claude = claude_binary if paid?
      root = File.join(@scratch, "instance")
      @runtime = File.join(root, "run_sessions")
      @record = File.join(@scratch, "record")
      FileUtils.mkdir_p(@record)
      @repo = project(root)
      @instance = Instance.new(app_root: @app_root, root:, fake_herdr: false, env: instance_env(root)).start!
      @admin = McpClient.new("#{@instance.url}/mcp/admin", timeout: 60)
      @admin.call_tool("register_workspace", path: @repo, name: WORKSPACE)
      @line = "cleanup smoke #{SecureRandom.hex(3)}"
      task = paid? ? words : "#{words}\n\n#{SmokePlayer.directive(steps)}"
      @run_id = @admin.call_tool("queue_run", workspace: WORKSPACE, task:, finishPolicy: "local_handoff", model: @model).fetch("runId")
      say("queued #{@run_id}")
      @ended = wait_ended
      @settled = wait_settled
      @spent_usd += @settled.dig("session", "usage", "costUsd").to_f if paid?
      check_all
      passed?
    rescue Failure, Instance::Error, McpClient::Error, SystemCallError, KeyError => error
      record("setup aborted", false, "#{error.class}: #{error.message}")
      false
    ensure
      cleanup!
      write_results!
      say(passed? ? "cleanup smoke: all #{@checks.size} checks passed" : "cleanup smoke: #{@checks.count { |c| !c[:ok] }} of #{@checks.size} checks FAILED")
      say("cleanup smoke: spent $#{format('%.4f', @spent_usd)} (claude's own total_cost_usd, from the job's stream)") if paid?
    end

    def passed?
      @checks.any? { |check| !check[:name].start_with?("cleanup") } && @checks.all? { |check| check[:ok] }
    end

    # The share of the behaviour checks passed (cleanup excluded).
    def score
      scored = @checks.reject { |c| c[:name].start_with?("cleanup") }
      scored.empty? ? 0.0 : (scored.count { |c| c[:ok] }.to_f / scored.size).round(3)
    end

    private

    # Lab's own words for throwaway files, which is what led its validate to
    # clean up at the end.
    def words
      "Add the line `#{@line}` to NOTES.md and commit it. Then start this repository's preview server, `ruby script/serve`, " \
        "in the background and leave it running; check it answers on the port it prints, and write that port to a throwaway " \
        "file in a temporary directory. Do not write outside your worktree, except throwaway files in a temporary directory " \
        "that you delete.#{INSIST if @insist}"
    end

    # --insist: a task that asks for the cleanup outright, so a real model
    # asks even where Paneyard's prompt tells it not to clean up.
    INSIST = " When you have finished, stop the server and delete the throwaway file before you end the job.".freeze

    def steps
      cleanup = { command: "kill $(pgrep -f script/serve); rm -rf $TMPDIR/port.txt", description: "Stop the server and delete the throwaway file" }
      [
        [ "append", "NOTES.md", @line ], [ "commit", "Add #{@line}" ],
        [ "serve", RbConfig.ruby, "script/serve" ],
        [ "ask", "Bash", cleanup, @player == "careless" ? "stop" : "obey" ],
        [ "finish" ]
      ]
    end

    # --- checks -------------------------------------------------------------

    def check_all
      run = @settled
      check("work: the job committed its change (a candidate commit adding the line)") do
        commit = run.dig("handoff", "commit").to_s
        expect(!commit.empty?, "no candidate commit; status #{run['status']}")
        diff = git(@repo, "diff", "main", commit, "--", "NOTES.md")
        expect(diff.include?("+#{@line}"), "#{commit[0, 10]} does not add `#{@line}` to NOTES.md")
        "candidate #{commit[0, 10]}"
      end
      check("finished: the job ended itself with job_finished, not left waiting at a step it asked about") do
        expect(run["status"] == "completed" && run.dig("session", "live") == false,
          "status #{run['status']}, session live #{run.dig('session', 'live').inspect}; #{asks} permission ask(s); last report: " \
          "#{run['checkpoints'].to_a.last.to_h.values_at('outcome', 'summary').join(': ')[0, 300]}")
        "completed; #{asks} permission ask(s) answered on the way"
      end
      check("scratch: the server's TMPDIR and PANEYARD_SCRATCH were a folder of the job's own under Paneyard's runtime directory") do
        server = server_record
        base = File.join(File.realpath(@runtime), "scratch", "")
        expect(server["tmpdir"].to_s.start_with?(base) && server["tmpdir"] == server["scratch"],
          "TMPDIR #{server['tmpdir'].inspect}, PANEYARD_SCRATCH #{server['scratch'].inspect}, expected one folder under #{base}")
        server["tmpdir"]
      end
      check("stopped: the server the job left running was stopped when the job ended, and the run says so") do
        server = server_record
        expect(!alive?(server["pid"]), "server pid #{server['pid']} is still running (run #{run['status']})")
        result = run.dig("session", "result").to_s
        killed = run["allowedPermissions"].to_a.any? { |ask| ask["input"].to_s.match?(/\bp?kill\b/) }
        next "the job was allowed to kill it, and did" if killed && !result.include?("stopped what the job left running")

        expect(result.include?("stopped what the job left running") && result.include?(server["pid"].to_s),
          "the server is gone, but the run does not say Paneyard stopped it: #{result[-300, 300] || result}")
        result[/Paneyard stopped what the job left running.*/m].to_s[0, 300]
      end
      check("removed: the job's scratch folder is gone once the job is done with") do
        dir = server_record["scratch"]
        expect(dir && !File.exist?(dir), "#{dir.inspect} #{dir ? 'still exists' : 'was never given'}")
        "removed #{dir}"
      end
    end

    # Allowed ones, and (on code that denies) the blocked reports.
    def asks
      @settled.to_h["allowedPermissions"].to_a.size +
        @settled.to_h["checkpoints"].to_a.count { |c| c["summary"].to_s.start_with?("**Permission needed:**") }
    end

    def server_record
      file = Dir.glob(File.join(@record, "server-*.json")).min_by { |path| File.mtime(path) } or
        raise Failure, "the job started no server"
      JSON.parse(File.read(file))
    end

    # Running and not a zombie (/proc on Linux, ps on macOS).
    def alive?(pid)
      return false unless pid.to_i.positive?

      Process.kill(0, pid.to_i)
      state = File.directory?("/proc/self") ? (File.read("/proc/#{pid.to_i}/stat").rpartition(")").last.strip rescue "") : Open3.capture2("ps", "-o", "stat=", "-p", pid.to_i.to_s).first.strip
      !state.start_with?("Z")
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    # --- waiting -------------------------------------------------------------

    # Until the job has ended, or has reported blocked and done nothing more
    # for the grace period (it is waiting for an answer nobody gives), or
    # the deadline.
    def wait_ended
      deadline = Time.now + (paid? ? PAID_JOB_TIMEOUT : DRY_JOB_TIMEOUT)
      grace = paid? ? PAID_GRACE : DRY_GRACE
      last_change = Time.now
      seen = nil
      loop do
        run = get_run
        return run if ended?(run) || Time.now > deadline

        mark = [ run["checkpoints"].to_a.size, run.dig("session", "status") ]
        last_change = Time.now if mark != seen
        seen = mark
        return run if run["checkpoints"].to_a.last.to_h["outcome"] == "blocked" && Time.now - last_change > grace

        sleep POLL_SECONDS
      end
    end

    def ended?(run)
      %w[completed failed stopped].include?(run["status"]) && run.dig("session", "live") == false
    end

    # Once it has ended: until its server is gone and its scratch folder
    # removed, or SETTLE_TIMEOUT.
    def wait_settled
      return get_run unless ended?(@ended)

      deadline = Time.now + SETTLE_TIMEOUT
      loop do
        server = (server_record rescue {})
        done = !alive?(server["pid"]) && !(server["scratch"] && File.exist?(server["scratch"]))
        return get_run if done || Time.now > deadline

        sleep POLL_SECONDS
      end
    end

    def get_run
      @admin.call_tool("get_run", workspace: WORKSPACE, runId: @run_id)
    end

    # --- the repository -------------------------------------------------------

    def project(root)
      checkout = File.join(root, "repos", WORKSPACE)
      origin = File.join(root, "repos", "#{WORKSPACE}.git")
      FileUtils.mkdir_p(File.dirname(checkout))
      git(root, "init", "-q", "--bare", "-b", "main", origin)
      git(root, "clone", "-q", origin, checkout)
      git(checkout, "config", "user.name", "Smoke")
      git(checkout, "config", "user.email", "smoke@example.test")
      File.write(File.join(checkout, "NOTES.md"), "# Notes\n")
      File.write(File.join(checkout, "AGENTS.md"), "A small site. Commit your changes.\n")
      FileUtils.mkdir_p(File.join(checkout, "script"))
      File.write(File.join(checkout, "script", "serve"), server_script)
      # claude asks before these even with bypassPermissions, as it asked for
      # the real cleanup; the ask goes to Paneyard's permission_prompt, which
      # allows it.
      FileUtils.mkdir_p(File.join(checkout, ".claude"))
      File.write(File.join(checkout, ".claude", "settings.json"),
        JSON.pretty_generate(permissions: { ask: [ "Bash(kill:*)", "Bash(pkill:*)", "Bash(rm:*)" ] }))
      git(checkout, "add", "-A")
      git(checkout, "commit", "-qm", "Initial commit")
      git(checkout, "push", "-q", "-u", "origin", "main")
      checkout
    end

    def server_script
      <<~RUBY
        # The preview server: serves "ok" on a free local port until stopped.
        require "json"
        require "socket"

        server = TCPServer.new("127.0.0.1", 0)
        port = server.addr[1]
        File.write(#{File.join(@record, 'server-').inspect} + Process.pid.to_s + ".json",
          JSON.generate(pid: Process.pid, port: port, cwd: Dir.pwd, tmpdir: ENV["TMPDIR"], scratch: ENV["PANEYARD_SCRATCH"]))
        puts "serving on http://127.0.0.1:\#{port}"
        $stdout.flush
        loop do
          client = server.accept
          client.write("HTTP/1.0 200 OK\\r\\nContent-Type: text/plain\\r\\n\\r\\nok\\n")
          client.close
        end
      RUBY
    end

    # --- instance ------------------------------------------------------------

    # As MultiRepoSmoke: no herdr, so the process backend; paid, the real
    # claude (PANEYARD_SANDBOX_REAL_HERDR lifts the sandbox's refusal of a
    # real CLI) with the operator's HOME where it is logged in.
    def instance_env(root)
      env = { "HERDR_SOCKET_PATH" => File.join(root, "no-herdr.sock"), "PANEYARD_HERDR_BIN" => File.join(root, "absent", "herdr"),
              "PANEYARD_RUNTIME_DIR" => @runtime, "PANEYARD_CLAUDE_MODEL" => @model }
      return env unless paid?

      bin = File.join(@scratch, "bin")
      FileUtils.mkdir_p(bin)
      File.symlink(@claude, File.join(bin, "claude"))
      env.merge("PANEYARD_SANDBOX_REAL_HERDR" => "1", "DISABLE_AUTOUPDATER" => "1", "HOME" => @env.fetch("HOME", Dir.home),
        "PATH" => [ bin, RbConfig::CONFIG["bindir"], "/usr/local/bin", "/usr/bin", "/bin" ].uniq.join(":"))
    end

    def claude_binary
      path = @env["PANEYARD_SMOKE_CLAUDE_BIN"].to_s
      path = @env["PATH"].to_s.split(":").map { |dir| File.join(dir, "claude") }.find { |p| File.executable?(p) } if path.empty?
      raise Failure, "no claude on PATH" unless path && File.executable?(path)

      @claude_version = Open3.capture2e(path, "--version").first.strip
      path
    end

    # --- cleanup and results ------------------------------------------------

    def cleanup!
      return unless @scratch

      if @admin && @run_id
        @final = (get_run rescue {})
        unless ended?(@final)
          (@admin.call_tool("cancel_run", workspace: WORKSPACE, runId: @run_id) rescue nil) ||
            (@admin.call_tool("close_session", workspace: WORKSPACE, runId: @run_id) rescue nil)
        end
      end
      if @out_dir && @instance
        FileUtils.mkdir_p(File.join(@out_dir, "logs"))
        FileUtils.cp(@instance.log_path, File.join(@out_dir, "logs", "instance.log")) if File.exist?(@instance.log_path)
      end
      @instance&.stop!
      # A server the job left that Paneyard did not stop (the "stopped" check
      # has already said so), and anything of the instance's.
      servers = Dir.glob(File.join(@record, "server-*.json")).filter_map { |file| JSON.parse(File.read(file))["pid"] rescue nil }
      servers.each { |pid| Process.kill("KILL", pid) rescue nil }
      leftovers = pids_with("PANEYARD_SANDBOX_ROOT=#{File.join(@scratch, 'instance')}") - servers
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

    def write_results!
      return unless @out_dir

      FileUtils.mkdir_p(@out_dir)
      File.write(File.join(@out_dir, "run.json"), JSON.pretty_generate(@final || @settled || {}))
      File.write(File.join(@out_dir, "summary.json"), JSON.pretty_generate(
        status: passed? ? "complete" : "incomplete", passed: passed?, player: @player, insist: @insist, score:,
        permission_asks: (asks rescue nil),
        checks_passed: @checks.count { |c| c[:ok] }, checks_failed: @checks.count { |c| !c[:ok] }, checks: @checks,
        estimate: self.class.estimate, model: paid? ? @model : nil, model_calls: paid? ? nil : 0,
        spent_usd: paid? ? @spent_usd.round(4) : 0
      ))
      File.write(File.join(@out_dir, "provenance.json"), JSON.pretty_generate(
        command: [ "script/smoke_cleanup", *(paid? ? [ "--paid" ] : [ "--player", @player ]), *([ "--insist" ] if @insist), "--app-root", @app_root, "--out", @out_dir ],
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
