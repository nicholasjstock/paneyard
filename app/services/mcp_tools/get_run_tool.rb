module McpTools
  class GetRunTool < MCP::Tool
    tool_name "get_run"
    description "Everything known about one run: status, its session's live state, the worktree and branch it " \
      "owns, any launch error, and its checkpoint reports. Looks in the calling run's own workspace, or the " \
      "oldest registered workspace if called from outside a run; pass workspace to target a different one. " \
      "For a live process-backend session, transcriptFrom also returns `transcript`: its rendered lines from " \
      "that position on, `next` (the position to pass next time) and the agent's current status. A command " \
      "session (kind command) has `command`: its state (up or ended), exit status, port, log tail and out files; " \
      "transcriptFrom follows its log, and outFile returns one out file's content. A job in a workspace with several " \
      "repositories has `repositories`: each one's worktree in its job directory, branch, base branch and base " \
      "commit (a command session's `command.repositories`: each one's ref and commit). A local handoff has " \
      "`candidates`: [{ name, branch, commit }], one per repository with commits on its job branch, none for one " \
      "left untouched; handoff.commit stays the primary repository's."
    input_schema(
      properties: {
        runId: { type: "string" },
        workspace: { type: "string", description: "Workspace name the run belongs to." },
        transcriptFrom: {
          type: "integer",
          description: "A position in a process-backend session's transcript, or a command session's log: 0 for the " \
            "start, a previous answer's transcript.next to carry on, or negative for the last that many lines."
        },
        eventsFrom: {
          type: "integer",
          description: "A position in the session's structured events: 0 for the start, a previous answer's events.next " \
            "to carry on, or negative for the last that many events. At most 500 events per answer."
        },
        outFile: { type: "string", description: "A command session only: the path of one of its out files (command.outFiles), relative to its out directory; returned as `outFile` ({ path, bytes, content, truncated, encoding? })." }
      },
      required: %w[runId]
    )

    def self.call(runId:, server_context:, workspace: nil, transcriptFrom: nil, eventsFrom: nil, outFile: nil)
      run = WorkspaceResolution.run!(server_context:, run_id: runId, workspace:)
      # A command that ended since the reconciler last looked is shown ended.
      Orchestrator::CommandSession.refresh_and_complete!(run) if run.command?
      detail = RunPresenter.detail(run)
      if outFile.present?
        raise ArgumentError, "outFile is for a command session" unless run.command?

        detail[:out_file] = Orchestrator::CommandSession.out_file(run, outFile)
      end
      detail[:transcript] = RunPresenter.transcript(run, from: transcriptFrom) unless transcriptFrom.nil?
      detail[:events] = RunPresenter.events(run, from: eventsFrom) unless eventsFrom.nil?

      ToolResponse.structured(detail.compact)
    rescue ArgumentError => error
      ToolResponse.error(error.message)
    end
  end
end
