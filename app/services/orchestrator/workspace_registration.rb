module Orchestrator
  # Registering a workspace, as the register_workspace MCP tool does it:
  # every problem with the
  # proposed repository is found first -- whether it is a git checkout, with a
  # local default branch and an origin, which the runner checks
  # (Runner::Local#check_repository, the same branch rule a queued run is held
  # to), and whether another workspace already has that name or repository --
  # and nothing is saved unless there are none. A broken workspace is caught
  # here rather than by its first run.
  #
  # The checkout is on any runner: the local one unless `runner` names
  # another, which is how a repository that exists only on a remote machine
  # is registered. Only that runner's checkout is recorded; the workspace
  # keeps the repository's origin, which other runners clone when they need
  # it (WorkspaceCheckout).
  module WorkspaceRegistration
    module_function

    # Returns { "repository_path" (the repository's own checkout, worked out
    # from `path`), "default_base_branch" (given, or detected), "origin_url",
    # "name", "problems" => [{ "code", "message" }] }. `workspace` is the
    # record being edited, if any: it does not conflict with itself, and its
    # name is fixed. A blank name means one from the repository's directory.
    # `runner` (a RegisteredRunner, nil: the local one) is where the path is.
    def check(path:, name: nil, default_base_branch: nil, workspace: nil, runner: nil)
      runner ||= RegisteredRunner.local
      result = begin
        Runner.for(runner).check_repository(path:, default_base_branch: default_base_branch.presence, known_paths: known_paths(runner))
      rescue Runner::Error => error
        { "repository_path" => path.to_s, "default_base_branch" => default_base_branch, "origin_url" => nil,
          "problems" => [ { "code" => "runner_error", "message" => "Could not check #{path} on #{runner.name}: #{error.message}" } ] }
      end

      name = workspace&.persisted? ? workspace.name : (name.to_s.strip.presence || default_name(result.fetch("repository_path"), workspace))
      result.merge(
        "name" => name,
        "runner" => runner.name,
        "problems" => conflicts(name:, repository_path: result.fetch("repository_path"), workspace:, runner:,
          same: result.fetch("same_directory", [])) + result.fetch("problems")
      )
    end

    # Creates the workspace when check finds nothing wrong. Returns
    # [workspace or nil, check result].
    def register(path:, name: nil, default_base_branch: nil, runner: nil)
      runner ||= RegisteredRunner.local
      result = check(path:, name:, default_base_branch:, runner:)
      return [ nil, result ] if result.fetch("problems").any?

      workspace = Workspace.new(
        name: result.fetch("name"), default_base_branch: result.fetch("default_base_branch"), origin_url: result["origin_url"]
      )
      workspace.record_checkout(runner, result.fetch("repository_path"))
      workspace.save!
      [ workspace, result ]
    end

    # Adds the checkout at `path` (on `runner`, nil: the local one) to an
    # existing workspace as another of its repositories
    # (docs/multi-repository.md), checked as register checks a new one: a git
    # checkout with a local default branch and an origin, not already another
    # workspace's, under a name (default: its directory's) no other
    # repository of the workspace has. Naming a repository the workspace
    # already has records `runner`'s checkout of it instead. Returns
    # [workspace or nil, check result].
    def add_repository(workspace, path:, name: nil, default_base_branch: nil, runner: nil)
      runner ||= RegisteredRunner.local
      result = check(path:, name: workspace.name, default_base_branch:, workspace:, runner:)
      name = name.to_s.strip.presence || Workspace.repository_name_from(result.fetch("repository_path"))
      existing = workspace.extra_repository(name)
      problems = result.fetch("problems")
      if !name.match?(Workspace::REPOSITORY_NAME)
        problems += [ { "code" => "repository_name_invalid", "message" => "#{name.inspect} is not a repository name (letters, digits, . _ -)." } ]
      elsif name == workspace.primary_repository_name || (existing && existing.dig("checkouts", runner.id.to_s))
        problems += [ { "code" => "repository_name_taken",
                        "message" => "Workspace #{workspace.name.inspect} already has a repository named #{name.inspect}#{" on #{runner.name}" if existing}; pass another name." } ]
      end
      same = result.fetch("same_directory", [])
      if (other = extra_checkout_conflict(result.fetch("repository_path"), runner, same:))
        problems += [ { "code" => "repository_taken", "message" => "#{result.fetch('repository_path')} is already #{other}." } ]
      end
      if workspace.checkout_path(runner).present? && same_path?(workspace.checkout_path(runner), result.fetch("repository_path"), same:)
        problems += [ { "code" => "repository_taken", "message" => "#{result.fetch('repository_path')} is already the workspace's primary repository." } ]
      end
      result = result.merge("name" => name, "problems" => problems)
      return [ nil, result ] if problems.any?

      if existing
        workspace.record_extra_checkout(name, runner, result.fetch("repository_path"))
      else
        workspace.add_extra_repository(name:, default_base_branch: result.fetch("default_base_branch"),
          origin_url: result["origin_url"], runner:, path: result.fetch("repository_path"))
      end
      workspace.save!
      [ workspace, result ]
    end

    # Takes repository `name` out of the workspace, which only ever forgets
    # it: nothing on disk changes. Refused for the primary repository, and
    # while a queued or running job uses it. Raises ArgumentError.
    def remove_repository(workspace, name)
      if name.to_s == workspace.primary_repository_name
        raise ArgumentError, "#{name.inspect} is workspace #{workspace.name.inspect}'s primary repository, which cannot be removed"
      end
      raise ArgumentError, "Workspace #{workspace.name.inspect} has no repository #{name.inspect}" unless workspace.extra_repository(name)

      users = workspace.runs_using_repository(name.to_s)
      if users.any?
        raise ArgumentError, "Repository #{name.inspect} is used by #{users.map(&:run_id).join(', ')}, still queued or running; " \
          "remove it once they have ended"
      end

      workspace.update!(extra_repositories: workspace.extra_repositories.reject { |repository| repository["name"] == name.to_s })
      workspace
    end

    # Which workspace's extra repository already has its checkout on
    # `runner` at `path` (or at one of `same`, the paths the runner found to
    # be the same directory), described, or nil.
    def extra_checkout_conflict(path, runner, same: [])
      Workspace.find_each do |workspace|
        workspace.extra_repositories.each do |repository|
          taken = repository.dig("checkouts", runner.id.to_s)
          return "repository #{repository['name'].inspect} of workspace #{workspace.name.inspect}" if taken && same_path?(taken, path, same:)
        end
      end
      nil
    end

    # The repository directory's name, made unique.
    def default_name(repository_path, workspace)
      base = File.basename(repository_path.to_s).gsub(/[^A-Za-z0-9._-]+/, "-").presence || "workspace"
      taken = Workspace.where.not(id: workspace&.id).pluck(:name)
      ([ base ] + (2..).first(100).map { |n| "#{base}-#{n}" }).find { |candidate| !taken.include?(candidate) }
    end

    # Another workspace has the name, or already has its checkout on
    # `runner` (nil: the local one) at that path, or at one of `same`.
    def conflicts(name:, repository_path:, workspace:, runner: nil, same: [])
      runner ||= RegisteredRunner.local
      others = Workspace.all
      others = others.where.not(id: workspace.id) if workspace&.persisted?
      problems = []

      unless workspace&.persisted?
        if name.blank?
          problems << { "code" => "name_blank", "message" => "name is required." }
        elsif others.exists?(name:)
          problems << { "code" => "name_taken", "message" => "A workspace named #{name.inspect} already exists; choose another name." }
        end
      end

      if repository_path.to_s.start_with?("/")
        taken = ::WorkspaceCheckout.where(runner:, workspace: others).includes(:workspace)
          .find { |checkout| same_path?(checkout.repository_path, repository_path, same:) }
      end
      if taken
        on = runner.local? ? "" : " on #{runner.name}"
        problems << { "code" => "repository_taken",
                      "message" => "Workspace #{taken.workspace.name.inspect} is already registered for #{taken.repository_path}#{on}." }
      end
      problems
    end

    # Every checkout path recorded on `runner`, the primary's and the added
    # repositories', spelt as recorded: the runner's check_repository says
    # which of them are the checked repository's directory once symlinks
    # are resolved, which the orchestrator cannot tell by itself.
    def known_paths(runner)
      added = Workspace.all.flat_map do |workspace|
        workspace.extra_repositories.filter_map { |repository| repository.dig("checkouts", runner.id.to_s) }
      end
      (::WorkspaceCheckout.where(runner:).pluck(:repository_path) + added).compact.uniq
    end

    # The same path as spelt, or `stored` is one the runner found to be the
    # same directory (`same`, check_repository's "same_directory").
    def same_path?(stored, path, same: [])
      Array(same).include?(stored.to_s) ||
        Pathname(stored.to_s).expand_path.cleanpath == Pathname(path.to_s).expand_path.cleanpath
    end
  end
end
