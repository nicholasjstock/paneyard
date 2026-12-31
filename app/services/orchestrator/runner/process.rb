require "fileutils"
require "json"
require "open3"
require "securerandom"

module Orchestrator
  module Runner
    # The process backend (docs/process-backend.md): a run's session as a
    # headless CLI process on this machine, with no herdr. It answers the
    # same runner calls herdr's sessions do (Runner::Local routes each one
    # here by the session's ids), so nothing outside the runner knows which
    # backend a session has.
    #
    #   worktree   plain `git worktree add`, beside the repository in
    #              <its parent>/.paneyard-worktrees/<repository>/<branch>, and
    #              marked so removal is plain git too (Worktrees.remove!)
    #   process    script/process_session, detached in a process group of its
    #              own, running `claude -p` with stream-json in and out, or
    #              one `codex exec --json` per input; it outlives a restart of
    #              this process, and its pid is the session's
    #   files      everything about the session is in its directory,
    #              <runtime_root>/process-sessions/<key> (see
    #              script/process_session): the launch, the inputs, the
    #              stream, stderr. Status, the CLI's session id and usage are
    #              read back from the stream on every call, so a restarted
    #              Paneyard finds a session again from its id alone.
    #
    # Its herdr-shaped ids (workspace, tab and pane) are all the one string
    # "process//<key>". There are no panes and no layout: a process has
    # stdout, not a terminal (docs/process-backend.md).
    #
    # Named Runner::Process as the operator asked; inside Orchestrator::Runner
    # the Ruby core module is therefore always ::Process.
    module Process
      class Error < Runner::Error; end

      module_function

      PREFIX = "process//".freeze
      SESSIONS_DIR = "process-sessions".freeze
      WORKTREES_DIR = ".paneyard-worktrees".freeze
      MARKER = "paneyard-process-backend".freeze
      KEY = /\A[A-Za-z0-9._-]+\z/
      # How long launch waits for the CLI to show it started (a session id
      # in its stream) before trusting a process that is still running.
      LAUNCH_WAIT_SECONDS = 30
      LAUNCH_POLL_SECONDS = 0.1
      STOP_WAIT_SECONDS = 10

      class << self
        # The program run in place of claude and codex, as an argv prefix:
        # specs set it to script/fake_agent. Else PANEYARD_PROCESS_AGENT, else
        # the fake agent in a sandbox without real herdr, else the real CLI.
        attr_accessor :agent_command
      end

      def own?(id)
        id.to_s.start_with?(PREFIX)
      end

      def qualify(key)
        "#{PREFIX}#{key}"
      end

      def key(id)
        key = id.to_s.delete_prefix(PREFIX)
        raise Error, "not a process-backend session id: #{id.inspect}" unless own?(id) && key.match?(KEY)

        key
      end

      def session_dir(runtime_root, id)
        File.join(runtime_root.to_s, SESSIONS_DIR, key(id))
      end

      # --- worktrees ----------------------------------------------------------

      # Worktrees.provision!'s answer, made with git alone. A new session
      # directory key goes with it, as the session's ids.
      def provision_worktree(repository_path:, branch:, base_branch:, label:, current_target_root: nil, expected_base_sha: nil)
        repository = Pathname(repository_path)
        Sandbox.guard_path!(repository, "provision a worktree in")
        raise Error, "Repository does not exist: #{repository}" unless repository.directory?

        id = qualify("#{label.to_s.gsub(/[^A-Za-z0-9._-]/, '-').first(60)}-#{SecureRandom.hex(3)}")
        result = ->(path, base_sha, reused) {
          mark_worktree!(path)
          { "repository_path" => repository.to_s, "target_root" => path.to_s, "branch" => branch, "base_sha" => base_sha,
            "reused" => reused, "workspace_id" => id, "tab_id" => id, "pane_id" => id }
        }

        if current_target_root.present? && Worktrees.registered?(repository_path: repository, path: current_target_root)
          return result.call(current_target_root, nil, true)
        end

        path = worktree_path(repository, branch)
        raise Error, "#{path} already exists and is not this run's worktree" if File.exist?(path)

        FileUtils.mkdir_p(File.dirname(path))
        if Worktrees.branch_exists?(repository_path: repository, branch:)
          Worktrees.git!(repository, "worktree", "add", path, branch)
          return result.call(path, nil, false)
        end

        problem = Worktrees.base_branch_problem(repository, base_branch)
        raise Error, "Base branch `#{base_branch}`: #{problem.fetch('message')}" if problem

        base = Worktrees.expected_base!(repository, base_branch, expected_base_sha)
        Worktrees.git!(repository, "worktree", "add", "-b", branch, path, base)
        result.call(path, Worktrees.git!(Pathname(path), "rev-parse", "HEAD").strip, false)
      rescue Sandbox::Violation => error
        raise Error, error.message
      end

      def worktree_path(repository, branch)
        File.join(repository.realpath.dirname.to_s, WORKTREES_DIR, repository.basename.to_s, branch.tr("/", "-"))
      end

      def mark_worktree!(path)
        File.write(File.join(HerdrSessions.git_dir!(path), MARKER), "process\n")
      end

      # Whether `path` is a worktree this backend made, which git alone
      # removes (Worktrees.remove!).
      def worktree?(path)
        File.exist?(File.join(HerdrSessions.git_dir!(path), MARKER))
      rescue Runner::Error, SystemCallError
        false
      end

      # --- sessions -----------------------------------------------------------

      # SessionLauncher.open's answer: the runtime files the CLI reads (the
      # MCP config for claude/opencode, the prompt) and the session directory.
      # A workspace layout has nothing to be built in, so it is not used.
      def open(spec, runtime_root:)
        id = spec.fetch(:herdr_pane_id)
        dir = session_dir(runtime_root, id)
        FileUtils.mkdir_p(File.join(dir, "inbox", "delivered"))
        runtime_dir = File.join(runtime_root.to_s, Attachments.sanitize_run_id(spec.fetch(:run_id)))
        FileUtils.mkdir_p(runtime_dir)
        mcp_config_path = File.join(runtime_dir, "mcp.json")
        case spec.fetch(:driver)
        when "claude"
          SessionArgs.write_claude_mcp_config(mcp_config_path, spec[:capability_token], mcp_url: spec.fetch(:mcp_url),
            scratch: Scratch.create!(runtime_root, spec.fetch(:run_id)),
            client_key: spec[:client_key], extra_mcp_servers: spec[:extra_mcp_servers])
        when "opencode"
          # opencode reads its MCP config from XDG_CONFIG_HOME; write it to a
          # per-session directory named after the session id so concurrent jobs
          # never share a config directory.
          xdg_config_home = File.join(runtime_dir, "xdg-config")
          SessionArgs.write_opencode_mcp_config(xdg_config_home, spec[:capability_token], mcp_url: spec.fetch(:mcp_url))
          mcp_config_path = xdg_config_home # stored in launch.json as "mcp_config_path"
        end
        if spec[:prompt]
          prompt_path = File.join(runtime_dir, "prompt.txt")
          File.write(prompt_path, spec[:prompt])
        end
        { "workspace_id" => id, "tab_id" => id, "pane_id" => id, "mcp_config_path" => mcp_config_path, "prompt_path" => prompt_path }
      end

      # Starts script/process_session for the session, detached, and waits
      # until the CLI shows it started (its session id in the stream) or the
      # session is over. One that ended first -- a --resume of a conversation
      # the CLI does not have exits at once -- is a LaunchError with its
      # stderr, which RunSessionRunner.launch_agent! answers with a fresh
      # start in the same session directory; the failed attempt's stream is
      # kept beside it.
      #
      # A claude that exited because .claude.json was not valid JSON when it
      # started (ClaudeConfigError.headless?: another session was rewriting
      # it) is started once more, a moment later; twice is a LaunchError
      # that says so.
      def launch(spec, pane_id:, mcp_config_path:, runtime_root:)
        config_retried = false
        begin
          launch_once(spec, pane_id:, mcp_config_path:, runtime_root:)
        rescue ConfigUnreadable
          raise LaunchError, "#{ClaudeConfigError::TWICE} (run #{spec.fetch(:run_id)})" if config_retried

          config_retried = true
          # So that the next attempt's stderr is its own.
          stderr = File.join(session_dir(runtime_root, pane_id), "stderr.log")
          File.rename(stderr, "#{stderr}.config-error") if File.exist?(stderr)
          Rails.logger.warn("[Runner::Process] run #{spec.fetch(:run_id)}: claude exited because .claude.json was not " \
                            "valid JSON when it started; starting it once more")
          sleep ClaudeConfigError::RETRY_DELAY_SECONDS
          retry
        end
      end

      class ConfigUnreadable < LaunchError; end

      def launch_once(spec, pane_id:, mcp_config_path:, runtime_root:)
        dir = session_dir(runtime_root, pane_id)
        retire_previous_attempt!(dir)
        # The prompt this launch delivers: a fresh start after a failed
        # resume brings a different one than open wrote.
        prompt_path = File.join(runtime_root.to_s, Attachments.sanitize_run_id(spec.fetch(:run_id)), "prompt.txt")
        File.write(prompt_path, spec[:prompt]) if spec[:prompt]
        launch = launch_record(spec, mcp_config_path:, prompt_path:)
        guard_agent!(launch)
        path = File.join(dir, "launch.json")
        File.write(path, JSON.generate(launch))
        File.chmod(0o600, path)
        SessionLauncher.trust_folder!(spec.fetch(:driver), spec.fetch(:cwd))

        scratch = Scratch.create!(runtime_root, spec.fetch(:run_id))
        extra_env = Scratch.env(scratch, brief_dir: spec[:brief_dir])
        # opencode reads its per-session MCP config from XDG_CONFIG_HOME; set
        # it here so the spawned process (not the whole daemon) gets it.
        extra_env["XDG_CONFIG_HOME"] = mcp_config_path if spec.fetch(:driver) == "opencode"
        pid = ::Process.spawn(environment(runtime_root).merge(extra_env), RbConfig.ruby, Rails.root.join("script", "process_session").to_s, dir, *agent_prefix,
          unsetenv_others: true, pgroup: true, chdir: spec.fetch(:cwd), in: File::NULL,
          out: [ File.join(dir, "supervisor.log"), "a" ], err: [ File.join(dir, "supervisor.log"), "a" ])
        ::Process.detach(pid)
        File.write(File.join(dir, "pid"), "#{pid}\n")
        cli_session_id = wait_until_started!(dir, pid, spec)
        { "pid" => pid, "lost_prompts" => [], "cli_session_id" => cli_session_id }
      end

      def launch_record(spec, mcp_config_path:, prompt_path:)
        driver = spec.fetch(:driver)
        record = {
          "driver" => driver, "cwd" => spec.fetch(:cwd), "model" => spec.fetch(:model), "mcp_url" => spec.fetch(:mcp_url),
          "mcp_config_path" => mcp_config_path, "capability_token" => spec[:capability_token],
          "resume_session_id" => spec[:resume_session_id], "prompt_path" => (prompt_path if spec[:prompt]),
          "extra_mcp_servers" => spec[:extra_mcp_servers], "client_key" => spec[:client_key]
        }
        case driver
        when "claude"
          record.merge("argv" => [ *agent_prefix_for("claude"), *SessionArgs.headless_claude_args(
            root_dir: spec.fetch(:cwd), mcp_config_path:, model: spec.fetch(:model), resume_session_id: spec[:resume_session_id]
          ) ])
        when "codex"
          record.merge("exec_argv" => [ *agent_prefix_for("codex"), *SessionArgs.headless_codex_args(
            mcp_url: spec.fetch(:mcp_url), capability_token: spec[:capability_token], model: spec.fetch(:model),
            extra_mcp_servers: spec[:extra_mcp_servers], client_key: spec[:client_key]
          ) ])
        when "opencode"
          # `argv` is passed to script/process_session as the agent command.
          # XDG_CONFIG_HOME is set in the spawned process's env (not on the
          # command line) by launch_once, using mcp_config_path stored here.
          record.merge("argv" => [ *agent_prefix_for("opencode"), *SessionArgs.headless_opencode_args(
            model: spec.fetch(:model), resume_session_id: spec[:resume_session_id]
          ) ])
        else raise LaunchError, "unsupported driver: #{driver.inspect}"
        end
      end

      def retire_previous_attempt!(dir)
        events = File.join(dir, "events.jsonl")
        File.rename(events, File.join(dir, "events-#{Time.now.utc.strftime('%Y%m%dT%H%M%S%N')}.jsonl")) if File.exist?(events)
        Dir.glob(File.join(dir, "inbox", "*.json")).each { |path| File.delete(path) }
      end

      def wait_until_started!(dir, pid, spec)
        deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + LAUNCH_WAIT_SECONDS
        loop do
          parsed = read_events(dir)
          # Its `result` carries a session id too, so this comes first.
          if spec.fetch(:driver) == "claude" && config_unreadable?(dir, parsed, alive: alive?(pid))
            stop!(pid)
            raise ConfigUnreadable, "#{ClaudeConfigError::FAILURE} (run #{spec.fetch(:run_id)})"
          end
          return parsed[:cli_session_id] if parsed[:cli_session_id]

          unless alive?(pid)
            raise LaunchError, "the #{spec.fetch(:driver)} process for run #{spec.fetch(:run_id)} exited before it started a " \
              "session#{parsed[:exit_status] ? " (status #{parsed[:exit_status]})" : ''}#{encoding_failure(dir)}. #{why_it_ended(dir)}"
          end
          # Still running without a session id: trust it, as the herdr
          # backend trusts a CLI that is up.
          return nil if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) > deadline

          sleep LAUNCH_POLL_SECONDS
        end
      end

      # The stream's startup failure, or, once the CLI has exited, its stderr.
      def config_unreadable?(dir, parsed, alive:)
        ClaudeConfigError.headless?(result_event: parsed[:startup_failure]) ||
          (!alive && ClaudeConfigError.headless?(stderr: tail(File.join(dir, "stderr.log"), 40)))
      end

      # { "agent_status", "cli_session_id", "usage" }, or nil when there is no
      # such session here at all. agent_status is herdr's enum: working while
      # an input is waiting or has not been answered, else idle.
      def state(runtime_root, id)
        dir = session_dir(runtime_root, id)
        return nil unless File.directory?(dir)

        parsed = read_events(dir)
        pending = Dir.glob(File.join(dir, "inbox", "*.json")).size
        working = pending.positive? || parsed[:inputs] > parsed[:turns]
        { "agent_status" => working && parsed[:exit_status].nil? ? "working" : "idle",
          "cli_session_id" => parsed[:cli_session_id], "usage" => parsed[:usage] }
      end

      # The input goes in the session's inbox, which script/process_session
      # delivers in order: to claude's stdin as a stream-json user message,
      # or as the next codex turn. Refused when the session is not running.
      def send_prompt(runtime_root, id, text)
        dir = session_dir(runtime_root, id)
        pid = session_pid(dir)
        raise Error, "process session #{key(id)} is not running" unless pid && alive?(pid)

        name = "#{Time.now.utc.strftime('%Y%m%dT%H%M%S%N')}-#{SecureRandom.hex(3)}.json"
        tmp = File.join(dir, "inbox", ".#{name}.tmp")
        File.write(tmp, JSON.generate("text" => text))
        File.rename(tmp, File.join(dir, "inbox", name))
        nil
      end

      # The session's "screen": the tail of its transcript, rendered from
      # the stream as plain lines.
      def snapshot(runtime_root, id, lines:)
        dir = session_dir(runtime_root, id)
        return nil unless File.directory?(dir)

        rendered_lines(dir).last(lines).join("\n")
      end

      TRANSCRIPT_LINES_PER_READ = 500

      # `paneyard attach`'s live view: the transcript's rendered lines from
      # position `from` on (a negative `from` is the last -from lines), at
      # most TRANSCRIPT_LINES_PER_READ, with the position to read from next
      # and what the agent is doing now. The rendering only ever grows at the
      # end (a retired attempt's stream sorts before the live one), so a
      # position stays valid for the session's life.
      def transcript(runtime_root, id, from:)
        dir = session_dir(runtime_root, id)
        return nil unless File.directory?(dir)

        rendered = rendered_lines(dir)
        from = from.to_i.negative? ? [ rendered.size + from.to_i, 0 ].max : [ from.to_i, rendered.size ].min
        lines = rendered[from, TRANSCRIPT_LINES_PER_READ] || []
        current = state(runtime_root, id)
        { "from" => from, "next" => from + lines.size, "lines" => lines, "agent_status" => current["agent_status"],
          "exited" => !read_events(dir)[:exit_status].nil? }
      end

      def rendered_lines(dir)
        Dir.glob(File.join(dir, "events*.jsonl")).sort_by { |path| [ path.end_with?("events.jsonl") ? 1 : 0, path ] }
          .flat_map { |path| File.foreach(path).flat_map { |line| render(line) } }
      end

      # Stops the session's process group, if it still runs. The session
      # directory stays: it is the session's record.
      def close(runtime_root, id)
        pid = session_pid(session_dir(runtime_root, id))
        stop!(pid) if pid
        nil
      end

      # `paneyard takeover`: stops the session's process and answers with the
      # interactive command that resumes its conversation, for the operator
      # to run in their own terminal: { "cwd", "command", "args",
      # "cli_session_id" }. The capability stays valid while the run's
      # session is open, so the resumed CLI still reports.
      def take_over(runtime_root, id)
        dir = session_dir(runtime_root, id)
        raise Error, "there is no process session #{key(id)} here" unless File.directory?(dir)

        launch = JSON.parse(File.read(File.join(dir, "launch.json")))
        cli_session_id = read_events(dir)[:cli_session_id] || launch["resume_session_id"]
        raise Error, "process session #{key(id)} never started a conversation to resume" if cli_session_id.blank?

        pid = session_pid(dir)
        stop!(pid) if pid
        command, args = SessionArgs.build(
          driver: launch.fetch("driver"), root_dir: launch.fetch("cwd"), mcp_config_path: launch["mcp_config_path"],
          capability_token: launch["capability_token"], mcp_url: launch.fetch("mcp_url"), model: launch["model"],
          resume_session_id: cli_session_id, extra_mcp_servers: launch["extra_mcp_servers"], client_key: launch["client_key"]
        )
        { "cwd" => launch.fetch("cwd"), "command" => command, "args" => args, "cli_session_id" => cli_session_id }
      end

      # --- the stream ---------------------------------------------------------

      # What the session's stream says: { inputs:, turns:, cli_session_id:,
      # usage:, exit_status: }. claude ends each turn with a `result` event
      # and codex's turns are paneyard_turn_end; claude's total_cost_usd is
      # the process's running total (so the last one is the session's), and
      # its per-turn `usage` and codex's turn.completed `usage` are summed.
      # codex reports no cost. opencode uses `session.idle` for each turn
      # end, `sessionID` as its session id, and `message.updated` on the
      # final assistant message for cost and token usage.
      def read_events(dir)
        parsed = { inputs: 0, turns: 0, cli_session_id: nil, exit_status: nil }
        usage = { "input_tokens" => 0, "output_tokens" => 0, "cache_read_input_tokens" => 0, "cache_creation_input_tokens" => 0 }
        cost = nil
        path = File.join(dir, "events.jsonl")
        if File.exist?(path)
          File.foreach(path) do |line|
            event = parse(line) or next
            # opencode events carry sessionID on most events; pick it up early.
            parsed[:cli_session_id] ||= event["sessionID"] if event["sessionID"].present?
            case event["type"]
            when "paneyard_input" then parsed[:inputs] += 1
            when "paneyard_turn_end" then parsed[:turns] += 1
            when "paneyard_exit" then parsed[:exit_status] = event["status"]
            when "system" then parsed[:cli_session_id] ||= event["session_id"]
            when "thread.started" then parsed[:cli_session_id] ||= event["thread_id"]
            when "result"
              parsed[:startup_failure] ||= event if event["startup_failure_reason"]
              parsed[:turns] += 1
              parsed[:cli_session_id] ||= event["session_id"]
              cost = event["total_cost_usd"].to_f if event.key?("total_cost_usd")
              add_usage(usage, event["usage"])
            when "turn.completed"
              add_usage(usage, event["usage"]&.then { |u| u.merge("cache_read_input_tokens" => u["cached_input_tokens"]) })
            # opencode --format json events: step_finish is one completed turn;
            # tokens and cost come from part.tokens / part.cost on step_finish.
            when "step_finish"
              parsed[:turns] += 1
              tokens = event.dig("part", "tokens") || {}
              add_usage(usage, {
                "input_tokens" => tokens["input"].to_i,
                "output_tokens" => tokens["output"].to_i,
                "cache_read_input_tokens" => tokens.dig("cache", "read").to_i,
                "cache_creation_input_tokens" => tokens.dig("cache", "write").to_i
              })
              turn_cost = event.dig("part", "cost")
              cost = (cost || 0) + turn_cost.to_f if turn_cost
            end
          end
        end
        parsed[:usage] = usage.merge("cost_usd" => cost, "turns" => parsed[:turns]).compact
        parsed
      end

      def add_usage(total, usage)
        return unless usage.is_a?(Hash)

        total.each_key { |key| total[key] += usage[key].to_i }
      end

      def parse(line)
        event = JSON.parse(line)
        event.is_a?(Hash) ? event : nil
      rescue JSON::ParserError
        nil
      end

      RENDER_CHARS = 2000

      def render(line)
        event = parse(line)
        return [ line.chomp ].reject(&:empty?) unless event

        text = case event["type"]
        when "paneyard_input" then "> #{event['text']}"
        when "paneyard_turn_end" then "[turn process exited #{event['status']}]"
        when "paneyard_exit" then "[session process exited #{event['status']}]"
        when "system" then event["subtype"] == "init" ? "[#{event['model']} session #{event['session_id']}]" : nil
        when "thread.started" then "[codex thread #{event['thread_id']}]"
        when "assistant", "user" then render_message(event["message"])
        when "result"
          "[turn #{event['subtype']}#{event['total_cost_usd'] ? format(', total $%.4f', event['total_cost_usd']) : ''}]" \
            "#{event['result'].present? && event['subtype'] != 'success' ? " #{event['result']}" : ''}"
        when "item.completed" then render_codex_item(event["item"] || {})
        when "turn.completed" then "[turn done: #{event.dig('usage', 'input_tokens')} in, #{event.dig('usage', 'output_tokens')} out]"
        when "turn.failed", "error" then "[#{event['type']}: #{event.dig('error', 'message') || event['message']}]"
        # opencode --format json events
        when "step_start" then "[opencode #{event['sessionID']}]"
        when "text" then event.dig("part", "text")
        when "tool_use"
          name = event.dig("part", "tool") || event.dig("part", "toolName")
          "* #{name}"
        when "step_finish"
          tokens = event.dig("part", "tokens") || {}
          total_cost = event.dig("part", "cost")
          "[turn done: #{tokens['input']} in, #{tokens['output']} out#{total_cost ? format(', $%.4f', total_cost) : ''}]"
        when "error"
          err = event["error"] || {}
          "[error: #{err.dig('data', 'message') || err['name']}]"
        end
        return [] if text.to_s.empty?

        # An input is already cut to script/process_session's record of it.
        (event["type"] == "paneyard_input" ? text : clip(text)).split("\n")
      end

      def render_message(message)
        Array(message&.fetch("content", nil)).filter_map do |part|
          next part if part.is_a?(String)

          case part["type"]
          when "text" then part["text"]
          when "tool_use" then "* #{part['name']} #{clip(part['input'].to_json, 300)}"
          when "tool_result"
            content = part["content"].is_a?(Array) ? part["content"].filter_map { |c| c["text"] }.join("\n") : part["content"].to_s
            "  -> #{clip(content, 500)}"
          end
        end.join("\n")
      end

      def render_codex_item(item)
        case item["type"]
        when "agent_message", "reasoning" then item["text"]
        when "command_execution" then "$ #{item['command']}\n  -> #{clip(item['aggregated_output'].to_s, 500)}"
        when "file_change" then "* changed #{Array(item['changes']).map { |c| c['path'] }.join(', ')}"
        when "mcp_tool_call" then "* #{item['server']}.#{item['tool']}"
        else "* #{item['type']}"
        end
      end

      def clip(text, chars = RENDER_CHARS)
        text = text.to_s
        text.length > chars ? "#{text[0, chars]} [...]" : text
      end

      # --- processes ----------------------------------------------------------

      def session_pid(dir)
        pid = File.read(File.join(dir, "pid")).to_i
        pid.positive? ? pid : nil
      rescue SystemCallError
        nil
      end

      def alive?(pid)
        ::Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      # SIGTERM to the session's process group, then SIGKILL if it is still
      # there after STOP_WAIT_SECONDS. Only a group a sandbox may signal.
      def stop!(pid)
        return unless alive?(pid) && Sandbox.allows_signal?(pid)

        ::Process.kill("TERM", -pid)
        deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + STOP_WAIT_SECONDS
        sleep LAUNCH_POLL_SECONDS while alive?(pid) && ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) < deadline
        ::Process.kill("KILL", -pid) if alive?(pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      # --- the CLI and its environment -----------------------------------------

      # Only for the supervisor's own command line, where it names the
      # agent: a sandbox signals only a process group whose leader's command
      # mentions fake_agent (Sandbox.allows_signal?).
      def agent_prefix
        configured_agent || []
      end

      def agent_prefix_for(driver)
        configured_agent || [ driver ]
      end

      def configured_agent
        return Array(agent_command) if agent_command.present?
        return [ RbConfig.ruby, ENV["PANEYARD_PROCESS_AGENT"] ] if ENV["PANEYARD_PROCESS_AGENT"].present?
        return [ RbConfig.ruby, Rails.root.join("script", "fake_agent").to_s ] if Sandbox.enabled? && !Sandbox.real_herdr?

        nil
      end

      # A sandbox runs no real CLI unless real herdr was opted in, which is
      # also the opt-in to real model use.
      def guard_agent!(launch)
        Sandbox.guard_process_agent!(launch["argv"] || launch["exec_argv"], launch["driver"])
      rescue Sandbox::Violation => error
        raise LaunchError, error.message
      end

      # The operator's own environment, without Paneyard's (HerdrSessions
      # .session_env, as a headless herdr session gets), and with what their
      # shell adds to it (ShellEnvironment): a herdr pane starts in that
      # shell, but the CLI here is started directly, and what the daemon was
      # started with need not have it on PATH or say where it keeps its
      # sign-in. The fake agent keeps its conversations beside the sessions.
      # launch_once adds the job's scratch folder (Scratch) as TMPDIR. With no
      # locale in all that, the CLI gets a UTF-8 one (Locale).
      def environment(runtime_root)
        env = HerdrSessions.session_env
        env = ShellEnvironment.for(env) unless configured_agent
        env.delete(Scratch::BRIEF_ENV_NAME)
        env["FAKE_AGENT_CONVERSATIONS_DIR"] ||= ENV["FAKE_AGENT_CONVERSATIONS_DIR"].presence ||
          File.join(runtime_root.to_s, "fake-agent-conversations") if configured_agent
        env["FAKE_AGENT_WORK_SECONDS"] ||= ENV["FAKE_AGENT_WORK_SECONDS"] if ENV["FAKE_AGENT_WORK_SECONDS"]
        Locale.for(env)
      end

      # What the CLI said on stderr, or, when it never got that far (it could
      # not be started at all), what its supervisor said.
      def why_it_ended(dir)
        said = tail(File.join(dir, "stderr.log"), 40)
        return "Its stderr:\n#{said}" if said.strip.present? && said != "(none)"

        "It wrote nothing to stderr; its supervisor said:\n#{tail(File.join(dir, 'supervisor.log'), 12)}"
      end

      # A first-line reason when the CLI or its supervisor died of an
      # encoding error: text of the job that could not be read in the
      # encoding in use (a Paneyard started with no locale once gave
      # script/process_session US-ASCII), and which one.
      def encoding_failure(dir)
        said = [ "stderr.log", "supervisor.log" ].map { |name| tail(File.join(dir, name), 40).scrub }.join("\n")
        message, error = said.match(/: ([^\n]*) \((Encoding::\w+)\)$/)&.captures
        return "" unless error

        encoding = message[/ (?:on|to) ([\w-]+)\z/, 1] || message[/ and ([\w-]+)\z/, 1]
        ": its brief could not be read in the encoding in use#{encoding ? " (#{encoding})" : ''}, #{error}: #{message}"
      end

      def tail(path, lines)
        File.exist?(path) ? File.readlines(path).last(lines).join : "(none)"
      end
    end
  end
end
