module McpTools
  # Where a process-backend claude session sends a permission it needs
  # (`--permission-prompt-tool mcp__paneyard__permission_prompt`,
  # Runner::SessionArgs.headless_claude_args), since nobody sees a headless
  # CLI's prompt. The question becomes a `blocked` report
  # (Orchestrator::RunIdleReport), so the operator sees it with the run's
  # other reports and is notified, and the agent is denied for now: told to
  # finish without the step if its work can be done without it, and
  # otherwise to stop, when the operator's answer arrives as its next message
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

    # A job whose work is done goes on to finish without the denied step: a
    # finishing cleanup (2026-12-12: a Lab validate's `kill ...; rm -rf ...`)
    # once left a finished job waiting for an answer until its timeout. Only
    # a job that cannot go on without it stops and waits.
    DENIAL = "Denied for now: only the operator can grant this, and they have been asked. Do not wait for an answer. " \
      "If your task can be completed without this step (a cleanup is never needed: Paneyard removes your worktree " \
      "and $TMPDIR and stops your servers when the job ends), skip it and carry on to the end: report your result " \
      "as you would have, and call `job_finished` if this job ends itself. Only if you cannot go on without it, stop " \
      "here and end your turn, saying in one or two sentences what you need it for; the operator's answer will " \
      "arrive as your next message.".freeze

    def self.call(tool_name:, server_context:, input: nil, tool_use_id: nil)
      session = SessionAuthorization.session!(server_context:)
      raise ArgumentError, "permission_prompt needs a live run session" unless session

      summary = "**Permission needed:** the agent wants to use `#{tool_name}`, which needs your approval.\n\n" \
        "```json\n#{JSON.pretty_generate(input || {}).truncate(4000)}\n```\n\n" \
        "Paneyard denied it for now, and told the agent to finish without it if it can. Answer with send_session_message or from `paneyard attach " \
        "#{session.run.run_id}` (allow it, or say what to do instead), or take the session over with `paneyard takeover " \
        "#{session.run.run_id}`."
      Orchestrator::RunIdleReport.call(run: session.run, session:, outcome: "blocked", summary:)
      MCP::Tool::Response.new([ { type: "text", text: JSON.generate("behavior" => "deny", "message" => DENIAL) } ])
    rescue ArgumentError => error
      ToolResponse.error(error.message)
    end
  end
end
