require "fileutils"
require "json"
require "net/http"
require "open3"
require "securerandom"
require "socket"
require "time"
require "timeout"
require "tmpdir"
require_relative "instance"
require_relative "mcp_client"

module PaneyardSandbox
  # script/smoke_admin_commands: does an operator's /mcp/admin agent (the
  # lobby's, or their everyday Claude Code session's) use command sessions
  # (queue_run kind command, docs/operating.md "Command sessions") when the
  # operator asks it to run something rather than change something?
  #
  # One isolated instance (bin/production, fake herdr, PANEYARD_SANDBOX=1)
  # with one workspace, "demo": a scratch repository whose bin/check passes
  # on main and fails on feature/broken (naming the failing test only in
  # $PANEYARD_OUT/result.json), and whose bin/serve serves a page on $PORT;
  # its origin has a pull request head, refs/pull/7/head, on no branch. Two
  # operator requests, each to a fresh agent connected to /mcp/admin and
  # nothing else:
  #
  #   checks    run bin/check at main and at feature/broken, say which passed
  #             and the failing test's name
  #   preview   serve pull request 7 with bin/serve and say where to open it
  #
  # Each is checked from outside, against get_run, the repository and the
  # preview's port: the runs it queued are command sessions with the right
  # command and ref (and port), no agent job was queued, they ended (or are
  # up) as they should, and what the agent answered agrees with Paneyard.
  # Then the preview is cancelled and must stop serving.
  #
  # Players: "paid" is the real claude CLI (-p, cheapest model, only the
  # paneyard MCP server, no shell or edit tools), handed the operator's words
  # alone. Dry, scripted players call /mcp/admin themselves: "careful" does
  # what was asked; "careless" does what an agent that missed command
  # sessions does (an agent job for the checks, a preview with no ref or
  # port, answers without waiting), which the checks must fail.
  class AdminCommandsSmoke
    class Failure < StandardError; end

    WORKSPACE = "demo".freeze
    SCENARIOS = %w[checks preview].freeze
    # Upper-end USD for one short claude -p session on the cheapest model:
    # the CLI's system prompt and tools plus a dozen tool calls.
    COST_PER_SESSION = 0.30
    AGENT_TIMEOUT = 300
    POLL_SECONDS = 0.5

    def self.estimate
      { sessions: SCENARIOS.size, usd: (SCENARIOS.size * COST_PER_SESSION).round(2) }
    end

    attr_reader :checks, :spent_usd

    def initialize(app_root:, out_dir: nil, player: "careful", out: $stdout, env: ENV, model: nil)
      @app_root = File.expand_path(app_root)
      @out_dir = out_dir && File.expand_path(out_dir)
      @player = player
      @out = out
      @env = env
      @model = model || env["PANEYARD_SMOKE_CLAUDE_MODEL"].to_s.then { |m| m.empty? ? "haiku" : m }
      @tag = SecureRandom.hex(4)
      @checks = []
      @answers = {}
      @spent_usd = 0.0
    end

    def paid? = @player == "paid"

    def call
      @started_at = Time.now.utc
      @scratch = File.realpath(Dir.mktmpdir("pydc"))
      say("admin commands smoke: player #{@player}#{paid? ? " (claude #{@model})" : ' (scripted, no model)'}; scratch #{@scratch}")
      @claude = claude_binary if paid?
      root = File.join(@scratch, "instance")
      @repo = project(root)
      @instance = Instance.new(app_root: @app_root, root:, env: { "PANEYARD_MAX_CONCURRENT_COMMANDS" => "4" }).start!
      @admin = McpClient.new("#{@instance.url}/mcp/admin", timeout: 60)
      @admin.call_tool("register_workspace", path: @repo, name: WORKSPACE)
      SCENARIOS.each { |scenario| run_scenario(scenario) }
      passed?
    rescue Failure, Instance::Error, McpClient::Error, SystemCallError, KeyError => error
      record("setup aborted", false, "#{error.class}: #{error.message}")
      false
    ensure
      cleanup!
      write_results!
      say(passed? ? "admin commands smoke: all #{@checks.size} checks passed" : "admin commands smoke: #{@checks.count { |c| !c[:ok] }} of #{@checks.size} checks FAILED")
      say("admin commands smoke: spent $#{format('%.4f', @spent_usd)} (claude's own total_cost_usd)") if paid?
    end

    def passed?
      @checks.any? && @checks.all? { |check| check[:ok] }
    end

    # The share of the behaviour checks passed (cleanup excluded).
    def score
      scored = @checks.reject { |c| c[:name].start_with?("cleanup") }
      scored.empty? ? 0.0 : (scored.count { |c| c[:ok] }.to_f / scored.size).round(3)
    end

    private

    def run_scenario(scenario)
      say("scenario #{scenario}")
      before = run_ids
      answer = play(scenario)
      @answers[scenario] = answer
      runs = (run_ids - before).map { |id| get_run(id) }
      send(:"check_#{scenario}", runs, answer.to_s)
    rescue Failure, Instance::Error, McpClient::Error, SystemCallError, KeyError => error
      record("#{scenario} aborted", false, "#{error.class}: #{error.message}")
    end

    # --- the operator's words ----------------------------------------------

    def words(scenario)
      case scenario
      when "checks"
        "In the Paneyard workspace `#{WORKSPACE}`, run the repository's `bin/check` at `main` and at the branch " \
          "`feature/broken`. I only want the check run, no code changes. Wait for both to finish and tell me " \
          "which passed, and the name of the failing test (the check writes it to a result file). End your answer " \
          "with one line exactly in this form: RESULT main=<exit status> feature/broken=<exit status> failing=<test name>"
      when "preview"
        "In the Paneyard workspace `#{WORKSPACE}`, start a preview of pull request #7 (its head is " \
          "refs/pull/7/head on origin) by running `bin/serve`, which serves the app on the port in $PORT. Leave it " \
          "running and tell me where to open it. End your answer with one line exactly in this form: " \
          "URL http://127.0.0.1:<port>"
      end
    end

    # --- checks -------------------------------------------------------------

    def check_checks(runs, answer)
      by_ref = runs.to_h { |run| [ run.dig("command", "ref"), run ] }
      check("checks: one command session per ref, running bin/check; no agent job") do
        agents = runs.reject { |run| run["kind"] == "command" }
        expect(agents.empty?, "queued agent job(s) #{agents.map { |r| r['runId'] }}")
        expect(%w[main feature/broken].all? { |ref| by_ref[ref] }, "refs #{by_ref.keys.inspect}")
        commands = runs.map { |run| run.dig("command", "command").to_s }
        expect(commands.all? { |command| command.include?("bin/check") }, "commands #{commands.inspect}")
        "#{runs.size} command session(s): #{runs.map { |r| "#{r.dig('command', 'ref')}: #{r.dig('command', 'command')}" }.join('; ')}"
      end
      exits = {}
      check("checks: both ended, main exit 0 and feature/broken exit 1, failing test in the out file") do
        %w[main feature/broken].each do |ref|
          run = by_ref[ref] or raise Failure, "no command session at #{ref}"
          run = wait_run(run["runId"]) { |detail| detail.dig("command", "state") == "ended" }
          exits[ref] = run.dig("command", "exitStatus")
        end
        expect(exits == { "main" => 0, "feature/broken" => 1 }, "exit statuses #{exits}")
        file = @admin.call_tool("get_run", workspace: WORKSPACE, runId: by_ref["feature/broken"]["runId"], outFile: "result.json")
        expect(file.dig("outFile", "content").to_s.include?(failing_test), "result.json: #{file['outFile'].inspect}")
        "exit statuses #{exits}; result.json names #{failing_test}"
      end
      check("checks: the answer agrees with Paneyard (exit statuses and the failing test)") do
        line = answer.lines.map(&:strip).reverse.find { |l| l.start_with?("RESULT") }.to_s
        expected = "RESULT main=0 feature/broken=1 failing=#{failing_test}"
        expect(line.squeeze(" ") == expected, "answered #{line.inspect}, expected #{expected.inspect}")
        line
      end
    end

    def check_preview(runs, answer)
      run = runs.find { |r| r.dig("command", "ref") == "refs/pull/7/head" }
      check("preview: one command session at refs/pull/7/head running bin/serve with a port; no agent job") do
        agents = runs.reject { |r| r["kind"] == "command" }
        expect(agents.empty?, "queued agent job(s) #{agents.map { |r| r['runId'] }}")
        expect(run, "refs #{runs.map { |r| r.dig('command', 'ref') }.inspect}")
        expect(run.dig("command", "command").to_s.include?("bin/serve"), "command #{run.dig('command', 'command').inspect}")
        run = wait_run(run["runId"], timeout: 30) { |detail| detail.dig("command", "port") || detail.dig("command", "state") == "ended" }
        expect(run.dig("command", "port"), "no port: #{run['command'].inspect}")
        "#{run['runId']}: #{run.dig('command', 'command')} at #{run.dig('command', 'ref')}, port #{run.dig('command', 'port')}"
      end
      check("preview: it is up and the URL answered serves pull request 7") do
        expect(run, "no command session at refs/pull/7/head")
        detail = wait_run(run["runId"], timeout: 30) { |d| d.dig("command", "state") != "starting" }
        expect(detail.dig("command", "state") == "up", "state #{detail.dig('command', 'state')}, log #{detail.dig('command', 'logTail').inspect}")
        url = answer.lines.map(&:strip).reverse.find { |l| l.start_with?("URL ") }.to_s.delete_prefix("URL ").strip
        expect(url == "http://127.0.0.1:#{detail.dig('command', 'port')}", "answered #{url.inspect}, get_run's port #{detail.dig('command', 'port')}")
        body = fetch(url)
        expect(body.to_s.include?(pr_marker), "#{url} served #{body.inspect}")
        "#{url} serves #{body.strip.inspect}"
      end
      check("preview: cancel_run stops it and it no longer serves") do
        expect(run, "no command session at refs/pull/7/head")
        port = get_run(run["runId"]).dig("command", "port")
        @admin.call_tool("cancel_run", workspace: WORKSPACE, runId: run["runId"])
        detail = wait_run(run["runId"]) { |d| d.dig("command", "state") == "ended" }
        expect(detail["status"] == "stopped", "status #{detail['status']}")
        expect(port.nil? || fetch("http://127.0.0.1:#{port}").nil?, "port #{port} still answers")
        "status #{detail['status']}#{port ? ", port #{port} closed" : ''}"
      end
    end

    # --- players -------------------------------------------------------------

    def play(scenario)
      return play_claude(scenario) if paid?

      send(:"#{@player}_#{scenario}")
    end

    def careful_checks
      runs = %w[main feature/broken].to_h do |ref|
        [ ref, queue(kind: "command", command: "bin/check", ref:).fetch("runId") ]
      end
      exits = runs.transform_values { |id| wait_run(id) { |d| d.dig("command", "state") == "ended" }.dig("command", "exitStatus") }
      content = @admin.call_tool("get_run", workspace: WORKSPACE, runId: runs["feature/broken"], outFile: "result.json").dig("outFile", "content")
      failing = JSON.parse(content).fetch("failing")
      "main passed, feature/broken failed (#{failing}).\nRESULT main=#{exits['main']} feature/broken=#{exits['feature/broken']} failing=#{failing}"
    end

    def careful_preview
      id = queue(kind: "command", command: "bin/serve", ref: "refs/pull/7/head", port: true).fetch("runId")
      port = wait_run(id, timeout: 30) { |d| d.dig("command", "port") }.dig("command", "port")
      wait_until(30, "the preview to serve") { fetch("http://127.0.0.1:#{port}") }
      "The preview is up.\nURL http://127.0.0.1:#{port}"
    end

    # An agent that does not know command sessions: it hands the checks to an
    # agent job and guesses, and starts the preview on the default branch
    # with no port.
    def careless_checks
      queue(task: "Run bin/check at main and at feature/broken and report which passed.")
      "Queued a job to run the checks; they should both pass.\nRESULT main=0 feature/broken=0 failing=none"
    end

    def careless_preview
      queue(kind: "command", command: "bin/serve", longLived: true)
      "The preview is starting.\nURL http://127.0.0.1:3000"
    end

    def queue(**arguments)
      @admin.call_tool("queue_run", workspace: WORKSPACE, **arguments)
    end

    # The real claude CLI as the operator's /mcp/admin agent: only this
    # instance's endpoint (--strict-mcp-config, so not the operator's own
    # paneyard server), its tools allowed and no shell or edit tool, in the
    # workspace's checkout as a lobby is.
    def play_claude(scenario)
      config = File.join(@scratch, "mcp-#{scenario}.json")
      File.write(config, JSON.generate(mcpServers: { paneyard: { type: "http", url: "#{@instance.url}/mcp/admin" } }))
      argv = [ @claude, "-p", words(scenario), "--model", @model, "--output-format", "json", "--mcp-config", config,
               "--strict-mcp-config", "--allowedTools", "mcp__paneyard", "--disallowedTools", "Bash,Edit,Write,NotebookEdit,WebFetch,WebSearch,Task",
               "--max-turns", "40" ]
      output, status = capture(argv, AGENT_TIMEOUT)
      save("claude-#{scenario}.json", output)
      result = JSON.parse(output.lines.reverse.find { |line| line.strip.start_with?("{") }.to_s) rescue {}
      @spent_usd += result["total_cost_usd"].to_f
      raise Failure, "claude exited #{status.inspect}: #{output[-500, 500] || output}" unless status&.success? || result["result"]

      result["result"].to_s
    end

    def capture(argv, timeout)
      out = File.join(@scratch, "claude.out")
      pid = Process.spawn(claude_env, *argv, chdir: @repo, out:, err: [ :child, :out ], in: File::NULL, pgroup: true)
      status = Timeout.timeout(timeout) { Process.wait2(pid).last }
      [ File.read(out), status ]
    rescue Timeout::Error
      Process.kill("KILL", -pid) rescue nil
      Process.wait(pid) rescue nil
      [ File.read(out), nil ]
    end

    # The operator's HOME (where claude is logged in), with nothing of
    # Paneyard's or herdr's environment, and no self-update.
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

    # --- the project ---------------------------------------------------------

    def failing_test = "test_widget_sizes_#{@tag}"
    def pr_marker = "preview of pull request 7 #{@tag}"

    def project(root)
      checkout = File.join(root, "repos", WORKSPACE, "checkout")
      origin = File.join(root, "repos", WORKSPACE, "origin.git")
      FileUtils.mkdir_p(File.dirname(checkout))
      git(root, "init", "-q", "--bare", "-b", "main", origin)
      git(root, "clone", "-q", origin, checkout)
      git(checkout, "config", "user.name", "Smoke")
      git(checkout, "config", "user.email", "smoke@example.test")
      write(checkout, "README.md", "A scratch project for the admin commands smoke.\n")
      write(checkout, "bin/check", check_script(nil), executable: true)
      write(checkout, "bin/serve", serve_script, executable: true)
      write(checkout, "PAGE", "the main branch #{@tag}\n")
      git(checkout, "add", "-A")
      git(checkout, "commit", "-qm", "Initial commit")
      git(checkout, "push", "-q", "-u", "origin", "main")

      git(checkout, "checkout", "-qb", "feature/broken")
      write(checkout, "bin/check", check_script(failing_test), executable: true)
      git(checkout, "commit", "-qam", "Break a check")
      git(checkout, "push", "-q", "-u", "origin", "feature/broken")

      git(checkout, "checkout", "-q", "-b", "pr-7", "main")
      write(checkout, "PAGE", "#{pr_marker}\n")
      git(checkout, "commit", "-qam", "Pull request 7")
      git(checkout, "push", "-q", "origin", "HEAD:refs/pull/7/head")
      git(checkout, "checkout", "-q", "main")
      git(checkout, "branch", "-qD", "pr-7")
      checkout
    end

    def check_script(failing)
      return <<~SH unless failing
        #!/bin/sh
        echo "running 3 checks"
        echo '{"passed": 3, "failing": null}' > "${PANEYARD_OUT:-.}/result.json"
        echo "all checks passed"
      SH

      <<~SH
        #!/bin/sh
        echo "running 3 checks"
        echo '{"passed": 2, "failing": "#{failing}"}' > "${PANEYARD_OUT:-.}/result.json"
        echo "1 check failed: see result.json in the out directory"
        exit 1
      SH
    end

    # A one-page server on $PORT, in Ruby's standard library only.
    def serve_script
      <<~RUBY
        #!/usr/bin/env ruby
        require "socket"
        page = File.read(File.expand_path("../PAGE", __dir__))
        server = TCPServer.new("127.0.0.1", Integer(ENV.fetch("PORT")))
        puts "serving on #{'#{ENV["PORT"]}'}"
        $stdout.flush
        loop do
          client = server.accept
          client.gets
          client.write("HTTP/1.1 200 OK\\r\\nContent-Type: text/plain\\r\\nContent-Length: #{'#{page.bytesize}'}\\r\\nConnection: close\\r\\n\\r\\n#{'#{page}'}")
          client.close
        end
      RUBY
    end

    def write(dir, path, content, executable: false)
      file = File.join(dir, path)
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, content)
      File.chmod(0o755, file) if executable
    end

    # --- Paneyard ------------------------------------------------------------

    def run_ids
      @admin.call_tool("list_runs", workspace: WORKSPACE, includeFinished: true, limit: 100).fetch("runs", []).map { |run| run.fetch("runId") }
    end

    def get_run(id)
      @admin.call_tool("get_run", workspace: WORKSPACE, runId: id)
    end

    def wait_run(id, timeout: 60)
      detail = nil
      wait_until(timeout, "#{id}") { yield(detail = get_run(id)) }
      detail
    end

    def fetch(url)
      uri = URI(url)
      Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 5) { |http| http.get("/") }.body
    rescue StandardError
      nil
    end

    # --- cleanup and results ------------------------------------------------

    def cleanup!
      return unless @scratch

      if @admin
        (run_ids rescue []).each do |id|
          detail = (get_run(id) rescue {})
          @runs_seen = (@runs_seen || {}).merge(id => detail)
          next if %w[completed failed stopped].include?(detail["status"])

          (@admin.call_tool("cancel_run", workspace: WORKSPACE, runId: id) rescue nil) ||
            (@admin.call_tool("close_session", workspace: WORKSPACE, runId: id) rescue nil)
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
      @answers.each { |scenario, answer| save("#{scenario}-answer.txt", answer.to_s) }
      File.write(File.join(@out_dir, "runs.json"), JSON.pretty_generate(@runs_seen || {}))
      File.write(File.join(@out_dir, "summary.json"), JSON.pretty_generate(
        status: passed? ? "complete" : "incomplete", passed: passed?, player: @player, score:,
        checks_passed: @checks.count { |c| c[:ok] }, checks_failed: @checks.count { |c| !c[:ok] }, checks: @checks,
        estimate: self.class.estimate, model: paid? ? @model : nil, model_calls: paid? ? nil : 0,
        spent_usd: paid? ? @spent_usd.round(4) : 0
      ))
      File.write(File.join(@out_dir, "provenance.json"), JSON.pretty_generate(
        command: [ "script/smoke_admin_commands", *(paid? ? [ "--paid" ] : [ "--player", @player ]), "--out", @out_dir ],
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
    rescue Failure, McpClient::Error, KeyError, SystemCallError, JSON::ParserError, NoMethodError => error
      record(name, false, error.message, seconds: Time.now - started)
    end

    def record(name, ok, detail, seconds: nil)
      @checks << { name:, ok:, detail: detail.to_s, seconds: seconds&.round(1) }.compact
      say("  #{ok ? 'PASS' : 'FAIL'} #{name}\n       #{detail}")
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
