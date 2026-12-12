module Orchestrator
  # Getting a project ready and registered as a workspace in one call, as the
  # create_workspace MCP tool does it, from whatever already exists: nothing
  # yet, a local directory or repository without a GitHub one, or a GitHub
  # repository not cloned here. The runner plans and carries out the missing
  # steps (Runner::Local#check_project, #create_project), and then it is
  # registered exactly as register_workspace registers a checkout
  # (WorkspaceRegistration.register), on the default branch the runner found.
  #
  # It is made on `runner` (a RegisteredRunner, nil: the local one), and
  # only that runner's checkout is recorded. Where it goes is `path`, else
  # that runner's projects directory (RegisteredRunner#clone_projects_dir:
  # for the local runner PANEYARD_PROJECTS_DIR, else what update_settings
  # saved, else ~/Source) joined with the name; a remote runner that
  # registered without one is refused. The name defaults to the path's
  # directory name; it is also the GitHub repository's and the workspace's.
  # The owner is `owner`, else the default_github_owner setting, else the
  # runner's gh user.
  #
  # Every problem is found first -- the workspace name and repository are
  # free, and what the runner checks -- and nothing is done unless there are
  # none.
  module WorkspaceCreation
    module_function

    # Returns [path or nil, name, problems].
    def resolve(name:, path:, runner: nil)
      runner ||= RegisteredRunner.local
      name = name.to_s.strip.presence
      path = path.to_s.strip.presence
      if path
        [ path, name || File.basename(path.chomp("/")), [] ]
      elsif name.nil?
        [ nil, nil, [ problem("name_blank", "name is required (or path, whose directory name it then is).") ] ]
      elsif (dir = runner.clone_projects_dir)
        [ File.join(dir, name), name, [] ]
      else
        [ nil, name, [ problem("projects_dir_unset", "Runner #{runner.name} has no projects directory, so there is nowhere " \
          "to put #{name}. Set PANEYARD_PROJECTS_DIR in its plugin's .env and restart it (it sends it when it " \
          "registers), or pass path.") ] ]
      end
    end

    # Returns the runner's plan (Runner::Local#check_project) with "name" and
    # every problem, the workspace's own included.
    #
    # `add_to` (a Workspace) makes the project another repository of that
    # workspace (docs/multi-repository.md) instead of a workspace of its own:
    # its name then only has to be free among the workspace's repositories.
    def check(name: nil, owner: nil, visibility: nil, path: nil, runner: nil, add_to: nil)
      runner ||= RegisteredRunner.local
      path, name, problems = resolve(name:, path:, runner:)
      return blank_plan(path, name).merge("problems" => problems) if problems.any?

      plan = runner_call(runner) do |runner|
        runner.check_project(path:, name:, owner: owner.presence || Setting["default_github_owner"], visibility:)
      end
      own = add_to ? repository_conflicts(add_to, name, plan, runner) : conflicts(name, plan, runner)
      plan.merge("name" => name, "problems" => own + plan.fetch("problems"))
    end

    def repository_conflicts(workspace, name, plan, runner)
      problems = WorkspaceRegistration.conflicts(name: workspace.name, repository_path: plan["repository_path"], workspace:, runner:)
      if workspace.repository_names.include?(name)
        problems << problem("repository_name_taken", "Workspace #{workspace.name.inspect} already has a repository named #{name.inspect}.")
      end
      problems
    end

    # Returns [workspace or nil, result]: check's plan, plus what the runner
    # reports doing ("created", "done", "origin_url", "github_url",
    # "remaining", and "message" when something went wrong), plus
    # "registration_problems" when the project is ready but could not be
    # registered.
    def create(name: nil, owner: nil, visibility: nil, path: nil, description: nil, runner: nil, add_to: nil)
      runner ||= RegisteredRunner.local
      checked = check(name:, owner:, visibility:, path:, runner:, add_to:)
      return [ nil, checked ] if checked.fetch("problems").any?

      made = runner_call(runner) do |runner|
        runner.create_project(path: checked.fetch("repository_path"), name: checked.fetch("name"),
                              owner: checked["owner"], visibility: checked["visibility"], description:)
      end
      result = checked.merge(made)
      return [ nil, result ] unless made["created"]

      workspace, registration =
        if add_to
          WorkspaceRegistration.add_repository(add_to, path: made.fetch("repository_path"), name: checked.fetch("name"),
            default_base_branch: made["default_base_branch"], runner:)
        else
          WorkspaceRegistration.register(
            path: made.fetch("repository_path"), name: checked.fetch("name"), default_base_branch: made["default_base_branch"], runner:
          )
        end
      return [ workspace, result.merge("origin_url" => registration.fetch("origin_url") || made["origin_url"]) ] if workspace

      [ nil, result.merge("registration_problems" => registration.fetch("problems")) ]
    end

    def conflicts(name, plan, runner)
      WorkspaceRegistration.conflicts(name:, repository_path: plan["repository_path"], workspace: nil, runner:)
    end

    def blank_plan(path, name)
      { "repository_path" => path, "name" => name, "owner" => nil, "github_repository" => nil, "visibility" => nil,
        "local" => nil, "default_base_branch" => nil, "steps" => [], "notes" => [] }
    end

    def problem(code, message)
      { "code" => code, "message" => message }
    end

    def runner_call(runner)
      yield Runner.for(runner)
    rescue Runner::Error => error
      { "created" => false, "steps" => [], "notes" => [],
        "problems" => [ problem("runner_error", "The runner could not do it: #{error.message}") ] }
    end
  end
end
