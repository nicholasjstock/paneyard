module McpTools
  # Where a process-backend claude session sends a permission it needs
  # (`--permission-prompt-tool mcp__paneyard__permission_prompt`,
  # Runner::SessionArgs.headless_claude_args), since nobody sees a headless
  # CLI's prompt. The question becomes a `blocked` report
  # (Orchestrator::RunIdleReport), so the operator sees it with the run's
  # other reports and is notified, and the agent is denied for now and told
  # to stop: the operator's answer arrives as its next message
  # (send_session_message), or they take the session over (`paneyard takeover`).
  #
  # The answer is claude's permission-prompt-tool contract: a JSON text
  # `{"behavior": "allow"|"deny", ...}`. It never allows: granting a
  # permission is the operator's, and they can only do it by answering.
  #
  # Run-session-only, like report_idle: it reports for the calling session.
  class PermissionPromptTool < MCP::Tool
    tool_name "permission_prompt"
    description "Paneyard's permission prompt for a headless session: called by the CLI itself when a tool needs " \
      "permission. It reports the run as blocked with the question and denies the tool for now; the operator's answer " \
      "arrives as your next message. Not for calling directly."
    input_schema(
      properties: {
        tool_name: { type: "string" },
        input: { type: "object" },
        tool_use_id: { type: "string" }
      },
      required: %w[tool_name]
    )

    DENIAL = "Paneyard asked the operator for this permission; nobody can grant it while you wait. Stop here and end " \
      "your turn: say in one or two sentences what you need it for. The operator's answer will arrive as your next message.".freeze

    def self.call(tool_name:, server_context:, input: nil, tool_use_id: nil)
      session = SessionAuthorization.session!(server_context:)
      raise ArgumentError, "permission_prompt needs a live run session" unless session

      summary = "**Permission needed:** the agent wants to use `#{tool_name}`, which needs your approval.\n\n" \
        "```json\n#{JSON.pretty_generate(input || {}).truncate(4000)}\n```\n\n" \
        "Paneyard denied it for now. Answer with send_session_message or from `paneyard attach " \
        "#{session.run.run_id}` (allow it, or say what to do instead), or take the session over with `paneyard takeover " \
        "#{session.run.run_id}`."
      Orchestrator::RunIdleReport.call(run: session.run, session:, outcome: "blocked", summary:)
      MCP::Tool::Response.new([ { type: "text", text: JSON.generate("behavior" => "deny", "message" => DENIAL) } ])
    rescue ArgumentError => error
      ToolResponse.error(error.message)
    end
  end
end
