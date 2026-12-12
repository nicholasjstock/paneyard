module Orchestrator
  # The branch a run starts from and merges back into: the one the caller
  # named, else the workspace's default. Checked against the repository before
  # the run is queued (the runner's git, the same rule provisioning enforces),
  # so a typo is an error now rather than a failed launch once a slot frees.
  module RunBaseBranch
    module_function

    def for(workspace, requested)
      requested.to_s.strip.presence || workspace.default_base_branch
    end

    # queue_run's baseBranch in a workspace with several repositories
    # (docs/multi-repository.md): a string is the primary's, as always; an
    # object is { repository name => branch }. Returns [the primary's
    # requested branch or nil, runs.repositories: every other repository's
    # { "name", "base_branch" }, its default unless named]. Raises
    # ArgumentError naming an unknown repository.
    def split(workspace, requested)
      requested = requested.transform_keys(&:to_s) if requested.is_a?(Hash)
      named = requested.is_a?(Hash) ? requested.transform_values { |branch| branch.to_s.strip.presence } : {}
      unknown = named.keys - workspace.repository_names
      if unknown.any?
        raise ArgumentError, "baseBranch names #{unknown.map(&:inspect).join(', ')}, not a repository of workspace " \
          "#{workspace.name.inspect} (#{workspace.repository_names.join(', ')})"
      end

      primary = requested.is_a?(Hash) ? named[workspace.primary_repository_name] : requested
      extras = workspace.extra_repositories.map do |repository|
        { "name" => repository.fetch("name"), "base_branch" => named[repository.fetch("name")] || repository.fetch("default_base_branch") }
      end
      [ primary, extras ]
    end

    # Each other repository's base branch checked as problem checks the
    # primary's: the messages, empty when all is well.
    def extra_problems(workspace, repositories, runner: nil)
      runner ||= RegisteredRunner.local
      repositories.filter_map do |repository|
        path = workspace.repository_checkout_path(repository.fetch("name"), runner)
        next unless path

        found = Runner.for(runner).base_branch_problem(repository_path: path, branch: repository.fetch("base_branch"))
        found && "#{repository.fetch('name')}: base branch `#{repository.fetch('base_branch')}`: #{found.fetch('message')}"
      rescue Runner::Error => error
        "#{repository.fetch('name')}: could not check base branch `#{repository.fetch('base_branch')}`: #{error.message}"
      end
    end

    # nil when runs can start from `branch`, else why not and how to fix it.
    # Checked in the checkout on `runner`, the machine the run is queued on
    # (nil: the local one), since each machine has its own copy of the branch.
    # A runner with no checkout yet is not asked: it clones one at launch
    # (WorkspaceCheckout), which is when provisioning checks the branch there.
    def problem(workspace, branch, runner: nil)
      runner ||= RegisteredRunner.local
      repository_path = workspace.checkout_path(runner)
      return unless repository_path

      found = Runner.for(runner).base_branch_problem(repository_path:, branch:)
      found && "Base branch `#{branch}`: #{found.fetch('message')}"
    rescue Runner::Error => error
      "Could not check base branch `#{branch}`: #{error.message}"
    end
  end
end
