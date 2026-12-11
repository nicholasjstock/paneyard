module McpTools
  class JobFinishedTool < MCP::Tool
    tool_name "job_finished"
    description "End your own job. Under the default finish policy, only when the operator explicitly asks to end or close the job/session, after all requested work succeeds: " \
      "verifies the branch tip and clean worktree are merged into your base branch or fully pushed to the actual remote, then closes your session/workspace and safely reclaims the worktree " \
      "after acknowledging this call. Does not commit, push or merge. Use report_idle for ordinary pauses or review. " \
      "When your prompt says this job is authorized for an unattended local handoff, call it yourself when the task is done or cannot be done: " \
      "no push or merge is needed; it records your branch tip as the candidate, saves the artifacts, and may queue one successor. " \
      "Retries are accepted while your capability is live and return what the first call recorded; after closure it returns HTTP 401."
    input_schema(
      properties: {
        summary: { type: "string", description: "Final Markdown report of the requested work, merge or push verification (or, for a local handoff, the candidate and how it was verified), and PR URL when one was requested." },
        outcome: { type: "string", enum: RunSession::OUTCOMES, description: "Local handoff only: done (default), failed or blocked." },
        artifacts: { type: "array", items: { type: "string" }, description: "Local handoff only: more worktree-relative paths or globs to save as the run's artifacts." },
        successor: {
          type: "object", properties: { task: { type: "string" } }, required: [ "task" ],
          description: "Local handoff only, when your job allows successors: one follow-up job, in this workspace, starting from your candidate commit. Write its task as a complete brief."
        }
      },
      required: [ "summary" ]
    )

    def self.call(summary:, server_context:, outcome: "done", artifacts: nil, successor: nil)
      session = SessionAuthorization.session!(server_context:)
      raise ArgumentError, "authenticated live run session required" unless session

      recorded = Orchestrator::JobFinalization.request!(session, summary:, outcome: outcome.presence || "done", artifacts: Array(artifacts), successor:)
      response = { run_id: session.run.run_id, finalization: "accepted" }
      response[:handoff] = recorded[:handoff].except("artifact_patterns") if recorded[:handoff]
      response[:successor_run_id] = recorded[:successor] if recorded[:successor]
      server_context[:job_finalization_acknowledgment]&.store(:accepted, true)
      ToolResponse.structured(response)
    rescue ArgumentError, Orchestrator::Runner::Error => error
      ToolResponse.error(error.message)
    end
  end
end
