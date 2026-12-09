module Orchestrator
  # The whole MCP surface a run session gets. One flat tool set, because
  # there are no roles any more -- a session does the entire job, so it needs
  # everything or nothing.
  #
  # This is deliberately small (down from thirty). Anything a real
  # interactive CLI can already do for itself -- reading files, running
  # commands, editing code, starting a dev server -- is its own business now
  # that it runs with full access to its own worktree. What remains is only
  # what Rails alone knows or owns: how the run reports its result,
  # workspace-scoped env vars a future run's process needs, and
  # queuing/inspecting runs (shared with AdminMcpServer,
  # since a session spinning off follow-up work or checking a sibling run is
  # the same operation an external MCP client does through /mcp/admin), and
  # passing a message the operator asked for on to a sibling run's session
  # (send_session_message, also shared).
  module RunMcpServer
    module_function

    TOOLS = [
      ::McpTools::ReportIdleTool,
      ::McpTools::JobFinishedTool,
      ::McpTools::QueueRunTool,
      ::McpTools::ListRunsTool,
      ::McpTools::GetRunTool,
      ::McpTools::ListWorkspacesTool,
      ::McpTools::SendSessionMessageTool,
      # A process-backend claude's --permission-prompt-tool (headless only).
      ::McpTools::PermissionPromptTool
    ].freeze

    # Belt and braces: clients that surface server instructions (Claude Code
    # does) get a one-paragraph map. The lifecycle itself lives in RunPrompt,
    # because not every driver is known to show these.
    INSTRUCTIONS = "Orchestrator tools for an agent session. Call report_idle every time you stop working; " \
      "call job_finished only when explicitly asked to end your job, after completing requested work and a verified merge or push. The " \
      "others are optional, e.g. queue_run / list_runs / get_run / list_workspaces for other jobs, and " \
      "send_session_message to pass something on to another run's session, only when the operator asks you to. Files, shell " \
      "and git are yours to do directly; there are no tools for them.".freeze

    def build(server_context:)
      MCP::Server.new(
        name: "paneyard",
        title: "Paneyard Run",
        version: "0.1.0",
        instructions: INSTRUCTIONS,
        server_context:,
        tools: TOOLS
      )
    end
  end
end
