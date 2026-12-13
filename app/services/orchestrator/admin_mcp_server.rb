module Orchestrator
  # The MCP surface a local, non-run MCP client gets -- principally an
  # operator's own everyday Claude Code session, registered as a remote MCP
  # server so they can queue and inspect runs from their coding agent.
  # Reuses the exact tool classes RunMcpServer also carries: queuing a run
  # or asking what's running is the same operation regardless of who is
  # asking, and McpTools::WorkspaceResolution is what lets the same tool
  # code serve a caller with no run of its own (falls back to the oldest
  # registered workspace, or an explicit `workspace:` argument).
  #
  # register_workspace, register_runner, create_workspace, get_settings,
  # update_settings, update_workspace_layout, update_workspace, list_runners, close_session,
  # reopen_session, move_run, cancel_run, update_run_dependencies and
  # open_lobby are the tools only this endpoint has beyond ping: changing what
  # Paneyard manages or what panes a run starts, ending a session or bringing
  # one back, moving a run to another machine, taking a queued run out of the
  # queue, letting a run start
  # without the work it was queued after, starting a new project (which makes
  # a GitHub repository) or where projects go, or switching the operator's own
  # checkout for their lobby, is the operator's decision, while a run session
  # works inside the workspace it was given.
  module AdminMcpServer
    module_function

    TOOLS = [
      ::McpTools::PingTool,
      ::McpTools::QueueRunTool,
      ::McpTools::ListRunsTool,
      ::McpTools::GetRunTool,
      ::McpTools::ListWorkspacesTool,
      ::McpTools::ListModelsTool,
      ::McpTools::GetSubscriptionUsageTool,
      ::McpTools::ListRunnersTool,
      ::McpTools::RegisterWorkspaceTool,
      ::McpTools::RegisterRunnerTool,
      ::McpTools::CreateWorkspaceTool,
      ::McpTools::GetSettingsTool,
      ::McpTools::UpdateSettingsTool,
      ::McpTools::UpdateWorkspaceLayoutTool,
      ::McpTools::UpdateWorkspaceTool,
      ::McpTools::CloseSessionTool,
      ::McpTools::TakeOverSessionTool,
      ::McpTools::ReopenSessionTool,
      ::McpTools::MoveRunTool,
      ::McpTools::CancelRunTool,
      ::McpTools::UpdateRunDependenciesTool,
      ::McpTools::OpenLobbyTool,
      ::McpTools::SendSessionMessageTool
    ].freeze

    # Clients that surface server instructions (Claude Code does) get the one
    # workflow that is easy to get wrong from outside a run: which workspace.
    INSTRUCTIONS = "Paneyard queues jobs for agent sessions, each in its own worktree of a registered workspace's " \
      "repository. To queue a job for the repository you are working in: call list_workspaces and find the " \
      "workspace whose repositoryPath is that repository (its main checkout, if you are in a linked worktree); if " \
      "there is none, call register_workspace with path set to the repository's directory and follow any fixes it " \
      "returns before calling it again; then call queue_run with that workspace. queue_run always needs workspace " \
      "from here. Pass baseBranch as the branch you have checked out (git branch --show-current) unless the " \
      "operator names another: the job starts from it and merges back into it. Leave it out only on a detached " \
      "HEAD, or when queueing into a workspace other than the repository you are in, and the job starts from the " \
      "workspace's defaultBaseBranch. When the operator asks to start a new project, or to set up one that is " \
      "not ready yet (a local directory or repository with no GitHub repository, or a GitHub repository not cloned " \
      "here), call create_workspace with its name (or path): it does only the missing steps -- directory, git " \
      "repository on main, GitHub repository, clone, push -- registers the workspace and returns it, ready for " \
      "queue_run. It is not a job: it finishes in seconds, so never queue a job to create a workspace. Call it " \
      "first, then queue every job into the new workspace; when one job must build on another's work there (scaffold " \
      "first, then the feature), queue both there and give the later one after: [the earlier runId]. Only do this " \
      "when asked. New projects go in the runner's projects directory (get_settings; update_settings changes it " \
      "when the operator says so); pass path only when the " \
      "operator names another place. Pass driver as the agent CLI you are " \
      "(claude or codex), and model as the model id you are running on if you know it, unless the operator names " \
      "others. When one job must build on another's work, queue it with after: [that job's runId] rather than " \
      "asking the operator to merge them in order; it waits, holding no slot, until that work is merged into the " \
      "shared baseBranch. A workspace's lobby (open_lobby) is the operator's own integration session on its " \
      "checkout; open one only when the operator asks. Pass runner to queue_run only when the operator names a " \
      "machine to run a job on (list_runners lists them); otherwise leave it out. A runner with no checkout of " \
      "the workspace clones it into its projects directory when the job starts there. When a repository is only " \
      "on another machine, register_workspace takes that machine's runner and its path there. Move a run to another runner " \
      "(move_run) only when the operator asks. When the operator asks you to pass something on to a " \
      "running job (\"send run X this finding\"), call send_session_message with its workspace and runId: it " \
      "types the message into that job's session; do not use it on your own initiative. To run a command with no " \
      "agent -- tests, a benchmark, a check, a server to preview -- in a clean checkout at a commit, queue_run with " \
      "kind command, command (a shell string) and ref (a branch, commit or refs/pull/N/head; default baseBranch), " \
      "env, and port: true for a server (a free port in $PORT; get_run shows it). It writes result files to " \
      "$PANEYARD_OUT, ends with its exit status and log tail (get_run's command; outFile reads a result file), " \
      "and cancel_run stops it; it takes no agent slot. This is how Lab runs checks, benchmarks, serve checks and " \
      "previews. A workspace may hold several repositories (list_workspaces' repositories): a job queued there gets " \
      "a worktree of every one in one job directory, so a change that spans them is one job, not one per " \
      "repository; baseBranch may then be { repository name: branch }.".freeze

    def build
      MCP::Server.new(
        name: "paneyard-admin",
        title: "Paneyard Admin",
        version: "0.1.0",
        instructions: INSTRUCTIONS,
        server_context: {},
        tools: TOOLS
      )
    end
  end
end
