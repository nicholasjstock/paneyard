module Orchestrator
  # A caller's per-run configuration, checked and normalised once, when the
  # run is queued (queue_run) or a local handoff queues its successor
  # (JobFinalization), and stored on the run (runs.execution_mode,
  # runs.finish_policy, runs.job_config), which is what get_run shows and what
  # every prompt of the run -- first launch, reopen, resume -- is composed from.
  #
  # What a caller can set, and nothing else:
  #
  #   instructions    free text added to the agent's prompt as its own section,
  #                   after Paneyard's worktree, authorization and reporting
  #                   rules and before the task (RunPrompt). It cannot remove
  #                   or replace those rules.
  #   finishPolicy    operator_review (default): the session reports and waits,
  #                   and only the operator ends it (job_finished only on an
  #                   explicit request, after a merge or push). local_handoff:
  #                   the caller authorizes the session to commit locally on
  #                   its own branch and end itself with job_finished, which
  #                   records the candidate commit and saves the artifacts --
  #                   no push or merge, which stay the operator's.
  #   mode            interactive (default) or headless: the same CLI session,
  #                   in a dedicated named herdr session nobody sees until they
  #                   attach (`herdr session attach <name>`).
  #   herdrSession    headless only: a named herdr session shared with other
  #                   headless jobs (e.g. Lab's "lab"), each job a workspace
  #                   of its own in it, instead of a pyd-<run> session per
  #                   job. Paneyard starts it if need be and never stops it.
  #   artifacts       worktree paths or globs local_handoff saves.
  #   successors      how many follow-up jobs a local handoff may queue, in a
  #                   chain (each successor gets one fewer).
  #   timeoutMinutes  ends a session still holding its slot after this long.
  #   sessionTools    all (default): the session's /mcp/run has every tool
  #                   (queue_run, list_runs, get_run, list_workspaces,
  #                   send_session_message too). report: only report_idle,
  #                   job_finished and the permission prompt
  #                   (RunMcpServer::REPORT_TOOLS), enforced on the server.
  #   extraMcpServers names of the instance's extra MCP servers
  #                   (Runner::ExtraMcpServers) this job gets; default all,
  #                   [] none.
  #   backend         herdr (default) or process (SessionBackend,
  #                   docs/process-backend.md): a detached headless CLI with
  #                   no herdr. Already resolved against the workspace and
  #                   instance defaults when it reaches build!. A process
  #                   session is unattended, so it gets the headless timeout;
  #                   mode headless and herdrSession are herdr's own.
  #
  # Unattended authority (headless, local_handoff, successors) is the
  # operator's to grant, so only /mcp/admin can ask for it; a run session can
  # pass it on only as a successor, within its own workspace and budget.
  module JobConfig
    class Invalid < ArgumentError; end

    module_function

    MAX_INSTRUCTIONS = 20_000
    MAX_ARTIFACTS = 50
    MAX_SUCCESSORS = 10
    SESSION_TOOLS = %w[all report].freeze
    MAX_EXTRA_MCP_SERVERS = 50
    MAX_TIMEOUT_MINUTES = 7 * 24 * 60
    # A headless session nobody is watching gets a ceiling unless the caller
    # names one.
    DEFAULT_HEADLESS_TIMEOUT_MINUTES = 240
    # A named herdr session's name, as Runner::HerdrSessions::NAME takes it
    # (spec/services/orchestrator/job_config_spec.rb keeps the two equal).
    HERDR_SESSION_NAME = /\A[a-z][a-z0-9-]{0,39}\z/
    # The prefix of the session Paneyard gives a single headless run
    # (RunSessionRunner.herdr_session_name), and stops when it ends; the
    # runner tells the two kinds apart by it (HerdrSessions.shared_name?).
    RUN_HERDR_SESSION_PREFIX = "pyd-".freeze

    # Returns the run attributes: { execution_mode:, finish_policy:, job_config: }.
    def build!(instructions: nil, finish_policy: nil, mode: nil, artifacts: nil, successors: nil, timeout_minutes: nil, herdr_session: nil,
               backend: nil, session_tools: nil, extra_mcp_servers: nil, from_run: false)
      mode = mode.presence || "interactive"
      finish_policy = finish_policy.presence || "operator_review"
      raise Invalid, "mode must be one of #{Run::EXECUTION_MODES.join(', ')}" unless Run::EXECUTION_MODES.include?(mode)
      raise Invalid, "finishPolicy must be one of #{Run::FINISH_POLICIES.join(', ')}" unless Run::FINISH_POLICIES.include?(finish_policy)

      instructions = instructions.to_s.strip
      raise Invalid, "instructions are limited to #{MAX_INSTRUCTIONS} characters" if instructions.length > MAX_INSTRUCTIONS

      artifacts = artifact_patterns!(artifacts)
      successors = integer!(successors, "successors", 0..MAX_SUCCESSORS) || 0
      timeout_minutes = integer!(timeout_minutes, "timeoutMinutes", 1..MAX_TIMEOUT_MINUTES)
      session_tools = session_tools.to_s.strip.presence || "all"
      raise Invalid, "sessionTools must be one of #{SESSION_TOOLS.join(', ')}" unless SESSION_TOOLS.include?(session_tools)

      extra_mcp_servers = extra_mcp_server_names!(extra_mcp_servers)
      backend = SessionBackend.validate!(backend.presence || SessionBackend::DEFAULT)
      if backend == "process" && (mode != "interactive" || herdr_session.present?)
        raise Invalid, "mode headless and herdrSession need herdr, and a process-backend job has none: drop them (a " \
          "process-backend job is headless already), or queue it with the herdr backend"
      end
      timeout_minutes ||= DEFAULT_HEADLESS_TIMEOUT_MINUTES if mode == "headless" || backend == "process"
      herdr_session = shared_herdr_session!(herdr_session, mode)

      if finish_policy != "local_handoff" && (artifacts.any? || successors.positive?)
        raise Invalid, "artifacts and successors need finishPolicy local_handoff"
      end
      if from_run && (mode != "interactive" || finish_policy != "operator_review")
        raise Invalid, "only the operator (/mcp/admin) can queue a headless or local_handoff job; a run session hands " \
          "off through job_finished's successor when its own job allows it"
      end

      if from_run && (session_tools != "all" || !extra_mcp_servers.nil?)
        raise Invalid, "only the operator (/mcp/admin) can set sessionTools or extraMcpServers; a run session cannot narrow or widen another job's"
      end

      {
        execution_mode: mode, finish_policy:,
        job_config: {
          "instructions" => instructions.presence, "artifacts" => artifacts.presence,
          "successors" => (successors if successors.positive?), "timeout_minutes" => timeout_minutes, "herdr_session" => herdr_session,
          "backend" => (backend unless backend == SessionBackend::DEFAULT),
          "session_tools" => (session_tools unless session_tools == "all"), "extra_mcp_servers" => extra_mcp_servers
        }.compact
      }
    end

    # What a local handoff's successor inherits: the same mode, policy,
    # instructions and artifacts, and one fewer successor.
    def for_successor(run)
      config = run.job_config.merge("successors" => run.successor_budget - 1)
      config.delete("successors") unless config["successors"].positive?
      { execution_mode: run.execution_mode, finish_policy: run.finish_policy, job_config: config }
    end

    # A shared named herdr session: a name herdr's socket path can take
    # (Runner::HerdrSessions::NAME), never herdr's own default session and
    # never one of the pyd-<run> names Paneyard gives (and stops with) a
    # single run.
    def shared_herdr_session!(name, mode)
      name = name.to_s.strip.presence
      return nil if name.nil?
      raise Invalid, "herdrSession needs mode headless" unless mode == "headless"
      unless shared_herdr_session_name?(name)
        raise Invalid, "herdrSession must match #{HERDR_SESSION_NAME.source}, and be neither \"default\" " \
          "nor start with \"#{RUN_HERDR_SESSION_PREFIX}\""
      end

      name
    end

    def shared_herdr_session_name?(name)
      name.to_s.match?(HERDR_SESSION_NAME) && name != "default" && !name.start_with?(RUN_HERDR_SESSION_PREFIX)
    end

    # Relative paths inside the worktree, or globs of them; never absolute and
    # never climbing out of it.
    def artifact_patterns!(artifacts)
      patterns = Array(artifacts).map { |pattern| pattern.to_s.strip }.reject(&:empty?).uniq
      raise Invalid, "at most #{MAX_ARTIFACTS} artifacts" if patterns.size > MAX_ARTIFACTS

      patterns.each do |pattern|
        if pattern.start_with?("/", "~") || pattern.split("/").include?("..") || pattern.include?("\\") || pattern.include?("\0")
          raise Invalid, "artifact #{pattern.inspect} must be a path inside the worktree, relative to it"
        end
      end
      patterns
    end

    # nil (all of the instance's servers) or a list of names, as
    # Runner::ExtraMcpServers takes them.
    def extra_mcp_server_names!(names)
      return nil if names.nil?
      raise Invalid, "extraMcpServers must be a list of server names" unless names.is_a?(Array) && names.all?(String)

      names = names.map(&:strip).uniq
      raise Invalid, "at most #{MAX_EXTRA_MCP_SERVERS} extraMcpServers" if names.size > MAX_EXTRA_MCP_SERVERS
      if (bad = names.find { |name| !name.match?(/\A[A-Za-z0-9_-]+\z/) })
        raise Invalid, "extraMcpServers name #{bad.inspect} may only use letters, digits, - and _"
      end

      names
    end

    def integer!(value, name, range)
      return nil if value.nil? || value == ""

      number = Integer(value, exception: false)
      raise Invalid, "#{name} must be an integer in #{range.min}..#{range.max}" unless number && range.cover?(number)

      number
    end
  end
end
