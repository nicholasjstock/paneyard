module McpTools
  class ListWorkspacesTool < MCP::Tool
    tool_name "list_workspaces"
    description "List every registered workspace -- the names queue_run, list_runs, and get_run accept as " \
      "workspace -- with its repository checkout, the branch jobs start from by default, and how many runs it has " \
      "in flight. Match repositoryPath against the repository you are working in (its main checkout, if you are " \
      "in a linked worktree) to find the workspace for \"this repo\"; if none matches, that repository is not " \
      "registered, and register_workspace (where offered) adds it; create_workspace sets up and registers a project (new, local only, or only on GitHub) when the operator asks for that. isDefault marks the workspace list_runs " \
      "and get_run fall back to when called from outside a run with no workspace argument; queue_run never does. " \
      "lobby is the workspace's open lobby (the operator's integration session on its checkout), with the branch " \
      "it is on and whether its agent is still live, or null. repositoryPath is the checkout on the local runner " \
      "(this orchestrator's machine), null when it has none yet; originUrl is the repository other machines clone. " \
      "runners lists the machines (list_runners) a job of the workspace can run on: each with repositoryPath, its " \
      "checkout there, or null with checkedOut false when that runner will clone the repository into its projects " \
      "directory when a job first needs it. repositories lists the workspace's repositories, primary first (the one " \
      "repositoryPath and defaultBaseBranch describe): each with name, repositoryPath, defaultBaseBranch, originUrl and " \
      "checkouts by runner. With more than one, every job gets a worktree of each, at <job directory>/<name>; " \
      "register_workspace's addTo or update_workspace adds one."
    input_schema(properties: {}, required: [])

    def self.call(server_context:)
      default = Workspace.default
      active_counts = Run.active.group(:workspace_id).count

      ToolResponse.structured(
        workspaces: Workspace.order(:created_at).map do |workspace|
          present(workspace, default:, active_runs: active_counts.fetch(workspace.id, 0))
        end
      )
    end

    # One workspace as this tool lists it; create_workspace returns its new
    # one the same way.
    def self.present(workspace, default: Workspace.default, active_runs: workspace.runs.active.count)
      {
        id: workspace.id,
        name: workspace.name,
        repository_path: workspace.repository_path,
        origin_url: workspace.origin_url,
        default_base_branch: workspace.default_base_branch,
        layout_yaml: workspace.layout,
        default_layout_yaml: Orchestrator::WorkspaceLayout::DEFAULT_YAML,
        is_default: workspace == default,
        active_runs:,
        lobby: lobby(workspace),
        runners: runners(workspace),
        repositories: repositories(workspace)
      }
    end

    # Every repository of the workspace, primary first: its name (a job's
    # <job directory>/<name>), its checkout on the local runner, its default
    # base branch and origin, and its checkout on each runner that has one.
    def self.repositories(workspace)
      runners = RegisteredRunner.all.index_by(&:id)
      workspace.repository_list.map do |repository|
        name = repository.fetch("name")
        checkouts =
          if repository["primary"]
            workspace.checkouts.to_h { |checkout| [ checkout.runner.name, checkout.repository_path ] }
          else
            workspace.extra_repository(name).fetch("checkouts", {}).filter_map { |id, path| [ runners[id.to_i]&.name, path ] if runners[id.to_i] }.to_h
          end
        { name:, primary: repository["primary"], repository_path: workspace.repository_checkout_path(name),
          default_base_branch: repository["default_base_branch"], origin_url: repository["origin_url"], checkouts: }
      end
    end

    # Each runner a run of the workspace can go on (queue_run's runner), local
    # first: the repository's path on that machine, or nil when it clones one
    # at launch.
    def self.runners(workspace)
      Orchestrator::RunRunner.candidates(workspace).map do |runner|
        path = workspace.checkout_path(runner)
        { name: runner.name, kind: runner.kind, repository_path: path, checked_out: !path.nil? }
      end
    end

    def self.lobby(workspace)
      status = Orchestrator::LobbyOpen.status(workspace)
      return unless status

      lobby = status.fetch(:lobby)
      { branch: lobby.branch, herdr_workspace: lobby.herdr_workspace_id, driver: lobby.driver, model: lobby.model,
        live: status.fetch(:live) }
    end
  end
end
