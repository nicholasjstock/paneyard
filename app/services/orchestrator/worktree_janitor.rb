module Orchestrator
  # Reclaims run worktrees -- the only automatic removal in the system.
  #
  # The rule is whether the work is saved elsewhere, not how old it is.
  # Removing a worktree never deletes its branch, so once the session is over
  # and the worktree is clean with HEAD already in the run's own base branch
  # (the branch it started from and merges back into) or pushed, it holds
  # nothing that is not somewhere else too and goes straight away -- on close
  # (release!) or on the next sweep. Anything else is kept indefinitely and
  # shown as a kept worktree (Run#kept_worktree?) until the operator pushes,
  # merges, or removes it.
  #
  # Only Paneyard's own run worktrees are ever considered: a sweep asks about
  # the worktrees its runs recorded and nothing else, so a worktree the
  # operator (or anything else) added to the same repository is never
  # touched, and nor is the repository's own checkout.
  #
  # This is the orchestrator's half: which worktrees are a run's, and whether
  # its session is over. Whether a worktree's work is saved, and removing it
  # (through herdr), is the runner's.
  module WorktreeJanitor
    class Error < StandardError; end
    module_function

    def sweep_all
      Workspace.includes(:checkouts).find_each.sum { |workspace| sweep(workspace) }
    end

    # Returns the number of worktrees removed. Each runner is handed only its
    # own runs' worktrees, in its own checkout of the repository, and the
    # worktrees runs left behind on it when they moved to another runner
    # (RunMoveRecord), by the same rule. A runner with no checkout (a run
    # whose clone failed) has no worktrees of it to reclaim, and a sandbox
    # sweeps only the checkouts inside its root.
    def sweep(workspace)
      reclaimed = finished(workspace).includes(:runner).group_by(&:runner).sum do |runner, runs|
        repository_path = workspace.checkout_path(runner)
        next 0 if repository_path.nil? || !Sandbox.allows_path?(repository_path)

        # run_id: the runner removes the run's scratch folder with it.
        worktrees = runs.map { |run| { "path" => run.target_root, "base_branch" => run.base_branch, "run_id" => run.run_id } }
        Runner.for(runner).reclaim_worktrees(repository_path:, worktrees:)
      rescue Runner::Error => error
        Rails.logger.warn("WorktreeJanitor: #{workspace.name} on #{runner.name}: #{error.message}")
        0
      end
      reclaimed + sweep_extra_repositories(workspace) + sweep_left_behind(workspace)
    end

    # A multi-repository job's other worktrees (Run#extra_worktrees), each
    # handed to its runner with its own repository's checkout, by the same
    # rule.
    def sweep_extra_repositories(workspace)
      worktrees = finished(workspace).includes(:runner).select(&:multi_repository?).flat_map do |run|
        run.extra_worktrees.map { |worktree| [ run.runner, worktree ] }
      end
      worktrees.group_by { |runner, worktree| [ runner, worktree["repository_path"] ] }.sum do |(runner, repository_path), group|
        next 0 if repository_path.nil? || !Sandbox.allows_path?(repository_path)

        Runner.for(runner).reclaim_worktrees(repository_path:,
          worktrees: group.filter_map { |_runner, worktree| { "path" => worktree["path"], "base_branch" => worktree["base_branch"] } if worktree["path"] })
      rescue Runner::Error => error
        Rails.logger.warn("WorktreeJanitor: #{workspace.name} on #{runner.name}: #{error.message}")
        0
      end
    end

    def sweep_left_behind(workspace)
      moves = RunMoveRecord.left_behind.joins(:run).where(runs: { workspace_id: workspace.id }).includes(:run, :from_runner)
      moves = moves.select { |move| Sandbox.allows_path?(move.source_repository_path) }
      moves.reject { |move| move.run.runner_id == move.from_runner_id && move.run.target_root == move.source_target_root }
        .group_by(&:from_runner).sum { |runner, left| RunMove.sweep_left_behind(runner, left) }
    end

    # The workspace's runs with a worktree of their own whose session is over
    # (Run#session_over?), never a runner's checkout of the repository itself.
    # The runner skips any that is already gone.
    def finished(workspace)
      checkouts = workspace.checkouts.map(&:repository_path).uniq
      runs = workspace.runs.where.not(worktree_name: [ nil, "" ]).where.not(target_root: [ nil, "", *checkouts ])
      runs.where.not(status: Run::SESSION_ACTIVE_STATUSES).where.not(id: RunSession.live.select(:run_id))
    end

    # Explicit per-run removal for operator clients. `force`
    # here is the operator's own decision about their own uncommitted work.
    def remove_for_run!(run, force: false)
      raise Error, "Run #{run.run_id} has no managed worktree" if run.worktree_name.blank? || run.target_root.blank?

      Runner.for(run).remove_worktree(repository_path: repository_for(run), path: run.target_root, force:)
      run.extra_worktrees.each do |worktree|
        Runner.for(run).remove_worktree(repository_path: worktree.fetch("repository_path"), path: worktree.fetch("path"), force:)
      end
      run
    end

    # Closing a session is the operator saying they are done with it --
    # whether by the close action or by closing the run's herdr
    # workspace by hand, which RunSessionReconcileJob picks up. Both call this.
    # Removes the worktree when nothing in it would be lost, and returns
    # whether it did.
    # Explicit finalization also verifies the run branch at its actual push
    # destination, allowing removal even without cached remote-tracking refs.
    def release!(run, finalizing: false)
      return false if run.worktree_name.blank? || run.target_root.blank?

      options = { repository_path: repository_for(run), path: run.target_root, base_branch: run.base_branch }
      options[:branch] = run.branch_name if finalizing
      # A local handoff's finalization needs no merge or push: the candidate
      # commit and the saved artifacts are what must be safe (Runner::Handoff).
      handoff = run.latest_session&.handoff if finalizing && run.local_handoff?
      if handoff.present?
        options[:handoff_commit] = handoff.fetch("commit")
        options[:keep_paths] = Array(handoff["artifact_patterns"])
        options[:saved] = Array(handoff["artifacts"]).to_h { |artifact| [ artifact.fetch("path"), artifact.fetch("sha256") ] }
      end
      released = Runner.for(run).release_worktree(**options)
      # A multi-repository job's others, each by the same rule against its
      # own base (and, finishing a local handoff, its own candidate). All of
      # them are tried; it was released only if every one went.
      if run.multi_repository?
        released = run.extra_worktrees.map { |worktree| release_extra!(run, worktree, finalizing:, handoff:) }.all? && released
      end
      remove_scratch(run) if released
      released
    end

    # The run's scratch folder (Runner::Scratch) goes with its worktree, and
    # is kept as long as a kept worktree is. Best effort: a runner too old to
    # know the call keeps it.
    def remove_scratch(run)
      Runner.for(run).remove_scratch(run_id: run.run_id)
    rescue Runner::Error => error
      Rails.logger.warn("WorktreeJanitor: scratch folder of #{run.run_id}: #{error.message}")
    end

    def release_extra!(run, worktree, finalizing:, handoff:)
      options = { repository_path: worktree.fetch("repository_path"), path: worktree.fetch("path"), base_branch: worktree.fetch("base_branch") }
      options[:branch] = worktree.fetch("branch") if finalizing
      if handoff.present?
        recorded = Array(handoff["repositories"]).find { |repository| repository["name"] == worktree.fetch("name") }
        options[:handoff_commit] = recorded.fetch("commit") if recorded
      end
      Runner.for(run).release_worktree(**options)
    rescue Runner::Error => error
      raise error.class, "#{worktree.fetch('name')}: #{error.message}"
    end

    # Whether any of the run's worktrees is still there.
    def any_worktree?(run)
      runner = Runner.for(run)
      return true if runner.worktree_registered?(repository_path: repository_for(run), path: run.target_root)

      run.extra_worktrees.any? do |worktree|
        worktree["path"].present? && worktree["repository_path"].present? &&
          runner.worktree_registered?(repository_path: worktree["repository_path"], path: worktree["path"])
      end
    end

    # The repository the run's worktree was made from, as recorded then.
    def repository_for(run)
      run.source_root.presence || run.repository_path
    end
  end
end
