module Orchestrator
  # Acceptance is durable, but shutdown is armed only after Rack closes the
  # response body. An interrupted response may be retried with the live token.
  #
  # Two finish policies (Run#finish_policy, JobConfig):
  #
  #   operator_review  only on the operator's explicit request, once the run
  #                    branch and its clean worktree are merged into the base
  #                    branch or fully pushed;
  #   local_handoff    the session's own call, authorized by whoever queued
  #                    the run: no push or merge, the branch tip is recorded as
  #                    the candidate (session.handoff), the artifacts are saved
  #                    on the runner first (Runner::Handoff), and it may queue
  #                    one successor that starts from that commit. Either way
  #                    the same shutdown follows (JobFinalizationJob ->
  #                    SessionClose -> WorktreeJanitor), and a worktree holding
  #                    anything more is kept, not removed.
  module JobFinalization
    module_function

    MAX_SUCCESSOR_TASK = 50_000

    # Returns { handoff:, successor: } (both nil for operator_review). A
    # repeat while the request stands returns what the first call recorded
    # and queues nothing.
    def request!(session, summary:, outcome: "done", artifacts: [], successor: nil)
      run = session.run
      created = nil
      result = run.with_lock do
        session.reload
        raise ArgumentError, "authenticated live run session required" unless session.live?
        return recorded(session) if session.finalization_requested_at
        raise ArgumentError, "run has no managed worktree" unless run.managed_worktree?

        handoff = nil
        if run.local_handoff?
          raise ArgumentError, "outcome must be one of #{RunSession::OUTCOMES.join(', ')}" unless RunSession::OUTCOMES.include?(outcome)

          patterns = (run.artifact_patterns + JobConfig.artifact_patterns!(artifacts)).uniq
          handoff = prepare!(run, patterns)
          created = queue_successor!(run, session, handoff, successor) if successor.present?
          handoff["successor_run_id"] = created&.run_id
          handoff["artifact_patterns"] = patterns
        else
          if outcome != "done" || artifacts.present? || successor.present?
            raise ArgumentError, "this run's finish policy is operator_review: job_finished takes only a summary, once the " \
              "operator asked to end the job; outcome, artifacts and successor need finishPolicy local_handoff"
          end
          validate!(run)
        end

        run.checkpoints.create!(run_session: session, outcome:, summary:)
        session.update!(outcome:, status: RunIdleReport::STATUS_FOR_OUTCOME.fetch(outcome), result: summary,
          handoff:, finalization_requested_at: Time.current)
        run.update!(status: "awaiting_review") if run.active?
        recorded(session)
      end
      RunDispatchJob.perform_later if created
      result
    end

    def recorded(session)
      handoff = session.handoff.presence
      { handoff:, successor: handoff && handoff["successor_run_id"] }
    end

    def prepare!(run, artifacts, commit: nil)
      Runner.for(run).prepare_handoff(
        run_id: run.run_id, repository_path: WorktreeJanitor.repository_for(run), path: run.target_root,
        branch: run.branch_name, base_branch: run.base_branch, artifacts:, commit:
      )
    end

    # Rechecked just before shutdown, so later edits or branch changes never
    # turn an accepted request into lost work. A local handoff also saves its
    # artifacts again, so the copies are what the worktree last held.
    def validate!(run, session = nil)
      if run.local_handoff? && session&.handoff.present?
        handoff = session.handoff
        refreshed = prepare!(run, Array(handoff["artifact_patterns"]), commit: handoff.fetch("commit"))
        session.update!(handoff: handoff.merge(refreshed.slice("artifacts", "artifacts_dir")))
        return true
      end

      Runner.for(run).verify_job_finished!(
        repository_path: WorktreeJanitor.repository_for(run), path: run.target_root,
        branch: run.branch_name, base_branch: run.base_branch
      )
    end

    # One successor per session, ever: its handoff_key is unique, so a retry
    # (or a race) finds the one already queued. It stays inside what the
    # caller authorized for this run -- same workspace, runner, driver,
    # model, mode, policy and instructions, one fewer successor -- and starts
    # from the handed-off commit on this run's branch.
    def queue_successor!(run, session, handoff, successor)
      raise ArgumentError, "this job is not authorized to queue a successor" unless run.successor_budget.positive?

      successor = successor.to_h.transform_keys(&:to_s)
      task = successor["task"].to_s.strip
      raise ArgumentError, "successor needs a task" if task.empty?
      raise ArgumentError, "successor task is limited to #{MAX_SUCCESSOR_TASK} characters" if task.length > MAX_SUCCESSOR_TASK
      unknown = successor.keys - %w[task]
      raise ArgumentError, "successor takes only a task; it inherits everything else (#{unknown.join(', ')} given)" if unknown.any?

      key = "#{run.run_id}:session-#{session.id}"
      existing = Run.find_by(handoff_key: key)
      return existing if existing

      successor_run = run.workspace.runs.new(
        runner: run.runner,
        run_id: "run-#{Time.current.strftime('%Y%m%d-%H%M%S')}-#{SecureRandom.hex(2)}",
        task:, base_branch: run.branch_name, launcher_variant: run.launcher_variant, model: run.model,
        target_root: run.workspace.checkout_path(run.runner) || WorkspaceCheckout.planned_path(run.workspace, run.runner) || run.target_root,
        status: "queued", launched_by: "handoff", handoff_from_run_id: run.run_id, handoff_key: key,
        expected_base_sha: handoff.fetch("commit"), **JobConfig.for_successor(run)
      )
      successor_run.worktree_name = GitWorktree.name_for(successor_run)
      successor_run.save!
      successor_run
    rescue ActiveRecord::RecordNotUnique
      Run.find_by!(handoff_key: key)
    end

    def response_closed!(session_id)
      session = RunSession.find(session_id)
      return unless session.finalization_requested_at && !session.finalization_completed_at

      session.update!(finalization_ready_at: Time.current) unless session.finalization_ready_at
      # Let the CLI consume the delivered acknowledgment before killing it.
      JobFinalizationJob.set(wait: 5.seconds).perform_later(session.id)
    end

    # The recurring reconciler repairs a lost enqueue or an exhausted retry.
    # Acceptance alone cannot prove acknowledgment delivery: unarmed requests
    # (including those accepted by older code) need a live-capability retry,
    # whose own response close will arm shutdown without another checkpoint.
    def recover
      RunSession.where.not(finalization_ready_at: nil).where(finalization_completed_at: nil)
        .where(finalization_ready_at: ..5.seconds.ago).find_each do |session|
        JobFinalizationJob.perform_later(session.id)
      end
    end
  end
end
