require "digest"
require "fileutils"
require "json"
require "securerandom"
require "tmpdir"
require_relative "../paneyard_sandbox/mcp_client"
require_relative "../paneyard_sandbox/smoke_player"

module FakeHerdr
  # The process FakeHerdr::Server launches in place of claude or codex.
  # No model: it becomes "ready", takes the prompt herdr's agent.prompt hands
  # it, and does what a directive in that prompt says -- by default, report
  # `done` through the real /mcp/run endpoint with the capability the session
  # was launched with, exactly as a real CLI's MCP client would.
  #
  # Directives, written anywhere in the run's task as `[fake-agent: <mode>]`
  # (FAKE_AGENT_MODE sets the default):
  #
  #   done | blocked | failed  report that outcome and go idle
  #   dirty                    leave an uncommitted file in the worktree, then report done
  #   crash                    exit without reporting (RunSessionReconcileJob's case)
  #   manual                   go idle without reporting; the caller reports itself
  #   working                  stay "working" without reporting, as a CLI mid-task
  #   serve                    leave a "server" running in a process group of its
  #                            own (outside the CLI's), with the environment the
  #                            CLI gives its commands (claude's --settings env),
  #                            then report done: what Runner::Leftovers stops
  #   approval                 stop at a permission/approval prompt: herdr's
  #                            agent_status `blocked`. The next input it gets
  #                            answers that prompt instead of reaching the agent
  #                            as a message, which is what send_session_message
  #                            refuses to risk.
  #
  # Input that arrives while it is working waits on its stdin and is taken
  # once the current prompt is done, as a CLI queues what is typed while it
  # works. Each prompt it takes ends with a `fake agent read: <last line>`
  # line in the pane, so a spec can see what arrived.
  #
  # `[fake-agent-prompt: unsubmitted]` reproduces a prompt agent.prompt typed
  # but never submitted (run-20260929-191533-d44e): the agent flickers to
  # "working" for a moment, drops back to idle with the text still "in its
  # input box", and only acts on it once an Enter arrives through
  # agent.send_keys.
  #
  # `[fake-agent-prompt: lost]` reproduces a CLI that never gets its task
  # (run-20261012-174300-3933): agent.prompt is answered, and the agent stays
  # idle through it and every Enter. `lost-once` loses it only on the first
  # launch in its directory, as that run's identical retry then started.
  #
  # Like claude, it keeps each conversation it starts under the directory it
  # ran in (FAKE_AGENT_CONVERSATIONS_DIR, which FakeHerdr::Server sets), and
  # resumes one when launched with claude's `--resume <id>` or codex's
  # `resume <id>`. A resume of a conversation that directory never had exits
  # at once, before herdr can see it start, as `claude --resume` does.
  #
  # Its stdout is the fake herdr's control channel: `{"fake_herdr": {...}}`
  # lines update what agent.get says, anything else lands in the pane text.
  #
  # Launched as a headless CLI by the process backend (Runner::Process,
  # script/process_session), it speaks that CLI's stream instead, with the
  # same directives and conversations:
  #
  #   claude -p --input-format stream-json --output-format stream-json
  #     a system/init event with the session id, then for each stream-json
  #     user message on stdin: assistant events, any report_idle call, and a
  #     `result` event with a running total_cost_usd and the turn's usage.
  #     `approval` calls Paneyard's permission_prompt tool, as claude's
  #     --permission-prompt-tool does, and ends the turn with the answer.
  #   codex exec --json [resume <id>] -
  #     one turn per process, the input on stdin: thread.started,
  #     turn.started, item.completed agent messages, turn.completed with
  #     usage (no cost: codex reports none). `approval` cannot be asked in
  #     exec mode; it reports blocked instead.
  #
  # FAKE_AGENT_COST_PER_TURN (default 0.0125) is the made-up cost each claude
  # turn adds: no model is ever called.
  class Agent
    DIRECTIVE = /\[fake-agent:\s*([a-z]+)\]/
    UNSUBMITTED = /\[fake-agent-prompt:\s*unsubmitted\]/
    LOST = /\[fake-agent-prompt:\s*lost(-once)?\]/
    MODES = %w[done blocked failed dirty serve crash manual working approval].freeze

    def initialize(argv: ARGV, env: ENV, input: $stdin, output: $stdout)
      @argv = argv
      @env = env
      @input = input
      @output = output
      @output.sync = true
    end

    def run
      trap("TERM") { exit 0 }
      return run_claude_stream if claude_stream?
      return run_codex_exec if codex_exec?

      session = conversation
      sleep 0.1
      control(status: "idle", ready: true, session:)
      @input.each_line do |line|
        message = JSON.parse(line)
        case message["type"]
        when "prompt" then receive_prompt(message["text"].to_s)
        when "keys" then handle_keys(Array(message["keys"]))
        end
      end
    end

    private

    # The conversation id this launch runs: the one it resumes, or a new one.
    def conversation
      resume_id = @argv[@argv.index("--resume") + 1] if @argv.include?("--resume")
      resume_id ||= @argv[1] if @argv.first == "resume"
      resume_id ||= @argv[@argv.index("resume") + 1] if codex_exec? && @argv.include?("resume")
      if resume_id
        unless File.exist?(conversation_path(resume_id))
          say("No conversation found with session ID: #{resume_id}")
          exit 1
        end
        say("fake agent resumed conversation #{resume_id}")
        return resume_id
      end

      "fake-#{SecureRandom.hex(4)}".tap do |id|
        path = conversation_path(id)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "")
      end
    end

    def conversation_path(id)
      root = @env["FAKE_AGENT_CONVERSATIONS_DIR"].to_s
      root = File.join(Dir.tmpdir, "fake-agent-conversations") if root.empty?
      File.join(root, Digest::SHA256.hexdigest(File.realpath(Dir.pwd)), File.basename(id))
    end

    def receive_prompt(text)
      return answer_approval(text) if @awaiting_approval
      return say("fake agent lost a #{text.length}-character prompt") if lose_prompt?(text)
      return handle_prompt(text) unless text.match?(UNSUBMITTED)

      control(status: "working")
      sleep 0.05
      control(status: "idle")
      @unsubmitted = text
      say("fake agent left a #{text.length}-character prompt unsubmitted")
    end

    # `lost-once` remembers, beside this directory's conversations, that a
    # launch here already lost one.
    def lose_prompt?(text)
      lost = text.match(LOST)
      return false unless lost
      return true unless lost[1]

      marker = conversation_path(".prompt-lost-once")
      return false if File.exist?(marker)

      FileUtils.mkdir_p(File.dirname(marker))
      File.write(marker, "")
      true
    end

    def answer_approval(text)
      @awaiting_approval = false
      say("fake agent took a #{text.length}-character input as the answer to its approval prompt")
      control(status: "idle")
    end

    def handle_keys(keys)
      say("(keys #{keys.join(' ')})")
      return unless keys.include?("Enter") && @unsubmitted

      text, @unsubmitted = @unsubmitted, nil
      handle_prompt(text)
    end

    def handle_prompt(text)
      control(status: "working")
      mode = text[DIRECTIVE, 1] || @env.fetch("FAKE_AGENT_MODE", "done")
      say("fake agent received a #{text.length}-character prompt; mode #{mode}")
      say("fake agent read: #{text.lines.map(&:strip).reject(&:empty?).last}")
      # A moment of "working", as a real CLI shows. Not the whole of
      # SessionLauncher.submit_prompt_if_unsent!'s window, so a launch usually
      # ends with its (harmless) Enter on an empty input box -- but long
      # enough, at its real 0.5 s sampling, to count as sustained work, which
      # is what spares the launch the retried Enters meant for a prompt that
      # was never picked up. Specs, sampling far faster, shorten it.
      sleep Float(@env.fetch("FAKE_AGENT_WORK_SECONDS", "2.5"))

      case mode
      when "done", "blocked", "failed" then report(mode)
      when "dirty"
        File.write("FAKE_AGENT_CHANGES.md", "Left uncommitted by the fake agent.\n")
        report("done")
      when "serve"
        say(leave_server)
        report("done")
      when "crash"
        say("fake agent crashing without reporting")
        exit 3
      when "manual" then nil
      when "working" then return
      when "approval"
        @awaiting_approval = true
        say("Allow this command? (y/n)")
        return control(status: "blocked")
      else say("unknown fake-agent mode #{mode.inspect}; expected one of #{MODES.join(', ')}")
      end
      control(status: "idle")
    end

    def report(outcome)
      url, token = mcp_endpoint
      result = PaneyardSandbox::McpClient.new(url, token:).call_tool(
        "report_idle", outcome:, summary: "Fake agent reported `#{outcome}` from #{Dir.pwd}."
      )
      say("report_idle #{outcome}: #{result.to_json}")
    rescue StandardError => error
      say("report_idle failed: #{error.class}: #{error.message}")
    end

    # Read the URL and bearer from the launch args, as the real CLI would:
    # claude's point at the MCP config file RunSessionRunner wrote; codex's
    # carry them as -c overrides. Sessions get nothing in their environment.
    def mcp_endpoint
      config_path = @argv[@argv.index("--mcp-config") + 1] if @argv.include?("--mcp-config")
      if config_path && File.exist?(config_path)
        server = JSON.parse(File.read(config_path)).dig("mcpServers", "paneyard")
        return [ server.fetch("url"), server.dig("headers", "Authorization").to_s.delete_prefix("Bearer ") ]
      end

      overrides = @argv.each_cons(2).select { |flag, _| flag == "-c" }.map(&:last)
      url = overrides.find { |value| value.start_with?("mcp_servers.paneyard.url=") }
      headers = overrides.find { |value| value.start_with?("mcp_servers.paneyard.http_headers=") }
      raise "no paneyard MCP config in the launch args" unless url && headers

      [ JSON.parse(url.split("=", 2).last), headers[/Bearer ([^"]+)"/, 1] ]
    end

    # --- headless CLIs (the process backend) ---------------------------------

    def claude_stream?
      index = @argv.index("--output-format")
      index && @argv[index + 1] == "stream-json"
    end

    def codex_exec?
      @argv.first == "exec" && @argv.include?("--json")
    end

    def run_claude_stream
      session = conversation
      @cost = 0.0
      emit("type" => "system", "subtype" => "init", "session_id" => session, "model" => "fake-agent", "cwd" => Dir.pwd)
      @input.each_line do |line|
        content = JSON.parse(line).dig("message", "content")
        text = content.is_a?(Array) ? content.filter_map { |part| part["text"] }.join("\n") : content.to_s
        stream_turn(text, session:, claude: true)
      end
    end

    def run_codex_exec
      text = @input.read.to_s
      session = conversation
      emit("type" => "thread.started", "thread_id" => session)
      emit("type" => "turn.started")
      stream_turn(text, session:, claude: false)
    end

    def stream_turn(text, session:, claude:)
      return play_smoke(text, session:, claude:) if PaneyardSandbox::SmokePlayer.from(text)

      mode = text[DIRECTIVE, 1] || @env.fetch("FAKE_AGENT_MODE", "done")
      stream_say("fake agent received a #{text.length}-character prompt; mode #{mode}", claude:)
      stream_say("fake agent read: #{text.lines.map(&:strip).reject(&:empty?).last}", claude:)
      sleep Float(@env.fetch("FAKE_AGENT_WORK_SECONDS", "0.2"))

      case mode
      when "done", "blocked", "failed" then stream_report(mode, claude:)
      when "dirty"
        File.write("FAKE_AGENT_CHANGES.md", "Left uncommitted by the fake agent.\n")
        stream_report("done", claude:)
      when "serve"
        stream_say(leave_server, claude:)
        stream_report("done", claude:)
      when "crash"
        stream_say("fake agent crashing without reporting", claude:)
        exit 3
      when "manual" then nil
      when "working" then sleep
      when "approval"
        if claude
          answer = mcp_call("permission_prompt", tool_name: "Bash", input: { command: "rm -rf build" }, tool_use_id: "fake-tool-use")
          stream_say("permission_prompt answered: #{answer.to_json}", claude:)
        else
          stream_say("codex exec cannot ask for approval; reporting blocked", claude:)
          stream_report("blocked", claude:)
        end
      else stream_say("unknown fake-agent mode #{mode.inspect}; expected one of #{MODES.join(', ')}", claude:)
      end
      finish_turn(session, claude:)
    end

    # script/smoke_jobs's dry mode: the steps a `[smoke-player: ...]`
    # directive lists (PaneyardSandbox::SmokePlayer), in place of a mode.
    def play_smoke(text, session:, claude:)
      call = lambda do |tool, **arguments|
        url, token = mcp_endpoint
        PaneyardSandbox::McpClient.new(url, token:).call_tool(tool, **arguments)
      end
      case PaneyardSandbox::SmokePlayer.from(text).play(call:, say: ->(line) { stream_say(line, claude:) })
      when :working then sleep
      when :blocked
        if claude
          stream_say("permission_prompt answered: #{mcp_call('permission_prompt', tool_name: 'Bash', input: { command: 'rm -rf build' }, tool_use_id: 'smoke').to_json}", claude:)
        else
          stream_report("blocked", claude:)
        end
      end
      finish_turn(session, claude:)
    end

    def stream_report(outcome, claude:)
      result = mcp_call("report_idle", outcome:, summary: "Fake agent reported `#{outcome}` from #{Dir.pwd}.")
      stream_say("report_idle #{outcome}: #{result.to_json}", claude:)
    end

    def mcp_call(tool, **arguments)
      url, token = mcp_endpoint
      PaneyardSandbox::McpClient.new(url, token:).call_tool(tool, **arguments)
    rescue StandardError => error
      { "error" => "#{error.class}: #{error.message}" }
    end

    def stream_say(text, claude:)
      if claude
        emit("type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => text } ] })
      else
        emit("type" => "item.completed", "item" => { "id" => "item_#{SecureRandom.hex(2)}", "type" => "agent_message", "text" => text })
      end
    end

    def finish_turn(session, claude:)
      if claude
        @cost += Float(@env.fetch("FAKE_AGENT_COST_PER_TURN", "0.0125"))
        emit("type" => "result", "subtype" => "success", "session_id" => session, "total_cost_usd" => @cost.round(6),
          "num_turns" => 1, "usage" => { "input_tokens" => 1000, "output_tokens" => 200, "cache_read_input_tokens" => 50 })
      else
        emit("type" => "turn.completed", "usage" => { "input_tokens" => 1000, "cached_input_tokens" => 100, "output_tokens" => 200 })
      end
    end

    # A process like a dev server an agent's shell started in the
    # background and never stopped: in a process group of its own, in the
    # worktree, with the environment a command of the CLI's gets. Its
    # command names fake_agent, so a sandbox may signal it.
    def leave_server
      env = command_env
      pid = Process.spawn(env, RbConfig.ruby, "-e", "sleep", "fake_agent-server", pgroup: true,
        in: File::NULL, out: File::NULL, err: File::NULL)
      Process.detach(pid)
      "fake agent left a server running: pid #{pid}, TMPDIR #{env['TMPDIR'] || @env['TMPDIR']}"
    end

    # What claude adds to its commands' environment: its --settings `env`.
    def command_env
      index = @argv.index("--settings")
      settings = index ? JSON.parse(@argv[index + 1].to_s) : {}
      settings.is_a?(Hash) ? settings.fetch("env", {}).to_h { |key, value| [ key.to_s, value.to_s ] } : {}
    rescue JSON::ParserError
      {}
    end

    def emit(event)
      @output.puts(JSON.generate(event))
    end

    def control(**update)
      @output.puts(JSON.generate("fake_herdr" => update))
    end

    def say(text)
      @output.puts(text)
    end
  end
end
