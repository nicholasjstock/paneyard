module McpTools
  # The runner registry (RegisteredRunner): the machines a run can be queued
  # on, as queue_run's runner names them. Admin-only: which machine a job runs
  # on is the operator's call, and the herdr plugin's queue popup offers these.
  class ListRunnersTool < MCP::Tool
    tool_name "list_runners"
    description "List the runners (machines) runs can be queued on, by the names queue_run accepts as runner: " \
      "kind (local is this orchestrator's own machine), url, maxConcurrentRuns (its own cap beside the global one; " \
      "null: only the global cap), how many runs hold a slot on it, the workspaces checked out there, projectsDir " \
      "(where it clones a workspace it has no checkout of when a job needs one there; null: it clones none), and " \
      "whether it is reachable; and herdr, one {runner, available, reason} per runner, whether that runner's herdr answers (" \
      "available null: unknown). A runner without herdr takes only backend process jobs."
    input_schema(properties: {}, required: [])

    def self.call(server_context:)
      in_flight = Orchestrator::RunConcurrency.in_flight_by_runner
      local = RegisteredRunner.local
      checked_out = WorkspaceCheckout.joins(:workspace).order("workspaces.name").pluck(:runner_id, "workspaces.name")
        .group_by(&:first).transform_values { |rows| rows.map(&:last) }

      herdr = []
      runners = RegisteredRunner.order(:name).sort_by { |runner| runner == local ? 0 : 1 }.map do |runner|
        workspaces = checked_out.fetch(runner.id, [])
        reachable = reachability(runner)
        # Not asked of a runner that did not answer ping: unknown, at no
        # second timeout's cost.
        herdr << { runner: runner.name, **(reachable[:reachable] ? Orchestrator::HerdrAvailability.for(runner) : { available: nil }) }
        {
          name: runner.name,
          kind: runner.kind,
          url: runner.url,
          max_concurrent_runs: runner.max_concurrent_runs,
          projects_dir: runner.clone_projects_dir,
          in_flight: in_flight.fetch(runner.id, 0),
          workspaces:,
          **reachable
        }
      end
      ToolResponse.structured(
        capacity: { limit: Orchestrator::RunConcurrency.limit, in_flight: in_flight.values.sum },
        runners:,
        herdr:
      )
    end

    # The local runner is this process. Another is reachable if it answers a
    # ping (Runner::Remote: a short timeout, so a machine that is off costs
    # seconds, not the listing).
    def self.reachability(runner)
      return { reachable: true } if runner.local?

      Orchestrator::Runner.for(runner).ping
      { reachable: true }
    rescue Orchestrator::Runner::Error => error
      { reachable: false, unreachable_reason: error.message }
    end
  end
end
