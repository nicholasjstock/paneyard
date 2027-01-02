module Orchestrator
  # Rails-owned lifecycle for a run's one interactive session: start it in a
  # herdr pane with the task in hand, steer it, observe it, end it.
  #
  # Everything about the pty and the process belongs to herdr, on the runner's
  # machine, and this module reaches it only through the run's runner
  # (Orchestrator::Runner). What Rails owns is the bookkeeping -- which pane,
  # which pid, which CLI session id -- and the two things herdr cannot infer:
  # that a run is finished, and that its concurrency slot is free.
  #
  # Accepted trade-off, unchanged from the original interactive-mode work: a
  # real interactive TUI's output is human-rendered, not structured JSON, so
  # there is no cost/usage/token accounting for a herdr session. That was only
  # ever recoverable from `--print --output-format stream-json`, which is
  # exactly the mode the herdr backend abandons in order to let an operator
  # watch the real thing. Do not treat missing cost data there as a bug. (The
  # one thing that IS recoverable is the CLI's own session id, which herdr
  # reports via agent.get's agent_session -- see #refresh!.) The process
  # backend (docs/process-backend.md) runs that stream-json mode, and its
  # runner reports usage with the agent state, which #refresh! records.
  module RunSessionRunner
    module_function

    class Error < StandardError; end

    # How much of the agent pane is kept as the session's last_screen,
    # whenever Paneyard kills its CLI or closes it (keep_last_screen!): once
    # the pane is gone, it is the only record of what the agent was showing.
    LAST_SCREEN_LINES = 300
    LAST_SCREEN_MAX_CHARS = 30_000
    # How much of that a failed launch also puts in the session result. The
    # tail is what matters (the shell's last error, the CLI's exit message).
    LAUNCH_SCREEN_LINES = 80
    LAUNCH_SCREEN_MAX_CHARS = 8_000
    # start! owns a "starting" session: see refresh!. Well beyond the longest
    # start! can take (shell settling, launch retries, readiness, pid poll), so
    # past this the worker that was starting it must have died.
    STARTING_GRACE = 10.minutes

    # Provisions the run's worktree, which herdr opens as the session's
    # workspace, builds the layout in it and launches the agent.
    #
    # `reopening` is the run's previous session when the operator reopened a
    # closed run (SessionReopen): the new session resumes that one's CLI
    # conversation where it can, and otherwise starts fresh with a prompt that
    # says what it is picking up.
    def start!(run, reopening: nil)
      previous_root = run.target_root
      capability_token, digest = RunSession.issue_capability
      session = run.run_sessions.create!(
        driver: run.launcher_variant, model: run.model.presence || DefaultModels.for(run.launcher_variant),
        status: "starting", capability_token_digest: digest, herdr_session: (herdr_session_name(run) if run.headless?)
      )

      begin
        runner = runner_for(session)
        require_headless_support!(runner, run) if run.headless?
        require_process_support!(runner, run) if run.process_backend?
        require_brief_support!(runner, run) if run.brief_files.present?
        # herdr makes the worktree and its workspace in one call; both are
        # recorded before anything else, so a launch that fails -- or a worker
        # that dies mid-launch -- still leaves a pane to read, a workspace to
        # close, and a worktree the janitor knows belongs to this run.
        GitWorktree.provision!(run, session:)
        # Written before anything can read them, and named in the prompt.
        brief_dir = runner.write_brief_files(run_id: run.run_id, files: run.brief_files) if run.brief_files.present?
        plan = reopening ? SessionReopen.launch_plan(run, previous: reopening, previous_root:, brief_dir:) : {}
        resume = plan[:resume]
        spec = session_spec(run:, session:, capability_token:, resume_session_id: resume&.fetch(:session_id),
          prompt: resume&.fetch(:prompt) || plan[:prompt], brief_dir:)

        # The workspace's layout: the agent pane plus whatever tabs and splits
        # the workspace is configured with (none, by default). Only the agent
        # pane is recorded.
        opened = runner.open_session(spec)
        session.update!(
          herdr_workspace_id: opened.fetch("workspace_id"),
          herdr_tab_id: opened.fetch("tab_id"),
          herdr_pane_id: opened.fetch("pane_id"),
          mcp_config_path: opened.fetch("mcp_config_path"), prompt_path: opened.fetch("prompt_path")
        )

        launched = launch_agent!(runner, session, spec, fresh_prompt: resume && plan.fetch(:prompt))
        # A quick agent can call report_idle before launch_agent returns; its
        # report (session done/blocked/failed) must not be overwritten here.
        session.with_lock do
          session.update!(pid: launched.fetch("pid"), lost_prompts: launched.fetch("lost_prompts"),
            started_at: Time.current, last_seen_at: Time.current,
            # The process backend knows it by now (Runner::Process.launch).
            **(launched["cli_session_id"].present? ? { cli_session_id: launched["cli_session_id"] } : {}),
            **(session.status == "starting" ? { status: "running" } : {}))
        end
        session
      rescue StandardError => error
        # Closing the workspace destroys the only evidence of why the agent
        # did not start (a shell error, the CLI's own exit message), so read
        # the pane first.
        screen = keep_last_screen!(session)
        close_herdr_workspace(session)
        stopped = stop_leftovers!(session)
        keep_transcripts!(session)
        session.update!(
          status: "failed", outcome: "failed",
          result: with_leftovers(launch_failure_result(error, session, launch_failure_screen(screen)), stopped),
          ended_at: Time.current,
          **(error.respond_to?(:lost_prompts) ? { lost_prompts: error.lost_prompts } : {})
        )
        raise
      end
    end

    # A headless run's named herdr session: the shared one its caller named
    # (queue_run's herdrSession), else its own, short, since herdr's socket
    # path under it has to fit a Unix socket's ~108 bytes (HerdrSessions).
    def herdr_session_name(run)
      return run.shared_herdr_session if run.shared_herdr_session

      "#{JobConfig::RUN_HERDR_SESSION_PREFIX}#{run.run_id.delete_prefix('run-').downcase.gsub(/[^a-z0-9-]/, '-')}".first(40)
    end

    # A remote runner running older code would not know what to do with a
    # herdr_session: say so instead of failing somewhere obscure.
    # A shared session needs a runner that closes only the run's own
    # workspace in it, where an older one would stop the whole session.
    def require_headless_support!(runner, run)
      capabilities = Array(runner.ping["capabilities"])
      unless capabilities.include?("herdr_sessions")
        raise Runner::LaunchError, "runner #{run.runner.name} does not support headless runs (named herdr sessions); " \
          "update Paneyard there, or queue the run in interactive mode"
      end
      return if run.shared_herdr_session.nil? || capabilities.include?("shared_herdr_sessions")

      raise Runner::LaunchError, "runner #{run.runner.name} does not support shared herdr sessions " \
        "(herdrSession #{run.shared_herdr_session}); update Paneyard there, or queue the run without herdrSession"
    end

    def require_brief_support!(runner, run)
      return if Array(runner.ping["capabilities"]).include?("brief_files")

      raise Runner::LaunchError, "runner #{run.runner.name} does not support brief files (queue_run's files); " \
        "update Paneyard there"
    end

    def require_process_support!(runner, run)
      return if Array(runner.ping["capabilities"]).include?("process_backend")

      raise Runner::LaunchError, "runner #{run.runner.name} does not support the process backend; update Paneyard there, " \
        "or queue the run with backend herdr"
    end

    # A resumed CLI that cannot find its conversation exits at once -- both
    # confirmed live: claude's `--resume <id>` and codex's `resume <id>` print
    # that there is no such session and quit -- which the launch reports as an
    # error. The session is not lost for that: the same pane is back at its
    # shell, so start a fresh conversation there instead, with the prompt that
    # says what it picks up. Any runner error counts, since how a CLI's exit
    # surfaces depends on how far the launch got; only herdr not answering at
    # all does not, as a second launch could not get further.
    def launch_agent!(runner, session, spec, fresh_prompt: nil)
      runner.launch_agent(spec, pane_id: session.herdr_pane_id, mcp_config_path: session.mcp_config_path)
    rescue Runner::Unreachable
      raise
    rescue Runner::Error => error
      raise unless spec[:resume_session_id] && fresh_prompt

      Rails.logger.warn("[RunSessionRunner] run #{spec.fetch(:run_id)}: could not resume conversation " \
                        "#{spec[:resume_session_id]} (#{error.message}); starting a fresh one")
      runner.launch_agent(spec.merge(resume_session_id: nil, prompt: fresh_prompt),
        pane_id: session.herdr_pane_id, mcp_config_path: session.mcp_config_path)
    end

    # Everything the runner needs to open this session, as plain data (see
    # Runner::Local): the herdr workspace provisioning opened, and the model,
    # MCP endpoint, prompt and layout resolved here. No environment: the
    # session's identity is its capability, which the runner puts in the
    # CLI's own config (Runner::SessionArgs).
    def session_spec(run:, session:, capability_token:, resume_session_id: nil, prompt: nil, brief_dir: nil)
      {
        run_id: run.run_id,
        label: run.worktree_name.presence || run.run_id,
        driver: run.launcher_variant,
        model: session.model,
        cwd: run.job_root,
        capability_token:,
        resume_session_id:,
        prompt: prompt || RunPrompt.compose(run:, session_driver: run.launcher_variant, brief_dir:),
        mcp_url: mcp_url(run.runner),
        layout: WorkspaceLayout.for(run.workspace),
        herdr_workspace_id: session.herdr_workspace_id,
        herdr_tab_id: session.herdr_tab_id,
        herdr_pane_id: session.herdr_pane_id,
        # A headless run's named herdr session (Runner::HerdrSessions); absent
        # otherwise, so an interactive spec is what it always was.
        **(session.herdr_session.present? ? { herdr_session: session.herdr_session } : {}),
        # Likewise the process backend (Runner::Process), only when chosen.
        **(run.process_backend? ? { backend: run.backend } : {}),
        # And a job with brief files: their folder, for PANEYARD_BRIEF_DIR.
        **(brief_dir ? { brief_dir: } : {}),
        # What extra MCP servers it gets, and the key they are told (Runner::ExtraMcpServers).
        **(run.extra_mcp_server_names ? { extra_mcp_servers: run.extra_mcp_server_names } : {}),
        **(run.client_key.present? ? { client_key: run.client_key } : {})
      }
    end

    # This orchestrator's /mcp endpoint, as a session on `runner`'s machine
    # (a RegisteredRunner; nil is the local one) reaches it. A local session
    # is on this machine, so PANEYARD_RAILS_URL (else loopback). A remote one
    # is not: it gets the URL that runner registered with, this orchestrator's
    # tailnet name as that machine sees it, so report_idle and job_finished go
    # straight here and never through its runner.
    def mcp_url(runner = nil)
      base = runner&.remote? && runner.orchestrator_url.presence
      base ||= ENV.fetch("PANEYARD_RAILS_URL", "http://127.0.0.1:#{ENV.fetch('PORT', 3000)}")
      "#{base.delete_suffix('/')}/mcp"
    end

    # Reads the agent pane and keeps it as the session's last_screen, before
    # anything kills the CLI or closes the pane: run-20261012-174300-3933's
    # agent never started on its task, and closing its session left nothing
    # to say what claude had been showing. Returns the screen, or nil. Best
    # effort by design: nothing here may stop a session from ending.
    def keep_last_screen!(session)
      text = snapshot(session, lines: LAST_SCREEN_LINES, source: "recent_unwrapped")
      return nil if text.blank?

      text = clip_screen(text.rstrip, LAST_SCREEN_MAX_CHARS)
      session.update!(last_screen: text)
      text
    rescue StandardError => error
      Rails.logger.warn("[RunSessionRunner] could not keep the last screen of #{session.herdr_pane_id}: #{error.message}")
      nil
    end

    # Reads a process-backend session's cost and tokens one last time, once
    # its CLI is stopped and its stream is final. refresh! records usage only
    # when the reconciler (every 30 s) or a message looks at the session, so
    # without this a job that ends itself between two looks keeps the usage of
    # the last look: nothing at all for a short job, and never its last turns.
    # A herdr session reports none, and is not asked. Best effort, like
    # keep_last_screen!.
    def keep_usage!(session)
      return unless session.run.process_backend? && !session.pane_gone?

      usage = runner_for(session).agent_state(session.herdr_pane_id)&.fetch("usage", nil)
      session.update!(usage:) if usage.present?
    rescue StandardError => error
      Rails.logger.warn("[RunSessionRunner] could not keep the usage of #{session.herdr_pane_id}: #{error.message}")
    end

    # Has the runner copy the CLI's own conversation transcripts from this
    # session's worktree (Runner::Transcripts) once the CLI is stopped, so
    # they are final, and records the copies. Every ending goes through here:
    # the CLI keeps its originals only until it prunes them, and finding none
    # at all -- as for run-20261012-174300-3933, whose claude never began a
    # conversation -- is worth knowing too. Best effort, like
    # keep_last_screen!.
    def keep_transcripts!(session)
      cwd = session.run.job_root
      return if cwd.blank?

      paths = runner_for(session).save_transcripts(
        run_id: session.run.run_id, driver: session.driver, cwd:, since: session.created_at.iso8601
      )
      Rails.logger.info("[RunSessionRunner] run #{session.run.run_id}: #{session.driver} kept no transcript in #{cwd}") if paths.empty?
      session.update!(transcript_paths: paths)
    rescue StandardError => error
      Rails.logger.warn("[RunSessionRunner] could not keep the transcripts of run #{session.run.run_id}: #{error.message}")
    end

    def launch_failure_screen(screen)
      return nil if screen.nil?

      clip_screen(screen.lines.last(LAUNCH_SCREEN_LINES).join.rstrip, LAUNCH_SCREEN_MAX_CHARS)
    end

    def clip_screen(text, max_chars)
      text.length > max_chars ? "[...]\n#{text[-max_chars..]}" : text
    end

    def launch_failure_result(error, session, screen)
      return error.message if screen.nil?

      # claude's folder-trust gate defaults to "No, exit", so an untrusted
      # repo looks like a CLI that quit on its own. Say what it was.
      hint = "\n\nclaude stopped at its folder-trust prompt although Paneyard marks each worktree as trusted: " \
             "check that CLAUDE_CONFIG_DIR is the same for Paneyard and for " \
             "your login shell, and the log for a warning about it." if screen.match?(/trust this folder/i)
      "#{error.message}#{hint}\n\n--- Last screen of agent pane #{session.herdr_pane_id} ---\n#{screen}"
    end

    # Submits text as the agent's own live input. This is the operator's
    # steering wheel (the Herdr pane and remote-control adapters) and the inbound path for a
    # pull-request comment -- it is what replaced the whole blocking-question
    # protocol, because there is now always a live session to say it to.
    def prompt!(session, text)
      raise Error, "session #{session.id} is not live" unless session.live?
      raise Error, "session #{session.id} has no pane" if session.pane_gone?
      raise Error, "run #{session.run.run_id} is a command session, which takes no input" if session.run.command?

      runner_for(session).send_prompt(session.herdr_pane_id, text)
      session.update!(status: "running", last_seen_at: Time.current)
      session
    end

    # Polls herdr for what it knows about the pane. Returns the session.
    #
    # Two things are recorded: agent_status (herdr's own
    # idle/working/blocked/done enum, which operator clients render) and the
    # CLI's own session id, which is the only way to get a --resume id for an
    # interactive session -- there is no structured log to parse one out of.
    #
    # A session start! is still launching is left alone. Before agent.start
    # herdr has no agent in the pane, so agent.get answers "not found" -- which
    # used to mark the session lost, complete the run, and let
    # RunSessionReconcileJob remove its still-clean worktree, all while start!
    # was about to launch the CLI into that now-deleted directory (it exits
    # at once; herdr never sees it start). start!'s own rescue already fails
    # a launch that goes wrong.
    #
    # A session the operator took over (take_over!) is theirs: its process
    # was stopped on purpose, so it is left alone until they close it.
    def refresh!(session)
      return session if session.ended?
      # No agent, no pane: its runner says whether its command still runs.
      return CommandSession.refresh!(session) if session.run.command?
      return session if session.taken_over?
      return session if session.status == "starting" && session.created_at > STARTING_GRACE.ago
      return mark_pane_lost!(session) if session.pane_gone?
      return time_out!(session) if timed_out?(session)

      # Raises Runner::Unreachable if herdr never answered at all -- a socket
      # blip or a restart, not confirmation the pane is gone -- so that
      # RunSessionReconcileJob's own rescue leaves every live session alone and
      # retries next minute, instead of this session's real "done"/"blocked"
      # report (already recorded by RunIdleReport) getting overwritten with a
      # false "failed".
      agent = runner_for(session).agent_state(session.herdr_pane_id)
      return mark_pane_lost!(session) if agent.nil?

      previous_status = session.agent_status
      attributes = { agent_status: agent["agent_status"], last_seen_at: Time.current }
      cli_session_id = agent["cli_session_id"]
      attributes[:cli_session_id] = cli_session_id if cli_session_id.present?
      # Cost and tokens, which only a process-backend session reports.
      attributes[:usage] = agent["usage"] if agent["usage"].present?
      session.update!(**attributes)
      notify_blocked(session) if session.headless? && agent["agent_status"] == "blocked" && previous_status != "blocked"
      report_denied_stop!(session) if session.run.process_backend? && agent["agent_status"] == "idle"

      # The pane is alive but the process behind it is gone: the operator
      # quit the CLI, or it crashed. Either way the run is over and its slot
      # must be released -- no further report can arrive.
      mark_process_lost!(session) unless process_alive?(session)
      session
    end

    # A denied permission question is only a note (PermissionPromptTool). The
    # run is reported blocked when the session then stops without finishing:
    # its turn is over (idle) and nothing was reported since the newest denial.
    # The report carries the denied questions since the last report, so the
    # operator sees what to answer; their answer (send_session_message, attach,
    # takeover) arrives as before. A session that went on and reported done or
    # failed has a later checkpoint and is left alone.
    def report_denied_stop!(session)
      denied = session.denied_permissions
      return if denied.empty?

      last_report = session.run.checkpoints.where(run_session: session).maximum(:created_at)
      pending = denied.select { |entry| last_report.nil? || Time.zone.parse(entry["at"]) > last_report }
      return if pending.empty?

      questions = pending.map { |entry| "`#{entry['tool_name']}`\n\n```json\n#{entry['input']}\n```" }.join("\n\n")
      summary = "**Permission needed:** the agent stopped without finishing after #{pending.size == 1 ? 'this request was' : 'these requests were'} denied for now:\n\n#{questions}\n\n" \
        "Answer with send_session_message or from `paneyard attach #{session.run.run_id}` (allow it, or say what to do instead), " \
        "or take the session over with `paneyard takeover #{session.run.run_id}`."
      RunIdleReport.call(run: session.run, session:, outcome: "blocked", summary:)
    end

    # The caller's timeoutMinutes (JobConfig; headless runs get a default):
    # a session still holding its slot that long is ended. Not one already
    # finishing itself through job_finished.
    def timed_out?(session)
      minutes = session.run.timeout_minutes
      minutes && session.started_at && session.finalization_requested_at.nil? && session.started_at < minutes.minutes.ago
    end

    def time_out!(session)
      minutes = session.run.timeout_minutes
      summary = "Paneyard ended this session: it was still holding its slot #{minutes} minutes after it started " \
        "(timeoutMinutes #{minutes}). Its worktree and branch are kept by the usual rules; reopen the run to carry on."
      session.run.checkpoints.create!(run_session: session, outcome: "failed", summary:)
      finish!(session, outcome: "failed", result: summary)
    end

    def snapshot(session, lines: 60, source: "recent")
      return nil if session.pane_gone?

      runner_for(session).snapshot(session.herdr_pane_id, lines:, source:)
    end

    # A process-backend session's transcript from position `from` on
    # (Runner::Process.transcript), read on the run's runner, live or ended:
    # its session directory outlives it, and the id it names is kept in
    # herdr_workspace_id when the pane id is cleared.
    def transcript(session, from:)
      id = session_id(session) or return nil

      ended_answer(session, runner_for(session).transcript(id, from:))
    end

    # The session's structured events from position `from` on
    # (Runner::SessionEvents, docs/session-events.md), live or ended. The
    # runner answers from what is on its disk; what only the orchestrator
    # knows (a herdr session's agent status and whether it is over) is added.
    def events(session, from:)
      run = session.run
      answer = runner_for(session).events(
        session_id(session), from:, run_id: run.run_id, driver: session.driver, cwd: run.target_root,
        cli_session_id: session.cli_session_id, since: (session.started_at || session.created_at)&.utc&.iso8601, live: session.live?
      )
      return nil unless answer

      answer["agent_status"] ||= session.agent_status
      answer["exited"] = session.ended? if answer["exited"].nil?
      ended_answer(session, answer)
    end

    # A session that was closed is over, whether or not its stream got to say
    # so (closing kills the process mid-turn): exited, and nothing working.
    def ended_answer(session, answer)
      return answer unless answer && session.ended?

      answer.merge("exited" => true, "agent_status" => "idle")
    end

    def session_id(session)
      session.herdr_pane_id.presence || session.herdr_workspace_id.presence
    end

    # Ends the session for real. An interactive CLI never exits on its own
    # once a turn is over -- confirmed live that the same process group stays
    # foreground indefinitely after the model finishes responding -- so
    # "finished" only becomes "process gone" because something calls this.
    # Without it a run would hold its concurrency slot forever.
    #
    # close_workspace: false leaves the herdr workspace open for the caller,
    # which is how SessionClose removes a worktree herdr's way (worktree.remove
    # needs it open, and closes it) without herdr having to reopen it.
    def finish!(session, outcome:, result: nil, close_workspace: true)
      keep_last_screen!(session)
      kill_process(session)
      keep_usage!(session)
      close_herdr_workspace(session) if close_workspace
      # Before the worktree is released: a server left writing in it would
      # keep it.
      stopped = stop_leftovers!(session)
      keep_transcripts!(session)
      # ended_at is what actually frees the slot; status is only descriptive,
      # and must not be left at a live-looking value like "blocked" (which
      # means "waiting at a question", not "gave up and handed the run back").
      session.update!(
        status: outcome == "done" ? "done" : "failed",
        outcome:, result: with_leftovers(result, stopped), ended_at: Time.current, herdr_pane_id: nil
      )
      notify(session, outcome:)
      session
    end

    def kill_process(session)
      return if session.pid.blank? || session.pid.to_i <= 0

      runner_for(session).terminate(session.pid)
    end

    # Once its CLI is stopped, has the runner stop whatever the job left
    # running (Runner::Leftovers: a server, a background test run, started
    # from the agent's shell outside its CLI's process group). Returns what
    # it stopped, for the session's result to say. Best effort, like
    # keep_last_screen!: a runner too old to know the call stops nothing.
    def stop_leftovers!(session)
      run = session.run
      Array(runner_for(session).stop_leftovers(run_id: run.run_id, paths: [ run.job_root ].compact_blank, pid: session.pid))
    rescue StandardError => error
      Rails.logger.warn("[RunSessionRunner] could not stop what run #{session.run.run_id} left running: #{error.message}")
      []
    end

    # `result` with a line saying what Paneyard stopped, if anything.
    def with_leftovers(result, stopped)
      return result if stopped.blank?

      listed = stopped.map { |process| "`#{process['command'].to_s.truncate(80)}` (pid #{process['pid']})" }.join(", ")
      [ result.presence, "Paneyard stopped what the job left running: #{listed}." ].compact.join("\n\n")
    end

    def process_alive?(session)
      return true if session.pid.blank? || session.pid.to_i <= 0

      runner_for(session).process_alive?(session.pid)
    end

    def close_herdr_workspace(session)
      runner_for(session).close_workspace(session.herdr_workspace_id, **workspace_owner(session)) if session.herdr_workspace_id.present?
    end

    # What the runner needs to close a session's herdr workspace safely: in a
    # shared named session, the run's worktree, so that an id the session
    # kept is closed only while it is still that worktree's workspace and
    # never another job's (Runner::Local#close_workspace!).
    def workspace_owner(session)
      session.shared_herdr_session? ? { path: session.run.target_root } : {}
    end

    # The agent pane is gone, but the rest of its herdr workspace may not be:
    # the operator can close just the agent's pane or tab, leaving a layout's
    # log tail or dev server running -- inside a worktree WorktreeJanitor is
    # about to reclaim. The session is over either way, so close the lot.
    def mark_pane_lost!(session)
      outcome = last_reported_outcome(session)
      session.update!(
        status: outcome == "done" ? "done" : "failed", outcome:, herdr_pane_id: nil, ended_at: Time.current,
        result: session.result.presence || "The herdr pane for this session no longer exists."
      )
      kill_process(session)
      close_herdr_workspace(session)
      stopped = stop_leftovers!(session)
      session.update!(result: with_leftovers(session.result, stopped)) if stopped.any?
      keep_transcripts!(session)
      session
    end

    def mark_process_lost!(session)
      finish!(
        session, outcome: last_reported_outcome(session),
        result: session.result.presence || "The session's CLI process exited without reporting a result."
      )
    end

    # A pane or process disappearing does not undo a report the session
    # already made -- a session that reported "done" (work committed, pushed,
    # maybe merged) and then lost its pane before the operator closed it is
    # not a failed run, whatever killed the pane. The session's own last
    # checkpoint is its most recent word on how the run actually stands, so
    # trust that over guessing "failed". Only a session that never reported
    # anything falls back to "failed".
    def last_reported_outcome(session)
      session.checkpoints.last&.outcome || "failed"
    end

    def notify(session, outcome:)
      RunNotification.deliver(
        session,
        runner: runner_for(session),
        title: "Run #{session.run.run_id} #{outcome}",
        body: session.run.task.to_s.truncate(140),
        outcome:
      )
    end

    # Nobody watches a headless session, so one that stops at a question or
    # approval prompt (herdr's agent status "blocked") would wait unseen:
    # tell the operator's own herdr, once each time it becomes blocked.
    # Best effort, like every notification.
    def notify_blocked(session)
      runner_for(session).notify(
        title: "Run #{session.run.run_id} is waiting for you",
        body: "Headless: herdr session attach #{session.herdr_session}. #{session.run.task.to_s.truncate(100)}",
        sound: "request"
      )
    rescue StandardError => error
      Rails.logger.warn("[RunSessionRunner] could not notify that #{session.run.run_id} is blocked: #{error.message}")
    end

    # `paneyard takeover`: the operator takes a live process-backend session
    # over in their own terminal. The runner stops its process and answers
    # with the command that resumes its conversation interactively; the
    # session stays open (slot, capability, worktree) and is marked taken
    # over, so refresh! no longer treats the stopped process as lost. The
    # operator closes it when they are done, as any session. A herdr
    # session's runner refuses (it is attached with herdr).
    def take_over!(session)
      raise Error, "session #{session.id} is not live" unless session.live?
      raise Error, "session #{session.id} has no process session" if session.pane_gone?

      keep_last_screen!(session)
      taken = runner_for(session).take_over_session(session.herdr_pane_id)
      keep_usage!(session)
      session.update!(taken_over_at: Time.current, agent_status: "idle", cli_session_id: taken["cli_session_id"], last_seen_at: Time.current)
      taken
    end

    def runner_for(session)
      Runner.for(session.run)
    end
  end
end
