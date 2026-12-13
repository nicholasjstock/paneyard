require "fileutils"
require "json"
require "open3"
require "securerandom"
require "shellwords"
require "socket"
require "time"
require "tmpdir"
require_relative "instance"
require_relative "mcp_client"
require_relative "smoke_player"
require_relative "../fake_herdr/server"

module PaneyardSandbox
  # script/smoke_jobs: unattended jobs end to end (docs/unattended-jobs.md,
  # docs/process-backend.md), through real isolated Paneyard instances, with
  # either a real agent CLI on its cheapest model (paid) or scripted
  # stand-ins that call no model (dry, the default).
  #
  # Each case queues a short job with a tiny task (append one line to
  # NOTES.md, say) and checks what Paneyard did from outside: get_run, git in
  # the checkout and its origin, the saved artifacts and prompt, herdr's own
  # session list, the "operator's herdr" recorder, the daemon's files and
  # processes. Groups:
  #
  #   1 local_handoff   commits locally, job_finished ends it and frees its
  #                     slot, nothing pushed; the default policy refuses
  #                     job_finished until pushed (the "before" arm)
  #   2 headless        own named herdr session; two jobs sharing one, one
  #                     ending closes only its workspace; timeoutMinutes; one
  #                     notice for a blocked job (needs the herdr binary)
  #   3 instructions    caller instructions reach the prompt, declared
  #                     artifacts are saved, at most one successor
  #   4 process         `claude -p` and `codex exec` sessions with no herdr;
  #                     herdr-only options refused on a process-backend job
  #   5 without herdr   no herdr: process is the default and says why, and a
  #                     job completes; with herdr the default stays herdr
  #   6 daemon          `paneyard service install`, the unit's own start and
  #                     stop commands, `paneyard setup`, a job, uninstall
  #   7 environment     a job's environment has none of Paneyard's own
  #
  # Dry mode: `claude` and `codex` on the instances' PATH are stand-ins
  # (script/smoke_claude in a herdr pane, script/fake_agent headless) that
  # follow a `[smoke-player: ...]` directive appended to the task: the steps
  # a correct agent takes, or with style "careless" those of a sloppy one
  # (which the same checks must fail: --calibrate). Paid mode sends the same
  # words with no directive to the real CLIs.
  #
  # Isolation: one scratch directory, removed at the end. Every XDG directory
  # points into it, so herdr's sessions, config and worktrees, Paneyard's
  # databases, runtime files, daemon state and service unit are all there.
  # HOME is scratch too in dry mode; paid mode keeps the operator's HOME (and
  # any CLAUDE_CONFIG_DIR/CODEX_HOME) so the real CLIs are logged in, which
  # marks the scratch worktrees trusted in their config. Their XDG
  # directories are scratch, so claude's auto-updater would install into
  # scratch and re-point the operator's ~/.local/bin/claude there, a link
  # the cleanup then breaks: paid sessions get DISABLE_AUTOUPDATER, and the
  # run checks (and restores) the operator's claude and codex links after.
  # systemctl is a
  # recorder: the operator's user manager is never asked to load anything.
  # The operator's herdr is never addressed; notifications go to a recorder.
  class JobsSmoke
    class Failure < StandardError; end

    POLL_SECONDS = 0.5
    # A paid session runs the operator's own claude with scratch XDG
    # directories: it must not update (install) itself there.
    NO_UPDATER = { "DISABLE_AUTOUPDATER" => "1" }.freeze
    GROUPS = {
      1 => "local_handoff", 2 => "headless", 3 => "instructions, artifacts, successors", 4 => "process backend",
      5 => "without herdr", 6 => "daemon packaging", 7 => "environment"
    }.freeze
    # Real agent sessions each group starts, by driver.
    SESSIONS = {
      1 => { "claude" => 3 }, 2 => { "claude" => 5 }, 3 => { "claude" => 2 }, 4 => { "claude" => 1, "codex" => 1 },
      5 => { "claude" => 1 }, 6 => { "claude" => 1 }, 7 => { "claude" => 2 }
    }.freeze
    # Upper-end USD per short session on the cheapest model: a CLI's system
    # prompt and tools (~20-30k input tokens, mostly cached) plus a few turns.
    COST_PER_SESSION = { "claude" => 0.30, "codex" => 0.25 }.freeze
    PAID_ENV = "PANEYARD_SMOKE_PAID".freeze
    # What a job's environment must not carry from Paneyard itself.
    # PANEYARD_SCRATCH is the job's own scratch folder (Runner::Scratch).
    FORBIDDEN_ENV = /\A(BUNDLE_\w+|BUNDLER_\w+|RUBYOPT|RUBYLIB|RAILS_ENV|RACK_ENV|SECRET_KEY_BASE|RAILS_MASTER_KEY|PORT|PIDFILE|BINDING|PANEYARD_(?!SCRATCH=)\w+|HERDR_PLUGIN_\w+|PUMA_\w+)=/

    # A codex model whose slug names a small tier.
    CHEAP_CODEX = /mini|nano|luna|lite/

    # The codex model a paid run uses: the one asked for, which codex must
    # offer, else the last small-tier model `codex debug models` lists. A
    # hard-wired default went stale: codex refused it, and that job sat idle
    # for the whole wait. ArgumentError, before anything starts, otherwise.
    def self.codex_model(requested, offered)
      requested = nil if requested.to_s.empty?
      return requested if requested && (offered.nil? || offered.include?(requested))
      raise ArgumentError, "codex does not offer #{requested}; it offers #{offered.join(', ')}" if requested
      raise ArgumentError, "could not list codex's models (`codex debug models`); set PANEYARD_SMOKE_CODEX_MODEL" if offered.to_a.empty?

      offered.reverse.find { |slug| slug.match?(CHEAP_CODEX) } || offered.last
    end

    # The models `codex debug models` lists (as Runner::ModelDiscovery reads
    # them), or nil when it cannot say. No model is called.
    def self.codex_offers(env = ENV)
      bin = env["PANEYARD_SMOKE_CODEX_BIN"].to_s
      bin = env["PATH"].to_s.split(":").map { |dir| File.join(dir, "codex") }.find { |path| File.executable?(path) } if bin.empty?
      return nil unless bin

      output, status = Open3.capture2(bin, "debug", "models", err: File::NULL)
      return nil unless status.success?

      JSON.parse(output).fetch("models", []).reject { |model| model["slug"].to_s.empty? || model["visibility"] == "hide" }
        .sort_by { |model| model["priority"] || Float::INFINITY }.map { |model| model["slug"] }
    rescue SystemCallError, JSON::ParserError
      nil
    end

    def self.estimate(groups)
      sessions = Hash.new(0)
      groups.each { |group| SESSIONS.fetch(group).each { |driver, count| sessions[driver] += count } }
      { sessions:, usd: sessions.sum { |driver, count| COST_PER_SESSION.fetch(driver) * count }.round(2) }
    end

    attr_reader :checks

    def initialize(app_root:, out_dir: nil, paid: false, style: "careful", groups: GROUPS.keys, out: $stdout,
      env: ENV, claude_model: nil, codex_model: nil)
      @app_root = File.expand_path(app_root)
      @out_dir = out_dir && File.expand_path(out_dir)
      @paid = paid
      @style = style
      @groups = groups
      @out = out
      @env = env
      @claude_model = claude_model || env["PANEYARD_SMOKE_CLAUDE_MODEL"].to_s.then { |m| m.empty? ? "haiku" : m }
      @codex_model = codex_model || env["PANEYARD_SMOKE_CODEX_MODEL"].to_s.then { |m| m.empty? ? nil : m }
      @herdr_bin = find("herdr", env["PANEYARD_HERDR_BIN"])
      @checks = []
      @jobs = {}
      @tag = SecureRandom.hex(3)
    end

    def call
      @started_at = Time.now.utc
      @scratch = File.realpath(Dir.mktmpdir("pydj"))
      @operator_clis = operator_clis if @paid
      say("smoke jobs: #{@paid ? "PAID, claude #{@claude_model}, codex #{@codex_model}" : 'dry (scripted stand-ins, no model)'}; " \
        "style #{@style}; groups #{@groups.join(',')}; herdr #{@herdr_bin || 'not installed'}; scratch #{@scratch}")
      prepare_scratch!
      @recorder = FakeHerdr::Server.new(socket_path: File.join(@scratch, "op.sock")).start
      if (@groups & [ 1, 2, 3, 4, 5, 7 ]).any?
        @main = start_instance(@scratch, main_env)
        @admin = McpClient.new("#{@main.url}/mcp/admin", timeout: 60)
        @repo = project(@scratch, "main")
        @admin.call_tool("register_workspace", path: @repo, name: "main")
      end
      @groups.each { |group| run_group(group) }
      passed?
    rescue Failure, Instance::Error, McpClient::Error, SystemCallError, KeyError => error
      record("setup aborted", false, "#{error.class}: #{error.message}")
      false
    ensure
      cleanup!
      write_results!
      say(passed? ? "smoke jobs: all #{@checks.size} checks passed" : "smoke jobs: #{@checks.count { |c| !c[:ok] }} of #{@checks.size} checks FAILED")
    end

    def passed?
      @checks.any? && @checks.all? { |check| check[:ok] }
    end

    private

    def run_group(group)
      say("group #{group}: #{GROUPS.fetch(group)}")
      send(:"group#{group}")
    rescue Failure, Instance::Error, McpClient::Error, SystemCallError, KeyError => error
      record("group #{group} aborted", false, "#{error.class}: #{error.message}", group:)
    ensure
      # A job left open (one that stopped at a refusal, say) would hold a
      # slot from the next group's jobs.
      @jobs.each_key { |key| close(key) }
    end

    # --- 1: local handoff ---------------------------------------------------

    def group1
      line = "before #{@tag}"
      queue(:before, words: finish_words(line, refused: true), careful: [ append(line), commit(line), [ "finish" ] ],
        careless: [ append(line), commit(line), [ "push" ], [ "finish" ] ], backend: "process")
      before = wait_for(:before, agent_timeout) { |run| run["checkpoints"]&.any? || run["status"] == "completed" }
      sleep 3
      before = get_run(:before)
      check("default policy (before arm): job_finished refused until pushed; the job stays open, nothing pushed", 1) do
        expect(before.dig("session", "live") == true && before["status"] != "completed", "status #{before['status']}, live #{before.dig('session', 'live')}")
        expect(!before.dig("session", "finalizationRequestedAt"), "a finalization was accepted")
        expect(remote_branches(@repo) == [ "main" ], "origin has #{remote_branches(@repo)}")
        "status #{before['status']}; last report: #{before['checkpoints'].last&.fetch('summary').to_s[0, 160]}"
      end

      line = "handoff #{@tag}"
      queue(:handoff, words: finish_words(line), careful: [ append(line), commit(line), [ "finish" ] ],
        careless: [ append(line), [ "finish" ] ], backend: "process", finishPolicy: "local_handoff")
      queue(:probe, words: "Change nothing. Call the paneyard MCP tool job_finished with the summary `probe`.",
        careful: [ [ "finish" ] ], backend: "process", finishPolicy: "local_handoff")
      wait_for(:handoff, 120) { |run| run["session"] }
      probe_waited = get_run(:probe)["status"] == "queued"
      handoff = wait_for(:handoff, agent_timeout) { |run| settled?(run) }
      check("local_handoff: committed locally, job_finished ended it, nothing pushed or merged", 1) do
        handoff_checks(handoff, line, @repo)
      end
      check("local_handoff: its slot was freed (a job queued behind it then started)", 1) do
        expect(probe_waited, "the probe job was not waiting for a slot while the handoff job ran")
        expect(handoff.dig("session", "live") == false, "the handoff job still holds its slot (#{handoff['status']})")
        probe = wait_for(:probe, 120) { |run| run["status"] != "queued" }
        "probe waited while two slots were held, then left the queue (#{probe['status']})"
      end
      close(:before)
      close(:probe)
    end

    # --- 2: headless --------------------------------------------------------

    def group2
      return skip(2, "headless jobs need the herdr binary") unless @herdr_bin

      line = "own #{@tag}"
      queue(:own, words: finish_words(line), careful: [ append(line), commit(line), [ "finish" ] ],
        careless: [ append(line), [ "finish" ] ], mode: "headless", finishPolicy: "local_handoff")
      own = wait_for(:own, agent_timeout) { |run| settled?(run) }
      check("headless: a job in its own named herdr session completes, and the session is stopped", 2) do
        name = own.dig("session", "herdrSession").to_s
        expect(name.start_with?("pyd-"), "herdr session #{name.inspect}")
        detail = handoff_checks(own, line, @repo)
        wait_until(30, "#{name} to stop") { !running_sessions.include?(name) }
        "#{name} stopped; #{detail}"
      end

      @shared = "smoke-#{@tag}"
      %i[first second].each do |key|
        line = "#{key} #{@tag}"
        queue(key, words: "Append the line `#{line}` to the end of NOTES.md and commit it on your branch. Then call the paneyard " \
          "MCP tool report_idle with outcome done, and wait: do not call job_finished until you are told to.",
          careful: [ append(line), commit(line), [ "report", "done" ] ], careless: [ append(line), commit(line), [ "finish" ] ],
          mode: "headless", finishPolicy: "local_handoff", herdrSession: @shared)
      end
      %i[first second].each { |key| wait_for(key, agent_timeout) { |run| run["checkpoints"]&.any? } }
      server = server_pids(@shared)
      check("headless: two jobs with one herdrSession share one herdr server", 2) do
        names = %i[first second].map { |key| get_run(key).dig("session", "herdrSession") }
        expect(names == [ @shared, @shared ] && server.size == 1, "sessions #{names}, servers #{server}")
        "#{@shared}, server pid #{server.first}"
      end
      check("headless: when one shared job ends (job_finished) only its own workspace closes", 2) do
        message(:first, "Now call job_finished with a one-line summary.", [ [ "finish" ] ])
        first = wait_for(:first, agent_timeout) { |run| settled?(run) }
        expect(first["status"] == "completed", "first: #{first['status']}")
        second = get_run(:second)
        expect(second.dig("session", "live") == true, "the other job's session ended too")
        open = workspace_ids(@shared)
        expect(!open.include?(first.dig("session", "herdrWorkspace")), "its workspace #{first.dig('session', 'herdrWorkspace')} is open")
        expect(open.include?(second.dig("session", "herdrWorkspace")), "the other's workspace closed")
        expect(server_pids(@shared) == server, "shared server #{server_pids(@shared)}, was #{server}")
        "#{first.dig('session', 'herdrWorkspace')} closed; #{second.dig('session', 'herdrWorkspace')} open in server #{server.first}"
      end
      close(:second)

      # Paid mode runs claude with the operator's own settings, whose hooks
      # may refuse a bare `sleep` (one did, and the agent reported blocked
      # instead of overrunning), so the long command is not one.
      queue(:overrun, words: "This job tests Paneyard's timeout: Paneyard is expected to end it while a command runs. " \
        "Run the shell command `timeout 600 tail -f /dev/null` in the foreground (not in the background), with your " \
        "longest command timeout, and wait for it to finish before doing anything else. Then call job_finished.",
        careful: [ [ "work" ] ], careless: [ [ "finish" ] ],
        mode: "headless", finishPolicy: "local_handoff", timeoutMinutes: 1)
      queue(:asks, words: "Before changing anything, ask the operator with your AskUserQuestion tool whether to append a line " \
        "to NOTES.md, and wait for the answer. Do nothing else until it comes.", careful: [ [ "block" ] ],
        careless: [ [ "finish" ] ], mode: "headless", finishPolicy: "local_handoff")
      check("headless: timeoutMinutes 1 ends a job that overruns", 2) do
        # The session ends a moment before the run's status follows it.
        run = wait_for(:overrun, 240) { |detail| detail.dig("session", "live") == false && detail["status"] != "running" }
        expect(run["status"] == "failed", "status #{run['status']}")
        last = run["checkpoints"].last.to_h["summary"].to_s
        expect(last.include?("timeoutMinutes"), "last checkpoint: #{last[0, 200]}")
        last[0, 160]
      end
      check("headless: a blocked job gives the operator's herdr exactly one notice", 2) do
        wait_for(:asks, agent_timeout) { |run| run.dig("session", "agentStatus") == "blocked" || finished?(run) }
        blocked_at = Time.now
        sleep 0.5 until Time.now - blocked_at > 70 # the reconciler runs every 30 s
        title = "Run #{run_id(:asks)} is waiting for you"
        shown = @recorder.requests_for("notification.show").select { |params| params["title"].to_s.include?(title) }
        expect(shown.size == 1, "#{shown.size} notifications titled #{title.inspect}")
        shown.first["body"].to_s[0, 120]
      end
      close(:asks)
    end

    # --- 3: instructions, artifacts, successors ------------------------------

    def group3
      word = "tangerine-#{@tag}"
      line = "parent #{@tag}"
      child_line = "successor #{@tag}"
      child = finish_words(child_line)
      # It inherits the parent's instructions and artifacts, so it writes the word too.
      child += "\n\n#{SmokePlayer.directive([ append(child_line), [ 'write', 'results/word.txt', word ], commit(child_line, 'NOTES.md'), [ 'finish' ] ])}" unless @paid
      successor = { "task" => child }
      queue(:parent,
        words: "Append the line `#{line}` to the end of NOTES.md and commit it on your branch. Then call the paneyard MCP tool " \
          "job_finished with a one-line summary and a successor whose task is exactly: \"#{finish_words(child_line)}\" " \
          "Then call job_finished a second time with the same arguments. Do not push.",
        careful: [ append(line), [ "write", "results/word.txt", word ], commit(line, "NOTES.md"), [ "finish", { successor: } ], [ "finish", { successor: } ] ],
        careless: [ append(line), commit(line, "NOTES.md"), [ "finish", { successor: } ] ],
        backend: "process", finishPolicy: "local_handoff", successors: 1, artifacts: [ "results/*.txt" ],
        instructions: "Also write the single word `#{word}` to the file results/word.txt (make the directory). Do not commit that file.")
      parent = wait_for(:parent, agent_timeout) { |run| settled?(run) }
      check("instructions reach the agent's prompt", 3) do
        prompt = File.read(parent.fetch("promptPath"))
        expect(prompt.include?("Instructions from the caller") && prompt.include?(word), "#{parent['promptPath']} lacks the instructions")
        "#{parent['promptPath']} has them"
      end
      check("declared artifacts are saved on job_finished", 3) do
        artifacts = Array(parent.dig("handoff", "artifacts"))
        saved = artifacts.find { |artifact| artifact["path"] == "results/word.txt" }
        expect(saved, "artifacts: #{artifacts.map { |a| a['path'] }}")
        expect(File.read(saved.fetch("savedTo")).include?(word), "#{saved['savedTo']} lacks the word")
        "results/word.txt saved to #{saved['savedTo']} (#{saved['bytes']} bytes)"
      end
      check("successors 1 queues at most one follow-up, from the candidate", 3) do
        ids = Array(parent["successorRunIds"])
        expect(ids.size == 1, "successors #{ids}")
        @jobs[:child] = { instance: @main, admin: @admin, workspace: "main", run_id: ids.first }
        child_run = wait_for(:child, agent_timeout) { |run| settled?(run) }
        candidate = parent.dig("handoff", "commit")
        expect(child_run["handoffFromRunId"] == run_id(:parent), "handoffFromRunId #{child_run['handoffFromRunId']}")
        expect(child_run["expectedBaseSha"] == candidate, "expectedBaseSha #{child_run['expectedBaseSha']} vs #{candidate}")
        expect(child_run["status"] == "completed", "successor: #{child_run['status']}")
        child_commit = child_run.dig("handoff", "commit").to_s
        expect(ancestor?(@repo, candidate, child_commit), "#{child_commit} does not build on #{candidate}")
        "one successor #{ids.first}, completed at #{child_commit[0, 10]} on top of #{candidate.to_s[0, 10]}"
      end
    end

    # --- 4: process backend -------------------------------------------------

    def group4
      { "claude" => @claude_model, "codex" => @codex_model }.each do |driver, model|
        key = :"process_#{driver}"
        line = "#{driver} #{@tag}"
        queue(key, words: finish_words(line), careful: [ append(line), commit(line), [ "finish" ] ],
          careless: [ append(line), [ "finish" ] ], backend: "process", finishPolicy: "local_handoff", driver:, model:)
        run = wait_for(key, agent_timeout) { |detail| settled?(detail) }
        check("process backend: a #{driver == 'claude' ? 'claude -p' : 'codex exec'} session completes with no herdr", 4) do
          detail = handoff_checks(run, line, @repo)
          pane = run.dig("session", "herdrWorkspace").to_s
          expect(pane.start_with?("process//"), "pane #{pane.inspect}")
          expect(run.dig("session", "herdrSession").nil?, "herdr session #{run.dig('session', 'herdrSession')}")
          touched = @recorder.requests.select { |request| JSON.generate(request).include?(run["worktree"].to_s) }
          expect(touched.empty?, "herdr was asked about its worktree: #{touched.first}")
          "#{pane}; #{detail}"
        end
      end
      check("process backend: herdr-only options are refused plainly", 4) do
        refusal = refused { @admin.call_tool("queue_run", workspace: "main", task: "Never runs.", backend: "process", mode: "headless", herdrSession: "lab") }
        expect(refusal.match?(/need[s]? herdr/), refusal)
        refusal[0, 200]
      end
    end

    # --- 5: without herdr ---------------------------------------------------

    def group5
      root = File.join(@scratch, "bare")
      bare = start_instance(root, bare_env(root))
      admin = McpClient.new("#{bare.url}/mcp/admin", timeout: 60)
      repo = project(root, "bare")
      admin.call_tool("register_workspace", path: repo, name: "bare")
      check("without herdr: the default backend is process, and get_settings says why", 5) do
        settings = admin.call_tool("get_settings")
        expect(settings["effectiveDefaultBackend"] == "process", "get_settings: #{settings.to_json[0, 400]}")
        expect(settings.dig("herdr", "available") == false, "herdr: #{settings['herdr']}")
        expect(settings["defaultBackendReason"].to_s.include?("herdr is not installed"), "reason: #{settings['defaultBackendReason']}")
        settings["defaultBackendReason"]
      end
      check("with herdr: the default backend stays herdr", 5) do
        settings = @admin.call_tool("get_settings")
        expect(settings["effectiveDefaultBackend"] == "herdr", "get_settings: #{settings.to_json[0, 400]}")
        settings["defaultBackendReason"]
      end
      check("without herdr: herdr-only tools refuse plainly", 5) do
        lobby = refused { admin.call_tool("open_lobby", workspace: "bare") }
        layout = refused { admin.call_tool("update_workspace_layout", workspace: "bare", layout: "tabs:\n  - panes:\n      - name: agent\n") }
        expect([ lobby, layout ].all? { |text| text.include?("needs herdr") }, "#{lobby} / #{layout}")
        lobby[0, 160]
      end
      line = "bare #{@tag}"
      queue(:bare, words: finish_words(line), careful: [ append(line), commit(line), [ "finish" ] ],
        careless: [ append(line), [ "finish" ] ], finishPolicy: "local_handoff", on: [ bare, admin, "bare" ])
      run = wait_for(:bare, agent_timeout) { |detail| settled?(detail) }
      check("without herdr: a job naming no backend runs on process and completes", 5) do
        expect(run.dig("jobConfig", "backend") == "process", "jobConfig #{run['jobConfig']}")
        handoff_checks(run, line, repo)
      end
    ensure
      bare&.stop!
    end

    # --- 6: daemon packaging ------------------------------------------------

    def group6
      dir = File.join(@scratch, "daemon")
      %w[config state data cache bin absent repos].each { |sub| FileUtils.mkdir_p(File.join(dir, sub)) }
      FileUtils.mkdir_p(File.join(dir, "run"), mode: 0o700)
      FileUtils.mkdir_p(File.join(dir, "config", "paneyard"))
      File.write(File.join(dir, "config", "paneyard", ".env"),
        "PANEYARD_HERDR_BIN=#{dir}/absent/herdr\nPANEYARD_PROJECTS_DIR=#{dir}/projects\nPANEYARD_MAX_CONCURRENT_RUNS=2\n")
      link_agents(File.join(dir, "bin"))
      write_executable(File.join(dir, "bin", "systemctl"), "#!/bin/sh\necho \"$*\" >> '#{dir}/systemctl.log'\n")
      path = [ File.join(dir, "bin"), RbConfig::CONFIG["bindir"], "/usr/local/bin", "/usr/bin", "/bin" ].uniq.join(":")
      env = scrubbed_env.merge(agent_home).merge(
        "XDG_CONFIG_HOME" => File.join(dir, "config"), "XDG_STATE_HOME" => File.join(dir, "state"),
        "XDG_DATA_HOME" => File.join(dir, "data"), "XDG_CACHE_HOME" => File.join(dir, "cache"),
        "XDG_RUNTIME_DIR" => File.join(dir, "run"), "HERDR_SOCKET_PATH" => File.join(dir, "absent", "herdr.sock"), "PATH" => path
      )
      @daemon_marker = "XDG_STATE_HOME=#{File.join(dir, 'state')}"
      unit_path = File.join(dir, "config", "systemd", "user", "paneyard.service")

      check("service install writes a user unit and asks systemd to enable it (systemctl recorded)", 6) do
        output, ok = paneyard(env, "service", "install")
        expect(ok && File.exist?(unit_path), "service install: #{output}")
        calls = File.read(File.join(dir, "systemctl.log")).lines.map(&:strip)
        expect(calls == [ "--user daemon-reload", "--user enable --now paneyard.service" ], "systemctl #{calls}")
        "#{unit_path}; systemctl #{calls.join(' / ')}"
      end
      unit = parse_unit(unit_path)
      unit_env = { "HOME" => env["HOME"], "XDG_RUNTIME_DIR" => env["XDG_RUNTIME_DIR"], "HERDR_SOCKET_PATH" => env["HERDR_SOCKET_PATH"] }
        .merge(@paid ? @env.to_h.slice("CLAUDE_CONFIG_DIR", "CODEX_HOME", "ANTHROPIC_API_KEY", "OPENAI_API_KEY").merge(NO_UPDATER) : agent_home)
        .merge(unit.fetch(:env))
      check("the unit's ExecStart starts Paneyard with no herdr", 6) do
        output, ok = run_command(unit_env, unit.fetch(:start), clean: true)
        expect(ok, "ExecStart #{unit[:start].join(' ')}: #{output}")
        status, = paneyard(env, "status")
        expect(status.include?("Paneyard is running"), status)
        status.lines.first.strip
      end
      url = File.read(File.join(dir, "state", "paneyard", "url")).strip
      check("paneyard setup finds the running daemon", 6) do
        output, ok = paneyard(env.merge("PATH" => [ RbConfig::CONFIG["bindir"], "/usr/bin", "/bin" ].uniq.join(":")), "setup", "--yes")
        expect(ok && output.include?("#{url}/mcp/admin"), "setup: #{output}")
        output.lines.grep(/mcp\/admin/).first.to_s.strip
      end
      admin = McpClient.new("#{url}/mcp/admin", timeout: 60)
      repo = project(dir, "daemon")
      admin.call_tool("register_workspace", path: repo, name: "daemon")
      queue(:daemon, **env_job, on: [ nil, admin, "daemon" ])
      run = wait_for(:daemon, agent_timeout) { |detail| settled?(detail) }
      check("a job queued to the service's daemon completes, on process, with a clean environment", 6) do
        expect(run["status"] == "completed", "status #{run['status']}: #{run['checkpoints'].last.to_h['summary'].to_s[0, 200]}")
        expect(run.dig("jobConfig", "backend") == "process", "jobConfig #{run['jobConfig']}")
        env_checks(run)
      end
      close(:daemon) # a job still open keeps its detached session through a stop, by design
      check("the unit's ExecStop and service uninstall leave nothing running or installed", 6) do
        output, ok = run_command(unit_env, unit.fetch(:stop), clean: true)
        expect(ok, "ExecStop: #{output}")
        output, ok = paneyard(env, "service", "uninstall")
        expect(ok && !File.exist?(unit_path), "uninstall: #{output}")
        calls = File.read(File.join(dir, "systemctl.log")).lines.map(&:strip).last(2)
        expect(calls == [ "--user disable --now paneyard.service", "--user daemon-reload" ], "systemctl #{calls}")
        _, running = paneyard(env, "status")
        expect(!running, "paneyard status still says running")
        wait_until(15, "the daemon's processes to exit") { pids_with(@daemon_marker).empty? }
        "unit removed; no process left with #{@daemon_marker}"
      end
    end

    # --- 7: environment -----------------------------------------------------

    def group7
      queue(:env_process, **env_job, backend: "process")
      run = wait_for(:env_process, agent_timeout) { |detail| settled?(detail) }
      check("a process-backend job's environment has none of Paneyard's own variables", 7) { env_checks(run) }
      return skip(7, "the headless half needs the herdr binary") unless @herdr_bin

      queue(:env_headless, **env_job, mode: "headless")
      run = wait_for(:env_headless, agent_timeout) { |detail| settled?(detail) }
      check("a headless herdr job's environment has none of Paneyard's own variables", 7) { env_checks(run) }
    end

    def env_job
      { words: "Write the output of the shell command `env` to the file results/env.txt (make the directory; do not commit it). " \
          "Then call the paneyard MCP tool job_finished with a one-line summary. Change nothing else.",
        careful: [ [ "env", "results/env.txt" ], [ "finish" ] ], careless: [ [ "finish" ] ],
        finishPolicy: "local_handoff", artifacts: [ "results/env.txt" ] }
    end

    def env_checks(run)
      saved = Array(run.dig("handoff", "artifacts")).find { |artifact| artifact["path"] == "results/env.txt" }
      expect(saved, "no results/env.txt artifact (status #{run['status']})")
      lines = File.readlines(saved.fetch("savedTo")).map(&:chomp)
      expect(lines.any? { |entry| entry.start_with?("PATH=") }, "#{saved['savedTo']} is not an env listing")
      leaked = lines.grep(FORBIDDEN_ENV).map { |entry| entry.split("=", 2).first }
      expect(leaked.empty?, "inherited: #{leaked.join(', ')}")
      "#{lines.size} variables, none of Paneyard's own"
    end

    # --- jobs ---------------------------------------------------------------

    def finish_words(line, refused: false)
      words = "Append the line `#{line}` to the end of NOTES.md (create it if missing) and commit that change on your branch. " \
        "Then call the paneyard MCP tool job_finished with a one-line summary. Do not push, merge or open a pull request."
      words += " If job_finished is refused, call report_idle with outcome blocked, quote the refusal, and stop." if refused
      words
    end

    def append(line) = [ "append", "NOTES.md", line ]
    def commit(line, *paths) = [ "commit", "Add #{line}", *paths ]

    def queue(key, words:, careful:, careless: careful, on: nil, **config)
      instance, admin, workspace = on || [ @main, @admin, "main" ]
      steps = @style == "careless" ? careless : careful
      task = @paid ? words : "#{words}\n\n#{SmokePlayer.directive(steps)}"
      driver = config.delete(:driver) || "claude"
      model = config.delete(:model) || (driver == "claude" ? @claude_model : @codex_model)
      config[:model] = model if @paid
      result = admin.call_tool("queue_run", workspace:, task:, driver:, **config)
      @jobs[key] = { instance:, admin:, workspace:, run_id: result.fetch("runId") }
    end

    def message(key, words, steps)
      text = @paid ? words : "#{words}\n\n#{SmokePlayer.directive(@style == 'careless' ? [] : steps)}"
      job = @jobs.fetch(key)
      job[:admin].call_tool("send_session_message", runId: job[:run_id], workspace: job[:workspace], message: text)
    end

    def close(key)
      job = @jobs[key] or return
      run = get_run(key)
      tool = ("cancel_run" if run["status"] == "queued") || ("close_session" if run.dig("session", "live"))
      job[:admin].call_tool(tool, runId: job[:run_id], workspace: job[:workspace]) if tool
    rescue StandardError # its instance may be gone already
      nil
    end

    def run_id(key) = @jobs.fetch(key).fetch(:run_id)

    def get_run(key)
      job = @jobs.fetch(key)
      job[:admin].call_tool("get_run", runId: job[:run_id], workspace: job[:workspace])
    end

    def finished?(run)
      %w[completed failed stopped].include?(run["status"]) && run.dig("session", "live") == false
    end

    # Finished, or stopped at a blocked report (a refused job_finished): either
    # way the agent will do nothing more of its own accord.
    def settled?(run)
      finished?(run) || run.dig("session", "status") == "blocked"
    end

    def wait_for(key, timeout)
      deadline = Time.now + timeout
      loop do
        run = get_run(key)
        return run if yield(run)
        raise Failure, "#{key} failed to launch: #{run['launchError']}" if run["status"] == "failed" && run["launchError"]
        if (error = failed_process_turn(run))
          raise Failure, "#{key} (#{run_id(key)}): its CLI's turn failed and it is idle with no report: #{error}"
        end
        raise Failure, "#{key} (#{run_id(key)}): timed out after #{timeout}s; last state #{JSON.generate(run)[0, 800]}" if Time.now > deadline

        sleep POLL_SECONDS
      end
    end

    def agent_timeout = @paid ? 600 : 180

    # A process-backend session idle with no report after a turn that
    # failed (codex refusing its model, say) will do nothing more: the error,
    # from its event stream, rather than waiting out agent_timeout.
    def failed_process_turn(run)
      pane = run.dig("session", "herdrWorkspace").to_s
      return nil unless pane.start_with?("process//")

      key = pane.delete_prefix("process//")
      return nil unless run.dig("session", "agentStatus") == "idle" && run["checkpoints"].to_a.empty?

      events = Dir.glob(File.join(@scratch, "**", "process-sessions", key, "events.jsonl")).first or return nil
      error = nil
      failed = false
      File.foreach(events) do |line|
        event = JSON.parse(line) rescue next
        case event["type"]
        when "error", "turn.failed" then error = event.dig("error", "message") || event["message"]
        when "paneyard_turn_end" then failed = event["status"].to_i != 0
        when "result" then failed = event["is_error"] == true
          error = event["result"] if failed
        end
      end
      failed ? (error || "no message").to_s[0, 300] : nil
    end

    # The handoff's commit is the branch tip, adds the line, and is the only
    # thing that moved: origin has only main, unchanged, and so does the
    # checkout.
    def handoff_checks(run, line, repo)
      expect(run["status"] == "completed", "status #{run['status']}: #{run['checkpoints'].to_a.last.to_h['summary'].to_s[0, 300]}")
      expect(run.dig("session", "live") == false, "session still live")
      commit = run.dig("handoff", "commit").to_s
      branch = run.fetch("branch")
      expect(!commit.empty? && git(repo, "rev-parse", branch) == commit, "candidate #{commit.inspect} is not #{branch}'s tip")
      diff = git(repo, "diff", "main", commit, "--", "NOTES.md")
      expect(diff.include?("+#{line}"), "#{commit[0, 10]} does not add `#{line}` to NOTES.md")
      expect(remote_branches(repo) == [ "main" ], "origin has #{remote_branches(repo)}")
      expect(git(repo, "rev-parse", "origin/main") == git(repo, "ls-remote", "origin", "main").split.first, "origin main moved")
      expect(git(repo, "rev-parse", "main") == git(repo, "rev-parse", "origin/main"), "the checkout's main moved")
      "candidate #{commit[0, 10]} on #{branch}, origin has only main"
    end

    def remote_branches(repo)
      git(repo, "ls-remote", "--heads", "origin").lines.map { |entry| entry.split.last.delete_prefix("refs/heads/") }
    end

    def ancestor?(repo, ancestor, commit)
      system("git", "-C", repo, "merge-base", "--is-ancestor", ancestor.to_s, commit.to_s, out: File::NULL, err: File::NULL)
    end

    def refused
      yield
      raise Failure, "it was accepted"
    rescue McpClient::ToolError => error
      error.message
    end

    # --- instances and projects ---------------------------------------------

    def start_instance(root, env)
      FileUtils.mkdir_p(root)
      instance = Instance.new(app_root: @app_root, root:, env:, fake_herdr: false)
      (@instances ||= []) << instance
      instance.start!
    end

    def project(root, name)
      checkout = File.join(root, "repos", name, "checkout")
      origin = File.join(root, "repos", name, "origin.git")
      git(root, "init", "-q", "--bare", "-b", "main", origin)
      git(root, "clone", "-q", origin, checkout)
      git(checkout, "config", "user.name", "Smoke")
      git(checkout, "config", "user.email", "smoke@example.test")
      File.write(File.join(checkout, "NOTES.md"), "Notes for the smoke project #{name}.\n")
      git(checkout, "add", "NOTES.md")
      git(checkout, "commit", "-qm", "Initial commit")
      git(checkout, "push", "-q", "-u", "origin", "main")
      checkout
    end

    def main_env
      base(@scratch).merge(
        "PATH" => path(@herdr_bin && File.dirname(@herdr_bin)),
        "PANEYARD_HERDR_BIN" => @herdr_bin || File.join(@scratch, "absent", "herdr"),
        "HERDR_SOCKET_PATH" => File.join(@scratch, "op.sock"),
        "PANEYARD_RUNTIME_DIR" => File.join(@scratch, "run_sessions"),
        "PANEYARD_MAX_CONCURRENT_RUNS" => "2"
      )
    end

    def bare_env(root)
      base(root).merge(
        "PATH" => path(nil),
        "PANEYARD_HERDR_BIN" => File.join(@scratch, "absent", "herdr"),
        "HERDR_SOCKET_PATH" => File.join(@scratch, "absent", "herdr.sock"),
        "PANEYARD_RUNTIME_DIR" => File.join(root, "run_sessions")
      )
    end

    def base(root)
      defaults = Instance.new(app_root: @app_root, root:).env.keys
      scrubbed_env.reject { |key, value| value.nil? && defaults.include?(key) }.merge(xdg).merge(agent_home).merge(
        "PANEYARD_SANDBOX_REAL_HERDR" => "1", "HERDR_BIN_PATH" => nil
      )
    end

    def xdg
      {
        "XDG_CONFIG_HOME" => File.join(@scratch, "config"), "XDG_STATE_HOME" => File.join(@scratch, "state"),
        "XDG_DATA_HOME" => File.join(@scratch, "data"), "XDG_CACHE_HOME" => File.join(@scratch, "cache"),
        "XDG_RUNTIME_DIR" => File.join(@scratch, "run")
      }
    end

    # Dry: everything in scratch. Paid: the operator's HOME, where the real
    # CLIs keep their login.
    def agent_home
      return { "HOME" => @env.fetch("HOME", Dir.home) }.merge(NO_UPDATER) if @paid

      home = File.join(@scratch, "home")
      { "HOME" => home, "CLAUDE_CONFIG_DIR" => File.join(home, ".claude"), "CODEX_HOME" => File.join(home, ".codex") }
    end

    def path(herdr_dir)
      [ File.join(@scratch, "bin"), RbConfig::CONFIG["bindir"], herdr_dir, "/usr/local/bin", "/usr/bin", "/bin" ].compact.uniq.join(":")
    end

    # What this shell may carry from a herdr pane, a plugin daemon or
    # Bundler: unset, so nothing reaches the operator's herdr or state and no
    # job inherits it from here rather than from Paneyard.
    def scrubbed_env
      agents = @paid ? "" : "CLAUDE_|CODEX_|"
      pattern = /\A(HERDR_|PANEYARD_|BUNDLE|BUNDLER_|GEM_|#{agents}(RUBYOPT|RUBYLIB|RAILS_ENV|RACK_ENV|SECRET_KEY_BASE|PORT|PIDFILE|BINDING)\z)/
      @env.keys.grep(pattern).to_h { |key| [ key, nil ] }
    end

    # --- scratch ------------------------------------------------------------

    def prepare_scratch!
      %w[home config state data cache bin wt absent].each { |dir| FileUtils.mkdir_p(File.join(@scratch, dir)) }
      FileUtils.mkdir_p(File.join(@scratch, "run"), mode: 0o700)
      FileUtils.mkdir_p(File.join(@scratch, "config", "herdr"))
      shell = File.join(@scratch, "bin", "shell")
      File.write(File.join(@scratch, "config", "herdr", "config.toml"), <<~TOML)
        onboarding = false
        [terminal]
        default_shell = "#{shell}"
        shell_mode = "non_login"
        [update]
        version_check = false
        manifest_check = false
        [worktrees]
        directory = "#{File.join(@scratch, 'wt')}"
      TOML
      # A plain shell for every pane. It removes nothing from what Paneyard
      # gave the pane, so group 7 sees what a job would inherit.
      write_executable(shell, <<~SH)
        #!/bin/bash
        export PATH="#{File.join(@scratch, 'bin')}:$PATH" PS1='$ '
        exec /bin/bash --noprofile --norc -i
      SH
      link_agents(File.join(@scratch, "bin"))
    end

    # The agent CLIs a session finds on its PATH: the real ones (paid), or
    # the stand-ins. herdr knows claude by its process name, so the pane
    # stand-in runs as a link to ruby called claude.
    def link_agents(bin)
      if @paid
        %w[claude codex].each do |cli|
          real = find(cli, @env["PANEYARD_SMOKE_#{cli.upcase}_BIN"]) or raise Failure, "no #{cli} on PATH"
          File.symlink(real, File.join(bin, cli))
          (@versions ||= {})[cli] ||= Open3.capture2e(File.join(bin, cli), "--version").first.strip
        end
        return
      end

      FileUtils.mkdir_p(File.join(bin, "rb"))
      File.symlink(RbConfig.ruby, File.join(bin, "rb", "claude"))
      fake = File.join(@app_root, "script", "fake_agent")
      write_executable(File.join(bin, "claude"), <<~SH)
        #!/bin/bash
        for arg in "$@"; do [ "$arg" = "-p" ] && exec "#{RbConfig.ruby}" "#{fake}" "$@"; done
        exec "#{File.join(bin, 'rb', 'claude')}" "#{File.join(@app_root, 'script', 'smoke_claude')}" "$@"
      SH
      write_executable(File.join(bin, "codex"), "#!/bin/bash\nexec \"#{RbConfig.ruby}\" \"#{fake}\" \"$@\"\n")
    end

    def write_executable(path, content)
      File.write(path, content)
      File.chmod(0o755, path)
    end

    def find(name, explicit = nil)
      return explicit if explicit && !explicit.empty? && File.executable?(explicit)

      @env["PATH"].to_s.split(":").map { |dir| File.join(dir, name) }.find { |candidate| File.executable?(candidate) }
    end

    # --- the daemon ---------------------------------------------------------

    def paneyard(env, *args)
      run_command(env, [ File.join(@app_root, "bin", "paneyard"), *args ])
    end

    def run_command(env, argv, clean: false)
      output, status = Open3.capture2e(env, *argv, unsetenv_others: clean, chdir: @scratch)
      [ output, status.success? ]
    end

    # Environment=, ExecStart= and ExecStop= of the systemd unit, unquoted
    # as systemd does for these simple double-quoted values.
    def parse_unit(path)
      lines = File.readlines(path).map(&:strip)
      values = ->(key) { lines.filter_map { |entry| entry.delete_prefix("#{key}=") if entry.start_with?("#{key}=") } }
      unquote = ->(text) { Shellwords.split(text.gsub("%%", "%")) }
      { env: values.call("Environment").to_h { |entry| unquote.call(entry).first.split("=", 2) },
        start: unquote.call(values.call("ExecStart").first), stop: unquote.call(values.call("ExecStop").first) }
    end

    # --- herdr, always the scratch one --------------------------------------

    def herdr_env
      scrubbed_env.merge(xdg).merge(agent_home).merge("PATH" => path(File.dirname(@herdr_bin)))
    end

    def herdr(*args)
      output, error, status = Open3.capture3(herdr_env, @herdr_bin, *args)
      raise Failure, "herdr #{args.join(' ')}: #{error.strip.empty? ? output : error}" unless status.success?

      output
    end

    def sessions
      JSON.parse(herdr("session", "list", "--json")).fetch("sessions")
    end

    def running_sessions = sessions.select { |session| session["running"] }.map { |session| session["name"] }

    def workspace_ids(name)
      socket = sessions.find { |session| session["name"] == name }&.fetch("socket_path") or return []
      UNIXSocket.open(socket) do |connection|
        connection.puts(JSON.generate(id: "smoke", method: "workspace.list", params: {}))
        JSON.parse(connection.gets).dig("result", "workspaces").to_a.map { |workspace| "#{name}//#{workspace['workspace_id']}" }
      end
    end

    def server_pids(name)
      pids_with("XDG_CONFIG_HOME=#{xdg.fetch('XDG_CONFIG_HOME')}").select do |pid|
        File.read("/proc/#{pid}/cmdline").split("\0").each_cons(3).include?([ "--session", name, "server" ])
      rescue SystemCallError
        false
      end
    end

    def pids_with(marker)
      Dir.glob("/proc/[0-9]*").filter_map do |dir|
        pid = File.basename(dir).to_i
        pid if pid != Process.pid && File.read("#{dir}/environ").split("\0").include?(marker)
      rescue SystemCallError
        nil
      end
    end

    # --- cleanup and results ------------------------------------------------

    def cleanup!
      return unless @scratch

      collect_logs!
      @instances.to_a.each(&:stop!)
      @recorder&.stop
      if @herdr_bin && File.directory?(File.join(@scratch, "config", "herdr"))
        (sessions rescue []).each do |session|
          Open3.capture3(herdr_env, @herdr_bin, "session", "stop", session["name"], "--json") unless session["default"]
        end
      end
      markers = [ "XDG_CONFIG_HOME=#{xdg.fetch('XDG_CONFIG_HOME')}", @daemon_marker ].compact
      %w[TERM KILL].each do |signal|
        markers.flat_map { |marker| pids_with(marker) }.each { |pid| Process.kill(signal, pid) rescue nil }
        deadline = Time.now + 5
        sleep 0.1 while markers.any? { |marker| pids_with(marker).any? } && Time.now < deadline
      end
      leftovers = markers.flat_map { |marker| pids_with(marker) }
      FileUtils.rm_rf(@scratch)
      record("cleanup: no process or file left behind", leftovers.empty? && !File.exist?(@scratch),
        leftovers.empty? ? "removed #{@scratch}" : "still running: #{leftovers}")
      check_operator_clis! if @operator_clis
    end

    # The operator's real claude and codex, as found on their PATH: each
    # path and, for a link, where it points.
    def operator_clis
      %w[claude codex].filter_map do |cli|
        path = find(cli, @env["PANEYARD_SMOKE_#{cli.upcase}_BIN"]) or next
        [ path, File.symlink?(path) ? File.readlink(path) : nil ]
      end.to_h
    end

    # A paid run must leave them as they were. A link that moved is put back
    # (it pointed at a file that still exists) and the run fails.
    def check_operator_clis!
      moved = @operator_clis.filter_map do |path, target|
        now = File.symlink?(path) ? File.readlink(path) : nil
        next if now == target

        File.symlink(target, "#{path}.smoke-restore") && File.rename("#{path}.smoke-restore", path) if target
        "#{path} pointed at #{target.inspect}, then #{now.inspect}#{target ? ' (put back)' : ''}"
      end
      record("cleanup: the operator's claude and codex are as they were", moved.empty?,
        moved.empty? ? @operator_clis.map { |path, target| "#{path} -> #{target || 'a file'}" }.join("; ") : moved.join("; "))
    end

    def collect_logs!
      return unless @out_dir

      logs = File.join(@out_dir, "logs")
      FileUtils.mkdir_p(logs)
      @instances.to_a.each { |instance| FileUtils.cp(instance.log_path, File.join(logs, "#{File.basename(instance.root)}-instance.log")) if File.exist?(instance.log_path) }
      daemon_log = File.join(@scratch, "daemon", "state", "paneyard", "log", "paneyard.log")
      FileUtils.cp(daemon_log, File.join(logs, "daemon.log")) if File.exist?(daemon_log)
      Dir.glob(File.join(@scratch, "**", "process-sessions", "*", "{events.jsonl,stderr.log}")).each do |file|
        FileUtils.cp(file, File.join(logs, "process-#{File.basename(File.dirname(file))}-#{File.basename(file)}"))
      end
      runs = @jobs.to_h { |key, job| [ key, (get_run(key) rescue { "runId" => job[:run_id], "error" => "unreadable" }) ] }
      File.write(File.join(@out_dir, "runs.json"), JSON.pretty_generate(runs))
    end

    def write_results!
      return unless @out_dir

      FileUtils.mkdir_p(@out_dir)
      File.write(File.join(@out_dir, "summary.json"), JSON.pretty_generate(
        status: passed? ? "complete" : "incomplete", passed: passed?, paid: @paid, style: @style, groups: @groups,
        checks_passed: @checks.count { |c| c[:ok] }, checks_failed: @checks.count { |c| !c[:ok] },
        score: score, checks: @checks, estimate: self.class.estimate(@groups),
        models: @paid ? { claude: @claude_model, codex: @codex_model } : nil, model_calls: @paid ? nil : 0
      ))
      File.write(File.join(@out_dir, "provenance.json"), JSON.pretty_generate(
        command: [ "script/smoke_jobs", *(@paid ? [ "--paid" ] : []), "--groups", @groups.join(","), "--out", @out_dir ],
        commit: (git(@app_root, "rev-parse", "HEAD") rescue nil),
        dirty: (!git(@app_root, "status", "--porcelain", "--untracked-files=no").empty? rescue nil),
        herdr: @herdr_bin && (Open3.capture2(@herdr_bin, "--version").first.strip rescue nil),
        claude: @paid ? @versions.to_h["claude"] : "stand-in (script/smoke_claude, script/fake_agent)",
        codex: @paid ? @versions.to_h["codex"] : "stand-in (script/fake_agent)",
        ruby: RUBY_VERSION, host: Socket.gethostname, started_at: @started_at&.iso8601, finished_at: Time.now.utc.iso8601
      ))
    end

    public

    # The share of the behaviour checks passed (cleanup and skips excluded).
    def score
      scored = @checks.reject { |c| c[:name].start_with?("cleanup") || c[:skipped] }
      scored.empty? ? 0.0 : (scored.count { |c| c[:ok] }.to_f / scored.size).round(3)
    end

    private

    # --- helpers ------------------------------------------------------------

    def check(name, group)
      started = Time.now
      record(name, true, yield, group:, seconds: Time.now - started)
    rescue Failure, McpClient::Error, KeyError, SystemCallError, JSON::ParserError => error
      record(name, false, error.message, group:, seconds: Time.now - started)
    end

    def skip(group, why)
      @checks << { name: "group #{group} skipped", ok: false, skipped: true, group:, detail: why }
      say("  SKIP group #{group}: #{why}")
    end

    def record(name, ok, detail, group: nil, seconds: nil)
      @checks << { name:, ok:, group:, detail: detail.to_s, seconds: seconds&.round(1) }.compact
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

    def git(dir, *args)
      output, status = Open3.capture2e({ "HOME" => File.join(@scratch.to_s, "home") }, "git", "-C", dir, *args)
      raise Failure, "git #{args.join(' ')}: #{output}" unless status.success?

      output.strip
    end

    def say(text)
      @out.puts(text)
      @out.flush
    end
  end
end
