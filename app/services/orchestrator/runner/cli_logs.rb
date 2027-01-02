module Orchestrator
  module Runner
    # Finds the CLI's own session log of a herdr-backed session, which is the
    # one structured record such a session has (the pane shows only a
    # screen), and reads it as SessionEvents:
    #
    #   cli_log           the log the CLI is writing (claude's
    #                     <config>/projects/<cwd>/<id>.jsonl, codex's
    #                     rollout file whose first line names the cwd), read
    #                     in place while the session runs
    #   saved_transcript  the copy Transcripts.save kept beside the run's
    #                     runtime files when the session ended
    #                     (run_sessions.transcript_paths), used once it is over
    #
    # Where a run kept several conversations the log whose file name carries
    # the session's CLI session id is read, else the most recently written
    # one. Nothing is stored and nothing is guessed from the pane: a driver
    # with no log file (opencode keeps a database), or no file found, answers
    # no events, with the reason.
    module CliLogs
      module_function

      def events(runtime_root:, run_id:, driver:, cwd:, cli_session_id:, since:, live:, from:)
        found = locate(runtime_root:, run_id:, driver:, cwd:, cli_session_id:, since:, live:)
        unless found[:path]
          return { "schema" => SessionEvents::SCHEMA, "from" => 0, "next" => 0, "events" => [], "agent_status" => nil,
                   "exited" => nil, "source" => nil, "reason" => found[:reason] }
        end

        { "schema" => SessionEvents::SCHEMA, **SessionEvents.read([ found[:path] ], from:, launches: false),
          "agent_status" => nil, "exited" => nil, "source" => found[:source] }
      end

      def locate(runtime_root:, run_id:, driver:, cwd:, cli_session_id:, since:, live:)
        driver = driver.to_s
        return { reason: "#{driver.presence || 'this'} driver has no session log file to read" } unless %w[claude codex].include?(driver)

        saved = [ "saved_transcript", -> { saved(runtime_root, run_id, driver) } ]
        live_log = [ "cli_log", -> { live_log(driver, cwd, since) } ]
        sources = live ? [ live_log ] : [ saved, live_log ]
        sources.each do |source, paths|
          path = pick(paths.call, cli_session_id) or next
          Sandbox.guard_path!(path, "read a CLI session log of")
          return { path:, source: }
        end
        { reason: live ? "the #{driver} CLI has no session log for this worktree yet" : "no #{driver} session log was kept for this run and none is left in the CLI's own directory" }
      rescue Sandbox::Violation, Runner::Error => error
        { reason: error.message }
      end

      def saved(runtime_root, run_id, driver)
        return [] if run_id.blank?

        Dir.glob(File.join(Transcripts.dir(runtime_root, run_id), driver, "*.jsonl"))
      end

      def live_log(driver, cwd, since)
        return [] if cwd.blank?

        Sandbox.guard_path!(cwd, "read the CLI session log of")
        if driver == "claude"
          Transcripts.claude_project_dirs(cwd).flat_map { |dir| Dir.glob(File.join(dir, "*.jsonl")) }
        else
          cwds = [ cwd.to_s, (File.realpath(cwd.to_s) if File.exist?(cwd.to_s)) ].compact
          Transcripts.codex_rollouts(since).select { |path| cwds.include?(Transcripts.codex_cwd(path)) }
        end
      end

      def pick(paths, cli_session_id)
        paths = paths.select { |path| File.file?(path) }
        named = cli_session_id.present? ? paths.select { |path| File.basename(path).include?(cli_session_id) } : []
        (named.presence || paths).max_by { |path| File.mtime(path) }
      end
    end
  end
end
