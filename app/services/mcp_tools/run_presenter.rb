module McpTools
  # Shared shape for how a run is described to MCP callers. One place, so
  # `list_runs` and `get_run` can never drift into disagreeing about what a
  # run's state is.
  module RunPresenter
    module_function

    # `parents` is parent_run_ids(runs) for a list, so a page of runs costs
    # one lookup rather than one per run.
    def summary(run, parents: nil)
      session = run.latest_session
      parents ||= parent_run_ids([ run ])
      {
        run_id: run.run_id,
        # "command" for a command session (queue_run's kind command): no
        # agent, no branch; absent for an agent job.
        kind: (Orchestrator::CommandSession::KIND if run.command?),
        status: run.status,
        task: run.task.to_s.squish.truncate(160),
        driver: run.launcher_variant,
        # Blank: the driver's default when the session starts.
        model: run.model.presence,
        # The machine it runs on (list_runners).
        runner: run.runner&.name,
        branch: run.branch_name,
        # What it started from, and merges back into.
        base_branch: run.base_branch,
        # The run this one follows up: the one whose branch it started from.
        parent_run_id: parents[run.id],
        # queue_run's `after`, and, until the run first launches, whether
        # their work is merged into base_branch yet: "waiting" or "blocked"
        # keeps it queued, with the reason.
        after: run.dependency_run_ids.presence,
        dependencies: Orchestrator::RunDependencies.status(run),
        # interactive, or headless in a named herdr session (session.attach).
        mode: run.execution_mode,
        # operator_review, or local_handoff: the session ends itself.
        finish_policy: run.finish_policy,
        # herdr, or process: a headless CLI process without herdr
        # (docs/process-backend.md).
        backend: run.backend,
        # The caller's own name for the job (queue_run's clientKey), if it gave one.
        client_key: run.client_key,
        session: session && session_summary(session, run:),
        started_at: run.started_at&.iso8601,
        stopped_at: run.stopped_at&.iso8601,
        # Why it stopped when no session reported it (cancel_run).
        stop_reason: run.stop_reason
      }.compact
    end

    def detail(run)
      reopen_problem = Orchestrator::SessionReopen.problem(run) if run.session_over?
      handoff = run.run_sessions.where.not(handoff: nil).order(:created_at).last&.handoff
      summary(run).merge(
        task: run.task,
        # A command session's command, state (up or ended), exit status,
        # port, log tail and out files.
        command: (Orchestrator::CommandSession.presented(run) if run.command?),
        # The caller's configuration, as stored: what every prompt of this run
        # is composed from (instructions, artifacts, successors, timeout).
        job_config: run.job_config.presence,
        # queue_run's files: names and sizes, not contents.
        files: Orchestrator::BriefFiles.listing(run.brief_files).presence,
        # The prompt the latest session was given, on the runner.
        prompt_path: run.latest_session&.prompt_path,
        # A live process-backend session has no pane to look at: the tail of
        # its transcript instead.
        transcript_tail: transcript_tail(run),
        # A local handoff's successor: the run it follows and the commit it
        # starts from.
        handoff_from_run_id: run.handoff_from_run_id,
        expected_base_sha: run.expected_base_sha,
        # The newest local handoff: candidate commit, saved artifacts, what
        # became of the worktree, any successor.
        handoff: handoff&.except("artifact_patterns"),
        # The handoff's candidate commits, one per repository with commits on
        # its job branch (handoff's own commit is the primary's).
        candidates: (candidates(run, handoff) if handoff),
        # A multi-repository job's worktrees, primary first
        # (docs/multi-repository.md).
        repositories: (if run.multi_repository? && !run.command?
                         run.worktrees.map do |worktree|
                           { name: worktree["name"], primary: worktree["primary"], worktree: worktree["path"], branch: worktree["branch"],
                             base_branch: worktree["base_branch"], base_sha: worktree["base_sha"] }
                         end
                       end),
        successor_run_ids: Run.where(handoff_from_run_id: run.run_id).order(:created_at).pluck(:run_id).presence,
        worktree: run.target_root,
        worktree_name: run.worktree_name,
        launch_error: run.launch_error,
        # What the agent pane showed when Paneyard last killed its CLI or
        # closed it (nil while the session is live: the pane itself is there).
        last_screen: run.latest_session&.last_screen,
        # The runner's copies of the CLI's own conversation transcripts, saved
        # when the session ended.
        transcripts: run.latest_session&.transcript_paths.presence,
        # Each start of the CLI that never picked its prompt up and was
        # restarted, with what was known (Runner::SessionLauncher#launch).
        lost_prompts: run.latest_session&.lost_prompts.presence,
        # Permission questions the CLI asked all the same in a bypassPermissions
        # session, allowed without a report, over all the run's sessions.
        allowed_permissions: run.run_sessions.order(:created_at, :id).flat_map(&:allowed_permissions).presence,
        # Questions denied for now: notes, not reports (PermissionPromptTool).
        denied_permissions: run.run_sessions.order(:created_at, :id).flat_map(&:denied_permissions).presence,
        launched_by: run.launched_by,
        # Runs started from this one's branch.
        follow_up_run_ids: run.branch_name.present? ? run.workspace.runs.where(base_branch: run.branch_name).order(:created_at).pluck(:run_id) : [],
        # Whether reopen_session would bring its closed session back, and if
        # not, why (nil while it has a session, or is about to).
        reopenable: run.session_over? && reopen_problem.nil?,
        reopen_problem:,
        # Runners move_run could move it to (none: it cannot move now).
        move_to: Orchestrator::RunMove.destinations(run).presence,
        # Each time it moved between runners, oldest first, and the worktree
        # it left behind there: removed, kept (still holding work), reused
        # (it came back to it), none or error.
        moves: run.moves.includes(:from_runner, :to_runner).map do |move|
          {
            at: move.created_at.iso8601, from: move.from_runner.name, to: move.to_runner.name,
            worktree: move.target_root, left_behind: move.source_target_root, left_behind_state: move.source_worktree,
            left_behind_error: move.source_worktree_error,
            transferred: move.transferred.except("fingerprint")
          }.compact
        end.presence,
        # The run's own history: one Markdown report per time its session went
        # idle, oldest first, so the last entry is where the run stands now.
        checkpoints: run.checkpoints.map do |checkpoint|
          { at: checkpoint.created_at.iso8601, outcome: checkpoint.outcome, summary: checkpoint.summary }
        end
      ).compact
    end

    # [{ name, branch, commit }]: a multi-repository handoff's own list, or a
    # one-repository one's commit when it has commits of its own.
    def candidates(run, handoff)
      return handoff["candidates"] if handoff.key?("candidates")
      return [] unless handoff["commits_ahead"].to_i.positive?

      [ { "name" => run.primary_repository_name, "branch" => handoff["branch"], "commit" => handoff["commit"] } ]
    end

    # { run.id => the run_id of its parent } for each of `runs` that is a
    # follow-up: its base branch is another run's branch, in its workspace.
    # Worked out rather than stored, since a follow-up is queued with its
    # parent's branch as baseBranch and that is all that ties them.
    def parent_run_ids(runs)
      runs = runs.to_a
      return {} if runs.empty?

      branches = Run.where(workspace_id: runs.map(&:workspace_id).uniq, branch_name: runs.map(&:base_branch).uniq)
        .pluck(:workspace_id, :branch_name, :run_id).to_h { |workspace_id, branch, run_id| [ [ workspace_id, branch ], run_id ] }
      runs.each_with_object({}) do |run, parents|
        parent = branches[[ run.workspace_id, run.base_branch ]]
        parents[run.id] = parent if parent && parent != run.run_id
      end
    end

    def session_summary(session, run: session.run)
      {
        status: session.status,
        # herdr's own view of what the agent is doing right now
        # (idle/working/blocked/done), as opposed to our bookkeeping status.
        agent_status: session.agent_status,
        live: session.live?,
        outcome: session.outcome,
        result: session.result,
        pane: session.herdr_pane_id,
        # The run's own herdr workspace, which is how the herdr plugin tells
        # that an action was invoked from inside this run.
        herdr_workspace: session.herdr_workspace_id,
        # A headless session's named herdr session, and how to open it.
        herdr_session: session.herdr_session,
        attach: attach(session, run),
        finalization_requested_at: session.finalization_requested_at&.iso8601,
        finalization_ready_at: session.finalization_ready_at&.iso8601,
        finalization_completed_at: session.finalization_completed_at&.iso8601,
        finalization_error: session.finalization_error,
        last_seen_at: session.last_seen_at&.iso8601,
        # A process-backend session's cost and tokens so far, from its
        # stream: cost_usd (claude only), input/output/cache tokens, turns.
        usage: session.usage.presence,
        # When the operator took it over (`paneyard takeover`).
        taken_over_at: session.taken_over_at&.iso8601
      }.compact
    end

    # get_run's transcriptFrom: a process-backend session's transcript from
    # that position on, with the position to ask for next and what the agent
    # is doing now (Runner::Process.transcript), for `paneyard attach`. The
    # live session's, else the latest one's: an ended run's stays readable.
    def transcript(run, from:)
      session = readable_session(run)
      return unless session && (run.command? || run.process_backend?)

      Orchestrator::RunSessionRunner.transcript(session, from:)
    rescue Orchestrator::Runner::Error
      nil
    end

    # get_run's eventsFrom: the session's structured events from that position
    # on (docs/session-events.md), live or ended; a tool call's `input` keeps
    # its keys as the CLI wrote them, whatever the wire's casing.
    def events(run, from:)
      session = readable_session(run)
      return if !session || run.command?

      answer = Orchestrator::RunSessionRunner.events(session, from:)
      answer&.merge("events" => answer.fetch("events").map do |event|
        event["input"].is_a?(Hash) ? event.merge("input" => Orchestrator::WireFormat::Verbatim[event["input"]]) : event
      end)
    rescue Orchestrator::Runner::Error => error
      { "schema" => 1, "from" => from.to_i, "next" => from.to_i, "events" => [], "agent_status" => nil, "exited" => nil,
        "source" => nil, "reason" => error.message }
    end

    def readable_session(run)
      session = run.live_session || run.latest_session
      session if session && (session.herdr_pane_id.present? || session.herdr_workspace_id.present?)
    end

    def transcript_tail(run)
      session = run.live_session
      return unless run.process_backend? && !run.command? && session && !session.pane_gone?

      Orchestrator::RunSessionRunner.snapshot(session, lines: 60)
    rescue Orchestrator::Runner::Error
      nil
    end

    # How the operator observes or takes over a live headless session: the
    # same agent process, in its own named herdr session, on the run's
    # runner. Detaching leaves it running.
    def attach(session, run)
      if run.command? && session.live?
        return { command: "paneyard attach #{run.run_id}", runner: run.runner&.name,
                 detach: "ctrl+c detaches and leaves the command running",
                 note: "Follows its log live; a command takes no input. cancel_run stops it." }
      end
      if run.process_backend? && session.live? && !session.taken_over?
        return { command: "paneyard attach #{run.run_id}", runner: run.runner&.name,
                 detach: "ctrl+c detaches and leaves the job running",
                 note: "Follows its transcript, status and reports live without stopping it; a line typed there is " \
                   "sent to the job (send_session_message). `paneyard takeover #{run.run_id}` (or /takeover there) stops " \
                   "the headless process and resumes its conversation interactively in your terminal." }
      end
      return unless session.headless? && session.live?

      remote = run.runner&.remote?
      {
        command: "herdr session attach #{session.herdr_session}",
        detach: "herdr's detach, prefix+q (ctrl+b q by default), leaves the session running",
        runner: run.runner&.name,
        # Named sessions are per machine: run the command there. From another
        # machine, herdr's own `--remote <ssh-target> --session <name>` is the
        # route (not verified by Paneyard).
        note: (remote ? "Run it on runner #{run.runner.name}'s machine, or from here: herdr --remote <ssh-target> --session #{session.herdr_session}" : nil)
      }.compact
    end
  end
end
