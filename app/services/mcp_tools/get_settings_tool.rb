module McpTools
  # The operator's settings (Setting), as update_settings sets them, and the
  # local runner's projects directory (RegisteredRunner#clone_projects_dir).
  # Admin-only, like update_settings.
  class GetSettingsTool < MCP::Tool
    tool_name "get_settings"
    description "Show Paneyard's operator settings: projectsDir, the local runner's projects directory, where " \
      "create_workspace puts a project when given no path and where this machine clones a workspace it has no " \
      "checkout of (projectsDirSource says where it comes from: env, PANEYARD_PROJECTS_DIR in the plugin's .env, " \
      "which update_settings cannot change; setting, saved by update_settings; or default, ~/Source); and " \
      "defaultGithubOwner, the GitHub user or organization create_workspace uses when given no owner (null: the " \
      "logged-in gh user); defaultBackend, the session backend setting for jobs that name none (null: the machine's default), " \
      "effectiveDefaultBackend, the backend such a job gets on the local runner, with defaultBackendSource (setting, or " \
      "machine: herdr where herdr answers, process where it is not installed or not running) and defaultBackendReason; and " \
      "workspaceBackends, the workspaces whose own default overrides it. A remote runner's projects directory is its " \
      "own (list_runners). update_settings changes them. herdr says whether this machine's herdr answers " \
      "({available, reason}): without it, lobbies, layouts, headless jobs and herdr-backend jobs are refused, and a " \
      "job needs backend process."
    input_schema(properties: {}, required: [])

    def self.call(server_context:)
      ToolResponse.structured(present.merge(herdr: Orchestrator::HerdrAvailability.for(RegisteredRunner.local)))
    end

    def self.present
      local = RegisteredRunner.local
      backend = Orchestrator::SessionBackend.instance_default(local)
      { projects_dir: local.clone_projects_dir, projects_dir_source: local.projects_dir_source, **Setting.to_h.symbolize_keys,
        effective_default_backend: backend[:backend], default_backend_source: backend[:source], default_backend_reason: backend[:reason],
        workspace_backends: Workspace.where.not(default_backend: nil).order(:name).pluck(:name, :default_backend)
          .map { |name, backend| { workspace: name, backend: } } }
    end
  end
end
