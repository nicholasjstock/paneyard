module McpTools
  # The daemon's own account observation. It is intentionally admin-only.
  class GetSubscriptionUsageTool < MCP::Tool
    tool_name "get_subscription_usage"
    description "Read subscription usage and reset times from this machine's signed-in agent CLI."
    input_schema(properties: { driver: { type: "string", enum: Run::LAUNCHER_VARIANTS } }, required: %w[driver])

    def self.call(driver:, server_context:)
      return ToolResponse.error("Choose claude or codex.") unless Run::LAUNCHER_VARIANTS.include?(driver)

      usage = Orchestrator::Runner.for(nil).subscription_usage(driver)
      return ToolResponse.structured(usage) if usage

      ToolResponse.error("No subscription usage is available for #{driver} on this machine.", code: "subscription_usage_unavailable")
    end
  end
end
