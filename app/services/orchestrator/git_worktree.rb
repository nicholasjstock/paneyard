module Orchestrator
  # A run's worktree: which branch it gets and starts from, and recording it
  # once herdr has made it. herdr decides where it goes and opens it as the
  # run's herdr workspace in the same call (Runner::Local#provision_worktree),
  # so provisioning also gives the session its workspace and agent pane.
  #
  # A run queued on a runner with no checkout of its workspace gets one
  # here, first (WorkspaceCheckout.ensure!: a clone into that runner's
  # projects directory), so queuing stays fast and a clone that fails --
  # missing credentials, say -- fails the launch with the reason.
  module GitWorktree
    module_function

    # Records the worktree on the run and the herdr workspace on the session,
    # straight away, so that a launch failing after this still leaves a
    # workspace to close and a worktree the janitor knows is the run's.
    def provision!(run, session:)
      name = run.worktree_name.presence || name_for(run)
      current = run.target_root if run.worktree_name.present? && run.branch_name.present? && run.source_root.present?
      repository_path = WorkspaceCheckout.ensure!(run.workspace, run.runner)
      # Queued before the clone, its root was only where the clone would go.
      run.update!(target_root: repository_path) if run.branch_name.blank? && run.target_root != repository_path
      options = {
        repository_path:, branch: run.branch_name.presence || "paneyard/#{name}",
        base_branch: run.base_branch, label: name, current_target_root: current
      }
      # Only when set, so a runner that predates them is asked exactly what
      # it always was.
      options[:expected_base_sha] = run.expected_base_sha if run.expected_base_sha.present?
      options[:herdr_session] = session.herdr_session if session.herdr_session.present?
      options[:backend] = run.backend if run.process_backend?
      return provision_job!(run, session:, name:, repository_path:, options:) if run.multi_repository?

      result = Runner.for(run).provision_worktree(**options)

      session.update!(
        herdr_workspace_id: result.fetch("workspace_id"), herdr_tab_id: result.fetch("tab_id"),
        herdr_pane_id: result.fetch("pane_id")
      )
      return run if result.fetch("reused")

      # A reopened run's worktree, made again on its existing branch, has no
      # new base: the one it started from stands. A successor's is the
      # handed-off commit (expected_base_sha).
      run.update!(
        worktree_name: name, source_root: result.fetch("repository_path"), branch_name: result.fetch("branch"),
        base_sha: result.fetch("base_sha") || run.base_sha, target_root: result.fetch("target_root")
      )
      run
    end

    # A multi-repository job (Run#worktrees): every repository checked out on
    # the runner first (cloned there if need be), then one job directory
    # with a worktree of each on the same branch name, each from its own
    # base (Runner#provision_job). The primary's is recorded as any run's;
    # the others' branches and base commits in runs.repositories.
    def provision_job!(run, session:, name:, repository_path:, options:)
      branch = options.fetch(:branch)
      extras = run.repositories.map do |repository|
        path = WorkspaceCheckout.ensure_repository!(run.workspace, run.runner, repository.fetch("name"))
        { "name" => repository.fetch("name"), "repository_path" => path, "branch" => repository["branch"].presence || branch,
          "base_branch" => repository.fetch("base_branch"), "expected_base_sha" => repository["expected_base_sha"] }.compact
      end
      primary = { "name" => run.primary_repository_name, "repository_path" => repository_path, "branch" => branch,
                  "base_branch" => run.base_branch, "expected_base_sha" => run.expected_base_sha.presence }.compact
      result = Runner.for(run).provision_job(
        repositories: [ primary, *extras ], label: options.fetch(:label),
        current_job_root: (File.dirname(options[:current_target_root]) if options[:current_target_root].present?),
        **options.slice(:herdr_session, :backend)
      )

      session.update!(
        herdr_workspace_id: result.fetch("workspace_id"), herdr_tab_id: result.fetch("tab_id"),
        herdr_pane_id: result.fetch("pane_id")
      )
      made = result.fetch("repositories").index_by { |repository| repository.fetch("name") }
      run.update!(
        worktree_name: name, source_root: result.fetch("repository_path"), branch_name: result.fetch("branch"),
        base_sha: result.fetch("base_sha") || run.base_sha, target_root: result.fetch("target_root"),
        repositories: run.repositories.map do |repository|
          provisioned = made.fetch(repository.fetch("name"))
          repository.merge("branch" => provisioned.fetch("branch"), "base_sha" => provisioned["base_sha"] || repository["base_sha"])
        end
      )
      run
    end

    def name_for(run)
      slug = run.task.to_s.downcase.gsub(/[^a-z0-9]+/, "-").delete_prefix("-").delete_suffix("-").first(48)
      slug = "task" if slug.blank?
      suffix = run.run_id.to_s.split("-").last.to_s.gsub(/[^a-z0-9]/i, "").last(8)
      suffix = SecureRandom.hex(3) if suffix.blank?
      "#{slug}-#{suffix}"
    end
  end
end
