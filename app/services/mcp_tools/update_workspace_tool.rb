module McpTools
  # Admin-only: which repositories a workspace holds (docs/multi-repository.md)
  # decides what every future job of it gets full access to, so it is the
  # operator's call, as registering a workspace is.
  class UpdateWorkspaceTool < MCP::Tool
    tool_name "update_workspace"
    description "Change which repositories a registered workspace holds. A workspace may hold several: an ordered " \
      "list, its first (primary) repository the one it was registered with, and each job queued in it gets one job " \
      "directory with a worktree of every repository at <job directory>/<name>. addRepository adds an existing git " \
      "checkout as another repository, checked as register_workspace checks one (a git checkout with a local default " \
      "branch and an origin, not another workspace's), under name (default: its directory's), unique in the " \
      "workspace; with the name of one it already has, it records that repository's checkout on runner instead. " \
      "removeRepository takes one out (never the primary, and not while a queued or running job uses it); nothing " \
      "on disk changes. Jobs already queued keep the repositories they were queued with. Returns the workspace as " \
      "list_workspaces shows it."
    input_schema(
      properties: {
        workspace: { type: "string", description: "Registered workspace name." },
        addRepository: {
          type: "object",
          properties: {
            path: { type: "string", description: "Absolute path (~ allowed) of the checkout, or a directory in it." },
            name: { type: "string", description: "Short name (letters, digits, . _ -), unique in the workspace: the job directory's <name>/. Default: the checkout's directory name." },
            defaultBaseBranch: { type: "string", description: "Local branch its jobs' worktrees start from by default. Default: the repository's own default branch." },
            runner: { type: "string", description: "The runner (machine) path is on, from list_runners. Defaults to the local runner." }
          },
          required: %w[path]
        },
        removeRepository: { type: "string", description: "Name of a repository to take out of the workspace." }
      },
      required: %w[workspace]
    )

    def self.call(workspace:, server_context:, addRepository: nil, removeRepository: nil)
      target = Workspace.find_by(name: workspace.to_s.strip)
      return ToolResponse.error("No workspace named #{workspace.inspect}.", code: "workspace_not_found") unless target
      raise ArgumentError, "pass addRepository or removeRepository" if addRepository.blank? && removeRepository.blank?

      Orchestrator::WorkspaceRegistration.remove_repository(target, removeRepository.to_s.strip) if removeRepository.present?
      if addRepository.present?
        add = addRepository.to_h.transform_keys(&:to_s)
        added, result = Orchestrator::WorkspaceRegistration.add_repository(
          target, path: add["path"].to_s, name: add["name"].to_s.strip.presence,
          default_base_branch: add["defaultBaseBranch"].to_s.strip.presence, runner: Orchestrator::RunRunner.named!(add["runner"])
        )
        unless added
          problems = result.fetch("problems")
          return ToolResponse.error(
            "Nothing was added. Fix these and call update_workspace again:\n" +
              problems.each_with_index.map { |problem, index| "#{index + 1}. #{problem.fetch('message')}" }.join("\n"),
            code: "workspace_invalid", problems:
          )
        end
      end

      ToolResponse.structured(ListWorkspacesTool.present(target.reload))
    rescue Orchestrator::RunRunner::Invalid => error
      ToolResponse.error(error.message, code: "runner_invalid")
    rescue ArgumentError, ActiveRecord::RecordInvalid => error
      ToolResponse.error(error.message)
    end
  end
end
