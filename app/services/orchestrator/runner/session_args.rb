module Orchestrator
  module Runner
    # Builds the command line for one run's interactive CLI session, per driver.
    #
    # Every detail here was established by running these CLIs for real inside a
    # herdr pane, not by reading --help, and several of them contradict what the
    # help output implies. Do not "simplify" a flag out of this file without
    # re-verifying it live -- the notes on each method record what actually
    # broke.
    #
    # The prompt is deliberately NOT part of any command line: it is submitted
    # separately via Herdr.agent_prompt once the session reports ready, so a
    # multi-KB prompt never has to survive being typed as a shell argv element.
    #
    # Which model to run is the orchestrator's decision (the operator's pick,
    # else Orchestrator::DefaultModels), so `model` always arrives resolved --
    # nil meaning no model flag, so the CLI uses its own configured model.
    # So does `mcp_url`: the orchestrator's /mcp endpoint as this machine
    # reaches it.
    module SessionArgs
      module_function

      # Which of the orchestrator's MCP endpoints a session talks to: a run's
      # session reports through /mcp/run with its own capability; a workspace's
      # lobby (Orchestrator::LobbyOpen) is the operator's own integration
      # session and gets /mcp/admin, which takes no credentials.
      MCP_ENDPOINTS = %w[run admin].freeze

      # Returns [command, args] for the given driver. Nothing goes in the
      # environment: a session's pane is the operator's own login shell
      # (herdr's worktree.create takes no env), so its /mcp/run capability
      # reaches the CLI in a config file (claude) or a -c override (codex).
      #
      # `env` (a run's scratch folder as TMPDIR, Runner::Scratch) likewise
      # goes in the CLI's config, for the commands it runs: claude's
      # --settings `env`, codex's shell_environment_policy.set.
      #
      # opencode's MCP config travels through XDG_CONFIG_HOME pointing at a
      # per-session directory Paneyard writes before launch; the process
      # backend sets that env var on the spawned process directly.
      def build(driver:, root_dir:, mcp_config_path:, capability_token:, mcp_url:, model:, resume_session_id: nil, mcp_endpoint: "run",
        env: {}, extra_mcp_servers: nil, client_key: nil)
        raise ArgumentError, "unsupported MCP endpoint: #{mcp_endpoint.inspect}" unless MCP_ENDPOINTS.include?(mcp_endpoint)

        case driver
        when "claude" then [ "claude", claude_args(root_dir:, mcp_config_path:, resume_session_id:, model:) + claude_env_args(env) ]
        when "codex" then [ "codex", codex_args(root_dir:, mcp_url:, capability_token:, resume_session_id:, model:, mcp_endpoint:, env:, extra_mcp_servers:, client_key:) ]
        when "opencode" then [ "opencode", opencode_args(root_dir:, model:, resume_session_id:) ]
        else raise ArgumentError, "unsupported driver: #{driver.inspect}"
        end
      end

      # Interactive claude. Confirmed live that --mcp-config/--add-dir/
      # --permission-mode work identically in a real interactive session -- they
      # are general CLI flags, not --print-specific.
      #
      # Deliberately absent compared to the old headless worker invocation:
      # --print/--output-format/--verbose (there is no stream-json log to
      # produce), --tools and --settings (those carried the planner's
      # per-step allowed-paths sandbox, which no longer exists -- a session owns
      # its whole worktree), --setting-sources "" (a session should load the
      # target repo's own CLAUDE.md and settings exactly as it would if the
      # operator ran `claude` by hand in that worktree), and
      # --disable-slash-commands (the operator types into this pane and should
      # keep their slash commands).
      #
      # --strict-mcp-config is kept: it guarantees the paneyard MCP server is
      # the one the session gets, and keeps startup predictable regardless of
      # whatever .mcp.json the target repo happens to ship.
      def claude_args(root_dir:, mcp_config_path:, model:, resume_session_id: nil)
        [
          *model_args("--model", model),
          "--permission-mode", "bypassPermissions",
          "--add-dir", root_dir,
          "--mcp-config", mcp_config_path,
          "--strict-mcp-config",
          *(resume_session_id ? [ "--resume", resume_session_id ] : [])
        ]
      end

      # Bare `codex` (no subcommand) is the real interactive TUI; `codex exec`
      # is its headless automation mode. Deliberately does NOT use
      # --dangerously-bypass-approvals-and-sandbox: confirmed live that this
      # exact flag, alone, with a completely fresh CODEX_HOME, makes
      # bare/interactive codex 0.147.0 fail immediately with "the argument
      # '--dangerously-bypass-approvals-and-sandbox' cannot be used multiple
      # times" (also seen as "...cannot be used with '--ask-for-approval'" when
      # combined with -a). It works fine for `codex exec`. `-s
      # danger-full-access` alone (no `-a`) is what actually works and was
      # confirmed live to reach a normal "permissions: YOLO mode" session with
      # no approval prompts.
      #
      # `codex resume <id>` mirrors `codex exec resume <id>`, which rejects -C
      # (a resumed session keeps the cwd it started with). Confirmed live on
      # 0.159.2 that `resume <id>` with the args below, and no -C, reopens the
      # conversation in its original cwd.
      #
      # check_for_update_on_startup=false is required. With an update pending,
      # the TUI opens on an "Update available" picker whose default choice is
      # "Update now (runs `brew upgrade --cask codex`)", so the prompt Paneyard
      # types plus its Enter picks it: codex upgraded itself, printed "Please
      # restart Codex." and exited before ever seeing the task. Confirmed live
      # on 0.159.2, fresh and resume, with a CODEX_HOME whose version.json
      # claimed 99.0.0: without the override the picker appears, with it the
      # session starts normally and takes a prompt. codex does flag an unknown
      # -c key ("`...` is ignored"), and does not flag this one. It is a
      # top-level ConfigToml key, and codex-rs/tui/src/updates.rs
      # (get_upgrade_version) returns early when it is false.
      #
      # The capability goes in as an http_headers override. Confirmed live on
      # 0.159.3, with nothing in the environment: codex sent
      # `Authorization: Bearer <token>` on initialize, the GET stream and
      # tools/list. (It used to be bearer_token_env_var, read from the pane's
      # env, which sessions no longer have.) The override is typed into the
      # pane's shell, so the token can land in the operator's shell history;
      # it is dead the moment the session ends (RunSession.authenticate_capability).
      #
      # A lobby's codex (mcp_endpoint "admin") gets /mcp/admin and no
      # http_headers override at all: that endpoint takes no credentials.
      def codex_args(root_dir:, mcp_url:, capability_token:, model:, resume_session_id: nil, mcp_endpoint: "run", env: {}, extra_mcp_servers: nil, client_key: nil)
        config_args = codex_config_args(mcp_url:, capability_token:, mcp_endpoint:, scratch: env[ExtraMcpServers::SCRATCH_ENV],
          client_key:, extra_mcp_servers:) + codex_env_args(env)
        sandbox_args = [ "-s", "danger-full-access" ]

        if resume_session_id
          [ "resume", resume_session_id, *model_args("--model", model), *sandbox_args, *config_args ]
        else
          [ *model_args("--model", model), *sandbox_args, *config_args, "-C", root_dir ]
        end
      end

      # claude's --settings takes a JSON string (the old headless worker
      # passed its sandbox this way); its `env` applies to every command the
      # session runs.
      def claude_env_args(env)
        env.present? ? [ "--settings", JSON.generate("env" => env) ] : []
      end

      # codex's shell_environment_policy.set, an inline table like
      # http_headers', is added to the environment of each command it runs.
      def codex_env_args(env)
        return [] if env.blank?

        [ "-c", "shell_environment_policy.set={#{env.map { |key, value| "#{key}=#{value.to_json}" }.join(',')}}" ]
      end

      def codex_config_args(mcp_url:, capability_token:, mcp_endpoint: "run", scratch: nil, client_key: nil, extra_mcp_servers: nil)
        [
          %(mcp_servers.paneyard.url=#{"#{mcp_url}/#{mcp_endpoint}".to_json}),
          *(mcp_endpoint == "run" ? [ %(mcp_servers.paneyard.http_headers={Authorization=#{"Bearer #{capability_token}".to_json}}) ] : []),
          %(mcp_servers.paneyard.default_tools_approval_mode="approve"),
          "check_for_update_on_startup=false",
          *codex_extra_server_overrides(scratch, client_key:, names: extra_mcp_servers)
        ].flat_map { |override| [ "-c", override ] }
      end

      # PANEYARD_EXTRA_MCP_SERVERS' servers as codex -c overrides. PANEYARD_SCRATCH
      # is forwarded from codex's own environment (env_vars) and, when the
      # job's folder is known, also set outright.
      def codex_extra_server_overrides(scratch, client_key: nil, names: nil)
        ExtraMcpServers.for_job(names:, scratch:, client_key:).flat_map do |name, server|
          prefix = "mcp_servers.#{name}"
          env = server["env"] || {}
          [
            %(#{prefix}.command=#{server["command"].to_json}),
            *(server["args"] ? [ %(#{prefix}.args=#{server["args"].to_json}) ] : []),
            *(env.empty? ? [] : [ %(#{prefix}.env={#{env.map { |key, value| "#{key.to_json}=#{value.to_json}" }.join(',')}}) ]),
            %(#{prefix}.env_vars=[#{ExtraMcpServers::SCRATCH_ENV.to_json}]),
            *(server["timeout"] ? [ %(#{prefix}.tool_timeout_sec=#{server["timeout"] / 1000.0}) ] : [])
          ]
        end
      end

      # The process backend's headless claude (Runner::Process): the same
      # flags as claude_args, in print mode with stream-json both ways, so
      # the stream carries the session id, status and cost, and more input
      # can follow on stdin (send_session_message). --verbose is required by
      # claude for stream-json output in print mode. A permission the agent
      # still needs goes to Paneyard's permission_prompt tool on /mcp/run
      # (McpTools::PermissionPromptTool) instead of an interactive prompt
      # nobody would see. Not run against a real model in Paneyard's checks.
      def headless_claude_args(root_dir:, mcp_config_path:, model:, resume_session_id: nil)
        [
          "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
          *claude_args(root_dir:, mcp_config_path:, model:, resume_session_id:),
          "--permission-prompt-tool", PERMISSION_PROMPT_TOOL
        ]
      end

      # The tool name claude sees for McpTools::PermissionPromptTool on the
      # paneyard MCP server.
      PERMISSION_PROMPT_TOOL = "mcp__paneyard__permission_prompt".freeze

      # The process backend's `codex exec --json`, up to where each turn's
      # process differs (`-C <root>` the first time, `resume <thread>` after;
      # script/process_session adds that and `-` for the input on stdin).
      # Options go before `resume`, which takes no -s of its own (codex
      # 0.171 `codex exec resume --help`). In exec mode codex never asks for
      # approval: with -s danger-full-access there is nothing to ask, and
      # there is no hook to send a question anywhere (docs/process-backend.md).
      def headless_codex_args(mcp_url:, capability_token:, model:, extra_mcp_servers: nil, client_key: nil)
        [ "exec", "--json", *model_args("--model", model), "-s", "danger-full-access",
          *codex_config_args(mcp_url:, capability_token:, client_key:, extra_mcp_servers:) ]
      end

      # No model means the CLI's own configured default: leave the flag out.
      def model_args(flag, model)
        model.present? ? [ flag, model ] : []
      end

      # A lobby's config (mcp_endpoint "admin") points at /mcp/admin with no
      # headers, since that endpoint takes no credentials.
      #
      # PANEYARD_EXTRA_MCP_SERVERS' servers (ExtraMcpServers) go in beside
      # paneyard, each with the job's PANEYARD_SCRATCH (`scratch`, when it has
      # a folder) and PANEYARD_CLIENT_KEY (`client_key`, when it has one) in its
      # environment; `extra_mcp_servers` names the ones it gets (nil: all).
      def write_claude_mcp_config(path, capability_token, mcp_url:, mcp_endpoint: "run", scratch: nil, client_key: nil, extra_mcp_servers: nil)
        server = { "type" => "http", "url" => "#{mcp_url}/#{mcp_endpoint}" }
        server["headers"] = { "Authorization" => "Bearer #{capability_token}" } if mcp_endpoint == "run"
        extra = ExtraMcpServers.for_job(names: extra_mcp_servers, scratch:, client_key:)
        config = { "mcpServers" => extra.merge("paneyard" => server) }
        File.write(path, "#{JSON.pretty_generate(config)}\n")
        File.chmod(0o600, path)
        path
      end

      # Interactive opencode (herdr backend). The MCP config must arrive via
      # XDG_CONFIG_HOME, which a herdr pane cannot receive as env -- the
      # operator's own config is used as-is for interactive sessions (MCP
      # connections at /mcp/admin need no credentials). A session that needs
      # /mcp/run must run on the process backend.
      #
      # --auto approves every permission not explicitly denied, matching the
      # bypassPermissions mode claude and codex use.
      def opencode_args(root_dir:, model:, resume_session_id: nil)
        [
          "run",
          *model_args("--model", model),
          "--auto",
          *(resume_session_id ? [ "--session", resume_session_id ] : []),
          "--dir", root_dir
        ]
      end

      # The process backend's headless opencode run. opencode's --format json
      # streams one JSON event per line to stdout, which script/process_session
      # captures in events.jsonl. --auto approves all permissions so the job
      # never blocks waiting for a prompt nobody will see.
      #
      # The MCP config is not on the command line: it is in XDG_CONFIG_HOME,
      # written per-session by write_opencode_mcp_config before the process
      # starts, so each job gets its own capability token.
      #
      # The prompt is NOT part of this argv: script/process_session appends it
      # as a positional argument per turn (run_opencode), together with
      # --session <id> after the first turn. This keeps the base args stable so
      # a restarted session can build its argv from launch.json without having
      # to re-read the prompt.
      def headless_opencode_args(model:, resume_session_id: nil)
        [
          "run",
          "--format", "json",
          *model_args("--model", model),
          "--auto"
        ]
      end

      # Writes an opencode config to `config_dir/opencode/opencode.jsonc`,
      # registering Paneyard's MCP server with the job's capability token.
      # Returns the config_dir path (set as XDG_CONFIG_HOME in the process env).
      #
      # The config carries only the MCP server; providers and models come from
      # the operator's real config, which the process also reads (opencode
      # merges configs from multiple paths).
      def write_opencode_mcp_config(config_dir, capability_token, mcp_url:, mcp_endpoint: "run")
        dir = File.join(config_dir, "opencode")
        FileUtils.mkdir_p(dir)
        path = File.join(dir, "opencode.jsonc")
        server = { "type" => "remote", "url" => "#{mcp_url}/#{mcp_endpoint}", "enabled" => true }
        server["headers"] = { "Authorization" => "Bearer #{capability_token}" } if mcp_endpoint == "run"
        config = { "mcp" => { "paneyard" => server } }
        File.write(path, "#{JSON.pretty_generate(config)}\n")
        File.chmod(0o600, path)
        config_dir
      end
    end
  end
end
