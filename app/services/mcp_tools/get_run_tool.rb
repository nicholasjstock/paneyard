module McpTools
  class GetRunTool < MCP::Tool
    tool_name "get_run"
    description "Everything known about one run: status, its session's live state, the worktree and branch it " \
      "owns, any launch error, and its checkpoint reports. Looks in the calling run's own workspace, or the " \
      "oldest registered workspace if called from outside a run; pass workspace to target a different one. " \
      "For a live process-backend session, transcriptFrom also returns `transcript`: its rendered lines from " \
      "that position on, `next` (the position to pass next time) and the agent's current status."
    input_schema(
      properties: {
        runId: { type: "string" },
        workspace: { type: "string", description: "Workspace name the run belongs to." },
        transcriptFrom: {
          type: "integer",
          description: "A position in a process-backend session's transcript: 0 for the start, a previous answer's " \
            "transcript.next to carry on, or negative for the last that many lines."
        }
      },
      required: %w[runId]
    )

    def self.call(runId:, server_context:, workspace: nil, transcriptFrom: nil)
      run = WorkspaceResolution.run!(server_context:, run_id: runId, workspace:)
      detail = RunPresenter.detail(run)
      detail[:transcript] = RunPresenter.transcript(run, from: transcriptFrom) unless transcriptFrom.nil?

      ToolResponse.structured(detail.compact)
    rescue ArgumentError => error
      ToolResponse.error(error.message)
    end
  end
end
