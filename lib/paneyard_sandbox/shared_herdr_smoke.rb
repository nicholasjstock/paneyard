require "digest"
require "fileutils"
require "json"
require "open3"
require "securerandom"
require "socket"
require "time"
require "tmpdir"
require_relative "instance"
require_relative "mcp_client"
require_relative "../fake_herdr/server"

module PaneyardSandbox
  # script/smoke_shared_herdr_session: headless jobs sharing one named herdr
  # session (queue_run's herdrSession), against the REAL herdr binary, through
  # a real isolated Paneyard instance (PaneyardSandbox::Instance: this
  # checkout's bin/production with Puma, Solid Queue and the real recurring
  # schedule). The agent is script/smoke_claude, so no model is called.
  #
  # Everything lives in one scratch directory, removed at the end, pass or
  # fail: HOME and every XDG directory point into it, so herdr's sessions,
  # sockets, config and worktrees, Claude's config and Paneyard's database and
  # runtime files are all there. The shared session has a random scratch
  # name. The "operator's herdr" Paneyard notifies is a recorder
  # (FakeHerdr::Server) on a scratch socket, which is how the blocked
  # notification is counted; the operator's own herdr, daemon and sessions are
  # never addressed.
  class SharedHerdrSmoke
    class Failure < StandardError; end

    POLL_SECONDS = 0.5

    def initialize(app_root:, out_dir: nil, out: $stdout, herdr_bin: nil)
      @app_root = File.expand_path(app_root)
      @out_dir = out_dir && File.expand_path(out_dir)
      @out = out
      @herdr_bin = herdr_bin || find_herdr
      @checks = []
      @session = "smoke-#{SecureRandom.hex(3)}"
      @jobs = {}
    end

    def call
      @started_at = Time.now.utc
      @scratch = File.realpath(Dir.mktmpdir("pyds"))
      prepare_scratch!
      @recorder = FakeHerdr::Server.new(socket_path: File.join(@scratch, "op.sock")).start
      @instance = Instance.new(app_root: @app_root, root: @scratch, env: instance_env, fake_herdr: false)
      say("smoke: herdr #{herdr_version} at #{@herdr_bin}; shared session #{@session}; scratch #{@scratch}")
      @instance.start!
      @admin = McpClient.new("#{@instance.url}/mcp/admin", timeout: 60)
      register_projects!
      shared_session_scenarios
      stale_id_scenario
      own_session_scenario
      passed?
    rescue Failure, Instance::Error, McpClient::Error, SystemCallError, KeyError => error
      record("setup or scenario aborted", false, "#{error.class}: #{error.message}")
      false
    ensure
      cleanup!
      write_results!
      say(passed? ? "smoke: all #{@checks.size} checks passed" : "smoke: #{@checks.count { |c| !c[:ok] }} of #{@checks.size} checks FAILED")
    end

    def passed?
      @checks.any? && @checks.all? { |check| check[:ok] }
    end

    private

    # --- scenarios --------------------------------------------------------

    def shared_session_scenarios
      queue_shared(:alpha_finish, "alpha", "[smoke: idle]")
      queue_shared(:alpha_stop, "alpha", "[smoke: idle]")
      queue_shared(:beta_timeout, "beta", "[smoke: idle]", timeoutMinutes: 1)
      queue_shared(:beta_blocked, "beta", "[smoke: blocked]")
      %i[alpha_finish alpha_stop beta_timeout].each { |job| wait_for(job, 120) { |run| run["checkpoints"]&.any? } }
      wait_for(:beta_blocked, 120) { |run| run.dig("session", "agentStatus") == "blocked" }
      @blocked_at = Time.now
      @jobs.each_value { |job| job[:pid] = agent_pid(job) }

      check("four jobs in two projects, queued headless with one herdrSession, started one herdr server") do
        sessions = @jobs.values.map { |job| job[:run].dig("session", "herdrSession") }.uniq
        expect(sessions == [ @session ], "jobs' herdr sessions: #{sessions}")
        expect(running_sessions == [ @session ], "running herdr sessions: #{running_sessions}")
        servers = server_pids(@session)
        expect(servers.size == 1, "herdr servers for #{@session}: #{servers}")
        @server_pid = servers.first
        "server pid #{@server_pid}; agent pids #{@jobs.transform_values { |job| job[:pid] }}"
      end

      check("each project has one primary workspace, with its jobs under it") do
        listed = workspaces
        %w[alpha beta].map do |project|
          repo = @projects.fetch(project)
          ours = listed.select { |workspace| workspace.dig("worktree", "repo_root") == repo }
          primaries = ours.reject { |workspace| workspace.dig("worktree", "is_linked_worktree") }
          jobs = @jobs.values.select { |job| job[:project] == project }
          expect(primaries.size == 1 && primaries.first.dig("worktree", "checkout_path") == repo, "#{project} primaries: #{primaries}")
          linked = ours.select { |workspace| workspace.dig("worktree", "is_linked_worktree") }
          expect(linked.map { |w| "#{@session}//#{w['workspace_id']}" }.sort == jobs.map { |job| workspace_id(job) }.sort,
            "#{project} job workspaces #{linked.map { |w| w['workspace_id'] }} vs Paneyard's #{jobs.map { |job| workspace_id(job) }}")
          expect(linked.map { |w| w.dig("worktree", "checkout_path") }.sort == jobs.map { |job| job[:run]["worktree"] }.sort,
            "#{project} job worktrees differ")
          "#{project}: primary #{primaries.first['workspace_id']}, jobs #{linked.map { |w| w['workspace_id'] }.join(', ')}"
        end.join("; ")
      end

      check("finishing one (job_finished) closes only its workspace") do
        @admin.call_tool("send_session_message", runId: run_id(:alpha_finish), workspace: "alpha", message: "Now finish. [smoke: finish]")
        run = wait_for(:alpha_finish, 90) { |detail| detail.dig("session", "finalizationCompletedAt") }
        expect(run["status"] == "completed", "status #{run['status']}")
        only_its_workspace_closed(:alpha_finish)
      end

      check("stopping one (close_session) closes only its workspace") do
        @admin.call_tool("close_session", runId: run_id(:alpha_stop), workspace: "alpha")
        run = wait_for(:alpha_stop, 60) { |detail| detail["status"] == "completed" }
        expect(run.dig("session", "live") == false, "still live")
        only_its_workspace_closed(:alpha_stop)
      end

      check("timing one out (timeoutMinutes 1) closes only its workspace") do
        run = wait_for(:beta_timeout, 180) { |detail| detail["status"] == "failed" }
        expect(run["checkpoints"].last["summary"].to_s.include?("timeoutMinutes 1"), "last checkpoint: #{run['checkpoints'].last}")
        only_its_workspace_closed(:beta_timeout)
      end

      check("a job whose agent turned blocked produced one notification") do
        # The reconciler runs every 30 s: let it see the blocked agent again.
        sleep 0.5 until Time.now - @blocked_at > 70
        title = "Run #{run_id(:beta_blocked)} is waiting for you"
        shown = @recorder.requests_for("notification.show").select { |params| params["title"].to_s.include?(title) }
        expect(shown.size == 1, "#{shown.size} notifications titled #{title.inspect}")
        expect(shown.first["body"].to_s.include?("herdr session attach #{@session}"), "body #{shown.first['body'].inspect}")
        "one, #{(Time.now - @blocked_at).round}s after it turned blocked: #{shown.first['body'].to_s[0, 80]}"
      end

      @admin.call_tool("close_session", runId: run_id(:beta_blocked), workspace: "beta") if get_run(:beta_blocked).dig("session", "live")
      wait_for(:beta_blocked, 60) { |detail| detail.dig("session", "live") == false }
      check("the shared session outlives its last job") do
        expect(running_sessions == [ @session ] && server_pids(@session) == [ @server_pid ], "running: #{running_sessions}")
        "server pid #{@server_pid} still running, #{workspaces.size} primary workspace(s) left"
      end
    end

    # Ids restart from w1 when a session's server restarts, so a finished
    # job's stored id can name another job's workspace by then. Paneyard
    # closes a job's stored id when it ends it (RunSessionRunner
    # .close_herdr_workspace: finish!, a lost pane); here a finished job's
    # stale id is closed that way after the restart.
    def stale_id_scenario
      herdr("session", "stop", @session, "--json")
      wait_until(30, "#{@session} to stop") { !running_sessions.include?(@session) }
      queue_shared(:gamma, "alpha", "[smoke: idle]")
      wait_for(:gamma, 120) { |run| run["checkpoints"]&.any? }
      @jobs[:gamma][:pid] = agent_pid(@jobs[:gamma])

      check("after the shared server stopped, a new job started it again") do
        servers = server_pids(@session)
        expect(servers.size == 1 && servers != [ @server_pid ], "servers #{servers}, before #{@server_pid}")
        @server_pid = servers.first
        "new server pid #{@server_pid}; the new job is #{workspace_id(@jobs[:gamma])}"
      end

      check("closing a finished job's stale workspace id does not close another job's workspace") do
        stale = (@jobs.keys - [ :gamma ]).find { |key| workspace_id(@jobs[key]) == workspace_id(@jobs[:gamma]) }
        expect(stale, "no finished job had id #{workspace_id(@jobs[:gamma])}, so there is nothing stale to close")
        output, ok = @instance.run("bin/rails", "runner",
          "session = Run.find_by!(run_id: #{run_id(stale).inspect}).latest_session; " \
          "Orchestrator::RunSessionRunner.send(:close_herdr_workspace, session); puts session.herdr_workspace_id")
        expect(ok, "rails runner failed: #{output.lines.last(5).join}")
        sleep 1
        ids = workspaces.map { |workspace| "#{@session}//#{workspace['workspace_id']}" }
        expect(ids.include?(workspace_id(@jobs[:gamma])), "#{workspace_id(@jobs[:gamma])} was closed through #{stale}'s stale id")
        expect(alive?(@jobs[:gamma][:pid]), "the new job's agent (pid #{@jobs[:gamma][:pid]}) is gone")
        expect(get_run(:gamma).dig("session", "live"), "the new job's session ended")
        "closed #{stale}'s #{output.lines.last.strip}; the new job's workspace and agent are still there"
      end
    end

    def own_session_scenario
      queue(:delta, "beta", "[smoke: idle]")
      run = wait_for(:delta, 120) { |detail| detail["checkpoints"]&.any? }
      own = run.dig("session", "herdrSession").to_s

      check("a job without herdrSession gets a session of its own") do
        expect(own.start_with?("pyd-"), "herdr session #{own.inspect}")
        expect(running_sessions.sort == [ @session, own ].sort, "running: #{running_sessions}")
        "#{own}, beside #{@session}"
      end

      check("ending that job stops its own session, and only it") do
        gamma_alive = alive?(@jobs[:gamma][:pid])
        @admin.call_tool("close_session", runId: run_id(:delta), workspace: "beta")
        wait_for(:delta, 60) { |detail| detail.dig("session", "live") == false }
        wait_until(30, "#{own} to stop") { !running_sessions.include?(own) }
        expect(server_pids(own).empty?, "#{own} server still running")
        expect(server_pids(@session) == [ @server_pid ], "shared server #{server_pids(@session)}, was #{@server_pid}")
        expect(alive?(@jobs[:gamma][:pid]) || !gamma_alive, "the shared session's job died")
        "#{own} stopped; #{@session} still running its job"
      end

      @admin.call_tool("close_session", runId: run_id(:gamma), workspace: "alpha") if get_run(:gamma).dig("session", "live")
    end

    def only_its_workspace_closed(key)
      job = @jobs.fetch(key)
      expect(running_sessions.include?(@session), "the shared session #{@session} was stopped with it")
      ids = workspaces.map { |workspace| "#{@session}//#{workspace['workspace_id']}" }
      expect(!ids.include?(workspace_id(job)), "its workspace #{workspace_id(job)} is still open")
      expect(!alive?(job[:pid]), "its agent (pid #{job[:pid]}) is still running")
      others = @jobs.reject { |other, _| other == key || @ended.to_a.include?(other) }
      dead = others.reject { |_, other| alive?(other[:pid]) && ids.include?(workspace_id(other)) }
      expect(dead.empty?, "also gone: #{dead.keys.join(', ')}")
      expect(server_pids(@session) == [ @server_pid ], "shared server #{server_pids(@session)}, was #{@server_pid}")
      (@ended ||= []) << key
      "#{workspace_id(job)} closed; #{others.keys.join(', ')} still running in server #{@server_pid}"
    end

    # --- Paneyard ---------------------------------------------------------

    def register_projects!
      @projects = %w[alpha beta].to_h do |name|
        checkout = File.join(@scratch, "repos", name, "checkout")
        origin = File.join(@scratch, "repos", name, "origin.git")
        git(@scratch, "init", "-q", "--bare", "-b", "main", origin)
        git(@scratch, "clone", "-q", origin, checkout)
        File.write(File.join(checkout, "README.md"), "Smoke project #{name}.\n")
        git(checkout, "add", "README.md")
        git(checkout, "-c", "user.name=Smoke", "-c", "user.email=smoke@example.test", "commit", "-qm", "Initial commit")
        git(checkout, "push", "-q", "-u", "origin", "main")
        @admin.call_tool("register_workspace", path: checkout, name:)
        [ name, checkout ]
      end
    end

    def queue_shared(key, project, directive, **config)
      queue(key, project, directive, herdrSession: @session, **config)
    end

    def queue(key, project, directive, **config)
      result = @admin.call_tool("queue_run", workspace: project, task: "Smoke test job #{key} #{directive}",
        mode: "headless", finishPolicy: "local_handoff", **config)
      @jobs[key] = { project:, run_id: result.fetch("runId") }
    end

    def run_id(key)
      @jobs.fetch(key).fetch(:run_id)
    end

    def workspace_id(job)
      job[:run].dig("session", "herdrWorkspace")
    end

    def get_run(key)
      @admin.call_tool("get_run", runId: run_id(key), workspace: @jobs.fetch(key)[:project])
    end

    def wait_for(key, timeout)
      deadline = Time.now + timeout
      loop do
        run = get_run(key)
        @jobs[key][:run] = run if run["session"]
        return run if yield(run)
        if run["status"] == "failed" && run["launchError"]
          raise Failure, "#{key} failed to launch: #{run['launchError']}"
        end
        raise Failure, "#{key}: timed out after #{timeout}s; last state #{JSON.generate(run)[0, 600]}" if Time.now > deadline

        sleep POLL_SECONDS
      end
    end

    # --- herdr, always the scratch one -------------------------------------

    def herdr(*args)
      output, error, status = Open3.capture3(herdr_env, @herdr_bin, *args)
      raise Failure, "herdr #{args.join(' ')}: #{error.strip.empty? ? output : error}" unless status.success?

      output
    end

    def running_sessions
      JSON.parse(herdr("session", "list", "--json")).fetch("sessions").select { |s| s["running"] }.map { |s| s["name"] }
    end

    def socket(name)
      JSON.parse(herdr("session", "list", "--json")).fetch("sessions").find { |s| s["name"] == name }&.fetch("socket_path")
    end

    def rpc(method, **params)
      path = socket(@session) or raise Failure, "no socket for #{@session}"
      UNIXSocket.open(path) do |connection|
        connection.puts(JSON.generate(id: "smoke", method:, params:))
        reply = JSON.parse(connection.gets)
        raise Failure, "herdr #{method}: #{reply['error']}" if reply["error"]

        reply.fetch("result")
      end
    end

    def workspaces
      rpc("workspace.list").fetch("workspaces")
    end

    def agent_pid(job)
      pane = job[:run].dig("session", "pane").to_s.split("//", 2).last
      rpc("pane.process_info", pane_id: pane).dig("process_info", "foreground_processes", 0, "pid")
    end

    # herdr server processes for a session, found by their command line and
    # by the scratch config they run with (never anyone else's).
    def server_pids(name)
      scratch_pids.select do |pid|
        File.read("/proc/#{pid}/cmdline").split("\0").each_cons(3).include?([ "--session", name, "server" ])
      rescue SystemCallError
        false
      end
    end

    def scratch_pids
      marker = "XDG_CONFIG_HOME=#{herdr_env.fetch('XDG_CONFIG_HOME')}"
      Dir.glob("/proc/[0-9]*").filter_map do |dir|
        pid = File.basename(dir).to_i
        pid if pid != Process.pid && File.read("#{dir}/environ").split("\0").include?(marker)
      rescue SystemCallError
        nil
      end
    end

    def herdr_version
      herdr("--version").strip
    end

    # --- scratch setup ------------------------------------------------------

    def prepare_scratch!
      %w[home config state data cache bin wt].each { |dir| FileUtils.mkdir_p(File.join(@scratch, dir)) }
      FileUtils.mkdir_p(File.join(@scratch, "run"), mode: 0o700)
      FileUtils.mkdir_p(File.join(@scratch, "config", "herdr"))
      File.write(File.join(@scratch, "config", "herdr", "config.toml"), <<~TOML)
        onboarding = false
        [terminal]
        default_shell = "#{File.join(@scratch, 'bin', 'shell')}"
        shell_mode = "non_login"
        [update]
        version_check = false
        manifest_check = false
        [worktrees]
        directory = "#{File.join(@scratch, 'wt')}"
      TOML
      # A plain shell for every pane, with the stand-in first on its PATH and
      # nothing of this process's Ruby or Bundler setup.
      write_executable("shell", <<~SH)
        #!/bin/bash
        for name in $(compgen -e | grep -E '^(BUNDLE|BUNDLER_|RUBYOPT|RUBYLIB|GEM_)'); do unset "$name"; done
        export PATH="#{File.join(@scratch, 'bin')}:$PATH" PS1='$ '
        exec /bin/bash --noprofile --norc -i
      SH
      # herdr knows claude by its process name: a link to ruby called claude.
      FileUtils.mkdir_p(File.join(@scratch, "bin", "rb"))
      File.symlink(RbConfig.ruby, File.join(@scratch, "bin", "rb", "claude"))
      write_executable("claude", <<~SH)
        #!/bin/bash
        exec "#{File.join(@scratch, 'bin', 'rb', 'claude')}" "#{File.join(@app_root, 'script', 'smoke_claude')}" "$@"
      SH
    end

    def write_executable(name, content)
      path = File.join(@scratch, "bin", name)
      File.write(path, content)
      File.chmod(0o755, path)
    end

    def herdr_env
      @herdr_env ||= scrubbed_env.merge(
        "HOME" => File.join(@scratch, "home"),
        "XDG_CONFIG_HOME" => File.join(@scratch, "config"),
        "XDG_STATE_HOME" => File.join(@scratch, "state"),
        "XDG_DATA_HOME" => File.join(@scratch, "data"),
        "XDG_CACHE_HOME" => File.join(@scratch, "cache"),
        "XDG_RUNTIME_DIR" => File.join(@scratch, "run"),
        "PATH" => [ RbConfig::CONFIG["bindir"], File.dirname(@herdr_bin), "/usr/local/bin", "/usr/bin", "/bin" ].uniq.join(":")
      )
    end

    # What this shell may carry from a herdr pane, a plugin daemon or
    # Bundler: unset, so nothing reaches the operator's herdr or state.
    def scrubbed_env
      pattern = /\A(HERDR_|PANEYARD_|BUNDLE|BUNDLER_|GEM_|CLAUDE_|CODEX_|(RUBYOPT|RUBYLIB|RAILS_ENV|RACK_ENV|SECRET_KEY_BASE|PORT|PIDFILE|BINDING)\z)/
      ENV.keys.grep(pattern).to_h { |key| [ key, nil ] }
    end

    def instance_env
      base = Instance.new(app_root: @app_root, root: @scratch).env.keys
      herdr_env.reject { |key, value| value.nil? && base.include?(key) }.merge(
        "PANEYARD_SANDBOX_REAL_HERDR" => "1",
        "PANEYARD_HERDR_BIN" => @herdr_bin,
        "HERDR_SOCKET_PATH" => File.join(@scratch, "op.sock"),
        "PANEYARD_RUNTIME_DIR" => File.join(@scratch, "run_sessions"),
        "PANEYARD_MAX_CONCURRENT_RUNS" => "8",
        "CLAUDE_CONFIG_DIR" => File.join(@scratch, "home", ".claude"),
        "CODEX_HOME" => File.join(@scratch, "home", ".codex")
      )
    end

    def find_herdr
      candidate = ENV["PANEYARD_HERDR_BIN"].to_s.empty? ? nil : ENV["PANEYARD_HERDR_BIN"]
      candidate ||= ENV["PATH"].to_s.split(":").map { |dir| File.join(dir, "herdr") }.find { |path| File.executable?(path) }
      candidate || raise(Failure, "no herdr binary on PATH (or PANEYARD_HERDR_BIN)")
    end

    # --- cleanup and results -----------------------------------------------

    # Everything this run made: the instance, every herdr session in the
    # scratch config, any process still running with it, and the directory.
    def cleanup!
      return unless @scratch

      @instance&.stop!
      @recorder&.stop
      collect_logs!
      if File.directory?(File.join(@scratch, "config", "herdr"))
        (JSON.parse(herdr("session", "list", "--json"))["sessions"] rescue []).each do |session|
          next if session["default"]

          Open3.capture3(herdr_env, @herdr_bin, "session", "stop", session["name"], "--json")
        end
      end
      %w[TERM KILL].each do |signal|
        scratch_pids.each { |pid| Process.kill(signal, pid) rescue nil }
        deadline = Time.now + 5
        sleep 0.1 while scratch_pids.any? && Time.now < deadline
      end
      leftovers = scratch_pids
      FileUtils.rm_rf(@scratch)
      record("cleanup: no process or file left behind", leftovers.empty? && !File.exist?(@scratch),
        leftovers.empty? ? "removed #{@scratch}" : "still running: #{leftovers}")
    end

    def collect_logs!
      return unless @out_dir

      FileUtils.mkdir_p(@out_dir)
      FileUtils.cp(@instance.log_path, File.join(@out_dir, "instance.log")) if @instance && File.exist?(@instance.log_path)
      Dir.glob(File.join(@scratch, "run_sessions", "herdr-sessions", "*", "herdr-session.log")).each do |log|
        FileUtils.cp(log, File.join(@out_dir, "herdr-session-#{File.basename(File.dirname(log))}.log"))
      end
    end

    def write_results!
      return unless @out_dir

      FileUtils.mkdir_p(@out_dir)
      File.write(File.join(@out_dir, "summary.json"), JSON.pretty_generate(
        status: passed? ? "complete" : "incomplete", passed: passed?,
        checks_passed: @checks.count { |c| c[:ok] }, checks_failed: @checks.count { |c| !c[:ok] }, checks: @checks,
        model_calls: 0
      ))
      File.write(File.join(@out_dir, "provenance.json"), JSON.pretty_generate(
        command: [ "script/smoke_shared_herdr_session", @out_dir ],
        commit: (git(@app_root, "rev-parse", "HEAD") rescue nil),
        dirty: (!git(@app_root, "status", "--porcelain", "--untracked-files=no").empty? rescue nil),
        herdr: (herdr_version rescue nil), herdr_bin: @herdr_bin, ruby: RUBY_VERSION, host: Socket.gethostname,
        started_at: @started_at&.iso8601, finished_at: Time.now.utc.iso8601
      ))
    end

    # --- helpers ---------------------------------------------------------

    def check(name)
      started = Time.now
      detail = yield
      record(name, true, detail, Time.now - started)
    rescue Failure, McpClient::Error, KeyError, SystemCallError => error
      record(name, false, error.message, Time.now - started)
    end

    def record(name, ok, detail, seconds = nil)
      @checks << { name:, ok:, detail: detail.to_s, seconds: seconds&.round(1) }.compact
      say("  #{ok ? 'PASS' : 'FAIL'} #{name}#{seconds ? " (#{seconds.round(1)}s)" : ''}\n       #{detail}")
    end

    def expect(condition, message)
      raise Failure, message unless condition
    end

    def wait_until(timeout, what)
      deadline = Time.now + timeout
      until yield
        raise Failure, "timed out after #{timeout}s waiting for #{what}" if Time.now > deadline

        sleep POLL_SECONDS
      end
    end

    def alive?(pid)
      return false unless pid

      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    def git(dir, *args)
      output, status = Open3.capture2e(herdr_env.slice("HOME"), "git", "-C", dir, *args)
      raise Failure, "git #{args.join(' ')}: #{output}" unless status.success?

      output.strip
    end

    def say(text)
      @out.puts(text)
      @out.flush
    end
  end
end
