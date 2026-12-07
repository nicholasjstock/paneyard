module McpTools
  class ListRunsTool < MCP::Tool
    tool_name "list_runs"
    description "List a workspace's runs, newest first, with enough state to answer \"what is happening right " \
      "now\" -- status, which agent, whether a session is live and what it is doing, branch, and parentRunId " \
      "for a follow-up (a run started from another run's branch). " \
      "Defaults to runs that are still in flight; pass includeFinished for recent history too, or runIds for " \
      "particular runs whatever their status. Defaults to the " \
      "calling run's own workspace, or the oldest registered workspace if called from outside a run; pass " \
      "workspace to target a different one."
    input_schema(
      properties: {
        workspace: { type: "string", description: "Workspace name to list runs from." },
        includeFinished: { type: "boolean", description: "Include completed, failed, and stopped runs." },
        runIds: { type: "array", items: { type: "string" }, description: "Only these runs, whatever their status (finished ones included)." },
        limit: { type: "integer", description: "Maximum runs to return (default 20)." }
      },
      required: []
    )

    def self.call(server_context:, workspace: nil, includeFinished: false, limit: 20, runIds: nil)
      target = WorkspaceResolution.resolve!(server_context:, workspace:)
      scope = target.runs
      if runIds.present?
        scope = scope.where(run_id: Array(runIds).map(&:to_s))
      elsif !includeFinished
        scope = scope.active
      end
      runs = scope.order(created_at: :desc).limit(limit.to_i.clamp(1, 100)).includes(:run_sessions, :runner).to_a
      parents = RunPresenter.parent_run_ids(runs)

      ToolResponse.structured(
        workspace: target.name,
        capacity: {
          limit: Orchestrator::RunConcurrency.limit,
          in_flight: Orchestrator::RunConcurrency.in_flight
        },
        runs: runs.map { |run| RunPresenter.summary(run, parents:) }
      )
    rescue ArgumentError => error
      ToolResponse.error(error.message)
    end
  end
end
