module Orchestrator
  # A command session: a run with no agent (queue_run's kind command). Any
  # command, run in a checkout of the workspace at a commit or ref, with its
  # log, an out directory and optionally a free port, on the run's runner
  # (Runner::Command, which needs no herdr). It is a run like any other for
  # list_runs, get_run, cancel_run, close_session and `paneyard attach`, but:
  #
  #   - nothing merges back: no branch, no worktree of the repository, no
  #     handoff; its checkout is its own and goes when it ends;
  #   - it ends by itself, with its exit status (0 done, else failed) and the
  #     tail of its log, or at its timeout, or when it is cancelled or
  #     closed (stopped), which kills its whole process group;
  #   - it takes no agent slot (RunConcurrency): commands have their own cap
  #     per runner (PANEYARD_MAX_CONCURRENT_COMMANDS, default 4), and a
  #     long-lived one (longLived, or port) takes none, so a preview held for a
  #     day never blocks a job;
  #   - it is the operator's: only /mcp/admin queues one.
  #
  # What it needs is in runs.job_config: "kind" "command", "command", "env",
  # "ref", "port", "long_lived", "timeout_minutes"; the commit it ran at is
  # runs.base_sha, its exit status and port are on its session.
  module CommandSession
    class Invalid < ArgumentError; end

    module_function

    KIND = "command".freeze
    DEFAULT_LIMIT = 4
    DEFAULT_TIMEOUT_MINUTES = 60
    # A server-like one is up until it is cancelled: a day, unless asked.
    DEFAULT_LONG_LIVED_TIMEOUT_MINUTES = 24 * 60
    MAX_COMMAND = 20_000
    MAX_ENV = 100
    ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    # Set by the runner (Runner::Command), so not the caller's to name.
    RESERVED_ENV = %w[PANEYARD_OUT PORT].freeze
    # A ref the runner will take (it checks again): never a flag, never `..`.
    REF = %r{\A(?!.*\.\.)[A-Za-z0-9_][A-Za-z0-9._/@^~+-]*\z}
    # Past its timeout by this much and still running (its supervisor should
    # have ended it): refresh! stops it.
    TIMEOUT_GRACE = 2.minutes

    # runs.job_config for a command session. Raises Invalid.
    def config!(command:, env: nil, ref: nil, refs: nil, port: nil, long_lived: nil, timeout_minutes: nil)
      command = command.to_s
      raise Invalid, "a command session needs a command" if command.strip.empty?
      raise Invalid, "command is limited to #{MAX_COMMAND} characters" if command.length > MAX_COMMAND

      env = env!(env)
      ref = ref.to_s.strip.presence
      raise Invalid, "ref #{ref.inspect} is not a git ref or commit" if ref && !ref.match?(REF)
      refs = refs.to_h.transform_values { |value| value.to_s.strip }.compact_blank
      refs.each { |name, value| raise Invalid, "ref #{value.inspect} for #{name} is not a git ref or commit" unless value.match?(REF) }

      port = boolean!(port, "port")
      long_lived = boolean!(long_lived, "longLived") || port
      timeout_minutes = JobConfig.integer!(timeout_minutes, "timeoutMinutes", 1..JobConfig::MAX_TIMEOUT_MINUTES)
      timeout_minutes ||= long_lived ? DEFAULT_LONG_LIVED_TIMEOUT_MINUTES : DEFAULT_TIMEOUT_MINUTES
      {
        "kind" => KIND, "command" => command, "env" => env.presence, "ref" => ref, "refs" => refs.presence, "port" => (true if port),
        "long_lived" => (true if long_lived), "timeout_minutes" => timeout_minutes, "backend" => "process"
      }.compact
    rescue JobConfig::Invalid => error
      raise Invalid, error.message
    end

    # queue_run's ref in a workspace with several repositories: a string is
    # the primary's; an object { repository name => ref } names any of them.
    # Returns [the primary's ref or nil, { other name => ref }]. Raises
    # Invalid naming an unknown repository.
    def split_refs(workspace, ref)
      return [ ref, {} ] unless ref.is_a?(Hash)

      ref = ref.transform_keys(&:to_s)
      unknown = ref.keys - workspace.repository_names
      raise Invalid, "ref names #{unknown.map(&:inspect).join(', ')}, not a repository of workspace #{workspace.name.inspect}" if unknown.any?

      [ ref[workspace.primary_repository_name], ref.except(workspace.primary_repository_name) ]
    end

    def env!(env)
      env = {} if env.nil? || env == ""
      raise Invalid, "env must be an object of names to string values" unless env.is_a?(Hash)
      raise Invalid, "env has at most #{MAX_ENV} variables" if env.size > MAX_ENV

      env.to_h do |name, value|
        name = name.to_s
        raise Invalid, "env name #{name.inspect} is not a valid variable name" unless name.match?(ENV_NAME)
        raise Invalid, "env #{name} is set by Paneyard" if RESERVED_ENV.include?(name)
        raise Invalid, "env #{name} must be a string, number or boolean" unless [ String, Integer, Float, TrueClass, FalseClass ].any? { |type| value.is_a?(type) }

        [ name, value.to_s ]
      end
    end

    def boolean!(value, name)
      return false if value.nil? || value == ""
      return value if value == true || value == false

      raise Invalid, "#{name} must be true or false"
    end

    # --- slots ----------------------------------------------------------------

    def limit
      parsed = Integer(ENV["PANEYARD_MAX_CONCURRENT_COMMANDS"].presence || "", exception: false)
      parsed&.positive? ? parsed : DEFAULT_LIMIT
    end

    # { runner_id => command sessions holding a command slot there }: not
    # long-lived ones, which hold none.
    def in_flight_by_runner
      Run.where(launcher_variant: Run::COMMAND, status: %w[launching running]).reject(&:long_lived_command?)
        .group_by(&:runner_id).transform_values(&:size)
    end

    # The command slots a dispatch pass may fill, per runner.
    def slots
      Slots.new(limit:, occupied: in_flight_by_runner)
    end

    class Slots
      def initialize(limit:, occupied:)
        @limit = limit
        @occupied = occupied.dup
      end

      def free?(run)
        run.long_lived_command? || @occupied.fetch(run.runner_id, 0) < @limit
      end

      def take(run)
        @occupied[run.runner_id] = @occupied.fetch(run.runner_id, 0) + 1 unless run.long_lived_command?
      end
    end

    # --- lifecycle ------------------------------------------------------------

    # StartRunSessionJob's work for a command session: a session row, then
    # the runner checks the commit out and starts the command.
    def start!(run)
      session = run.run_sessions.create!(driver: Run::COMMAND, status: "starting")
      runner = Runner.for(run)
      unless Array(runner.ping["capabilities"]).include?("command_sessions")
        raise Runner::LaunchError, "runner #{run.runner.name} does not run command sessions; update Paneyard there"
      end

      repository_path = WorkspaceCheckout.ensure!(run.workspace, run.runner)
      spec = {
        run_id: run.run_id, label: run.run_id, repository_path:, ref: ref(run), command: run.job_config.fetch("command"),
        env: run.job_config["env"] || {}, port: run.job_config["port"] == true,
        timeout_seconds: run.timeout_minutes * 60
      }
      # Several repositories: each checked out at <checkout>/<name>, the
      # primary first; only then, so a one-repository spec is as it was.
      if run.multi_repository?
        spec[:repositories] = [ { "name" => run.primary_repository_name, "repository_path" => repository_path, "ref" => ref(run) } ] +
          run.repositories.map do |repository|
            name = repository.fetch("name")
            { "name" => name, "repository_path" => WorkspaceCheckout.ensure_repository!(run.workspace, run.runner, name),
              "ref" => refs(run).fetch(name) }
          end
      end
      started = runner.start_command(spec)
      id = started.fetch("id")
      run.update!(source_root: repository_path, target_root: started.fetch("target_root"), base_sha: started.fetch("commit"))
      if run.multi_repository?
        commits = started.fetch("commits")
        run.update!(repositories: run.repositories.map { |repository| repository.merge("base_sha" => commits[repository.fetch("name")]) })
      end
      session.update!(herdr_workspace_id: id, herdr_tab_id: id, herdr_pane_id: id, pid: started.fetch("pid"),
        port: started["port"], status: "running", agent_status: "running", started_at: Time.current, last_seen_at: Time.current)
      session
    rescue StandardError => error
      session&.update!(status: "failed", outcome: "failed", result: error.message, ended_at: Time.current)
      raise
    end

    # What it checks out: the caller's ref, else the run's base branch.
    def ref(run)
      run.job_config["ref"].presence || run.base_branch
    end

    # A multi-repository command session's other repositories' refs: the one
    # the caller named, else that repository's base branch.
    def refs(run)
      run.repositories.to_h do |repository|
        [ repository.fetch("name"), run.job_config.dig("refs", repository.fetch("name")).presence || repository.fetch("base_branch") ]
      end
    end

    # The reconciler's look (RunSessionRunner.refresh! hands command
    # sessions here): ends a session whose command has ended, and stops one
    # its supervisor failed to end at its timeout. Returns the session; the
    # caller completes the run (RunCompletion) when it ended.
    def refresh!(session)
      return session if session.ended? || session.status == "starting"

      state = Runner.for(session.run).command_state(session.herdr_pane_id)
      return end!(session, state, result: "Its session directory is gone from the runner.") if state.nil?
      return end!(session, state) unless state["running"]

      if overdue?(session)
        stopped = Runner.for(session.run).close_workspace(session.herdr_pane_id)
        return end!(session, Runner.for(session.run).command_state(session.herdr_pane_id), reason: "timeout", stopped:)
      end
      session.update!(agent_status: "running", last_seen_at: Time.current)
      session
    end

    # get_run's look at a live command session: refresh! and, if it ended,
    # complete the run as the reconciler would.
    def refresh_and_complete!(run)
      session = run.live_session
      return unless session

      refresh!(session)
      RunCompletion.call(run:, outcome: session.outcome || "failed", summary: session.result) if session.ended? && run.reload.active?
    rescue Runner::Error => error
      Rails.logger.warn("[CommandSession] could not look at #{run.run_id}: #{error.message}")
    end

    def overdue?(session)
      session.started_at && session.started_at < (session.run.timeout_minutes.minutes + TIMEOUT_GRACE).ago
    end

    # cancel_run and close_session on a live command session: stops its
    # process group, records how it ended, and the run is stopped.
    def stop!(run, reason:)
      session = run.live_session
      raise ArgumentError, "Run #{run.run_id} has no live command session" unless session

      stopped = Runner.for(run).close_workspace(session.herdr_pane_id) if session.herdr_pane_id.present?
      state = session.herdr_pane_id.present? ? Runner.for(run).command_state(session.herdr_pane_id) : nil
      end!(session, state, reason: "stopped", stopped:)
      run.with_lock { run.update!(status: "stopped", stopped_at: Time.current, stop_reason: reason) if run.active? }
      RunDispatchJob.perform_later
      run
    end

    # Records how it ended: exit status, outcome (done only for exit 0 of a
    # command that was neither stopped nor timed out), a one-line result and
    # its log's tail as last_screen. The id stays, so its log and out files
    # remain readable through get_run.
    def end!(session, state, reason: nil, result: nil, stopped: nil)
      exit = state&.fetch("exit", nil) || {}
      reason ||= exit["reason"] || "lost"
      status = exit["status"]
      outcome = reason == "exited" && status == 0 ? "done" : "failed"
      # Its checkout and scratch folder go, and whatever it left running is
      # stopped (again, after a stop: it is idempotent), and said.
      if session.herdr_pane_id.present?
        stopped = Array(stopped) + Array(Runner.for(session.run).close_workspace(session.herdr_pane_id))
      end
      session.update!(status: outcome, outcome:, exit_status: status, ended_at: Time.current, agent_status: "ended",
        last_screen: state&.fetch("log_tail", nil).presence || session.last_screen,
        result: RunSessionRunner.with_leftovers(result || describe(reason, status, exit["signal"], session.run), stopped))
      session
    rescue Runner::Error => error
      session.update!(status: "failed", outcome: "failed", ended_at: Time.current, agent_status: "ended",
        result: "#{describe(reason, status, nil, session.run)} (#{error.message})")
      session
    end

    def describe(reason, status, signal, run)
      case reason
      when "exited" then "The command exited with status #{status}#{" (#{signal})" if signal}."
      when "timeout" then "The command was ended at its timeout (#{run.timeout_minutes} minutes)#{", status #{status}" if status}."
      when "stopped" then "The command was stopped#{", status #{status}" if status}."
      else "The command's process ended without recording an exit status."
      end
    end

    # get_run's `command`: what it runs and how it stands, with its log's
    # tail and its out files, read on its runner while they are there.
    def presented(run)
      session = run.latest_session
      state = begin
        session&.herdr_pane_id.present? ? Runner.for(run).command_state(session.herdr_pane_id) : nil
      rescue Runner::Error
        nil
      end
      {
        command: run.job_config["command"], ref: ref(run), commit: run.base_sha,
        # Several repositories: each one's ref and the commit it ran at.
        repositories: (if run.multi_repository?
                         [ { name: run.primary_repository_name, ref: ref(run), commit: run.base_sha } ] +
                           run.repositories.map { |repository| { name: repository["name"], ref: refs(run)[repository["name"]], commit: repository["base_sha"] } }
                       end),
        env: run.job_config["env"]&.keys, port: session&.port, long_lived: run.long_lived_command?,
        timeout_minutes: run.timeout_minutes,
        state: if session.nil? then run.status == "queued" ? "queued" : "ended"
               elsif session.live? then session.status == "starting" ? "starting" : "up"
               else "ended"
               end,
        exit_status: session&.exit_status,
        log_tail: state&.fetch("log_tail", nil) || session&.last_screen,
        log_bytes: state&.fetch("log_bytes", nil),
        out_dir: state&.fetch("out_dir", nil),
        out_files: state&.fetch("out_files", nil)
      }.compact
    end

    # get_run's outFile: one out file's content, from the run's newest
    # session.
    def out_file(run, path)
      session = run.latest_session
      raise ArgumentError, "Run #{run.run_id} has not started, so it has no out files" if session&.herdr_pane_id.blank?

      Runner.for(run).read_command_file(session.herdr_pane_id, path:)
    rescue Runner::Error => error
      raise ArgumentError, error.message
    end
  end
end
