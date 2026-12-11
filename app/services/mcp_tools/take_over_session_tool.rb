module McpTools
  # `paneyard takeover <run>` (the plugin CLI, or /takeover in `paneyard attach`): the operator takes a live
  # process-backend session over in their own terminal.
  # Orchestrator::RunSessionRunner.take_over! stops its headless process and
  # answers with the interactive command that resumes its conversation, which
  # the CLI then runs in the operator's terminal.
  #
  # Admin-only: taking a session from its agent is the operator's call, like
  # closing it.
  class TakeOverSessionTool < MCP::Tool
    tool_name "take_over_session"
    description "Take over a run's live process-backend session: stops its headless agent process and returns the " \
      "interactive command (cwd, command, args) that resumes the same conversation, for the operator to run in their " \
      "own terminal. The session stays open, marked as taken over, until close_session. A herdr session cannot be " \
      "taken over (attach to it with herdr). Only when the operator asks. workspace is required."
    input_schema(
      properties: {
        runId: { type: "string" },
        workspace: { type: "string", description: "Workspace name the run belongs to." }
      },
      required: %w[runId workspace]
    )

    def self.call(runId:, workspace:, server_context:)
      run = WorkspaceResolution.run!(server_context:, run_id: runId, workspace:)
      session = run.live_session
      return ToolResponse.error("Run #{run.run_id} has no live session.", code: "no_live_session") unless session

      taken = Orchestrator::RunSessionRunner.take_over!(session)
      ToolResponse.structured(
        run_id: run.run_id, runner: run.runner.name, taken_over_at: session.taken_over_at.iso8601,
        cwd: taken.fetch("cwd"), command: taken.fetch("command"), args: taken.fetch("args"), cli_session_id: taken.fetch("cli_session_id")
      )
    rescue Orchestrator::Runner::Error, Orchestrator::RunSessionRunner::Error => error
      ToolResponse.error(error.message, code: "not_taken_over")
    rescue ArgumentError => error
      ToolResponse.error(error.message)
    end
  end
end
