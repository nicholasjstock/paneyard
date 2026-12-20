module McpTools
  # Where a process-backend claude session sends a permission it needs
  # (`--permission-prompt-tool mcp__paneyard__permission_prompt`,
  # Runner::SessionArgs.headless_claude_args), since nobody sees a headless
  # CLI's prompt. The answer is claude's permission-prompt-tool contract: a
  # JSON text `{"behavior": "allow"|"deny", ...}`.
  #
  # A session Paneyard launched in bypassPermissions mode
  # (RunSession#bypass_permissions?) is allowed, with its input unchanged:
  # the operator already chose "don't ask", yet claude still sends some
  # commands here (an `rm -rf "$D"`, a long `git diff`), and denying them
  # once ended jobs as blocked. Nothing is reported and the run's state is
  # left alone; the question is kept in run_sessions.allowed_permissions,
  # which get_run shows.
  #
  # Any other session is denied for now. The question is a note on the run
  # (run_sessions.denied_permissions, shown by get_run), not a report: the
  # session is not idle, so its status, outcome and run are left alone and
  # nothing is notified. The agent is told to finish without the step if its
  # work can be done without it, and otherwise to stop. Only if it then stops
  # without finishing is the run reported `blocked`, with the denied question
  # (RunSessionRunner.report_denied_stop!); the operator's answer arrives as
  # its next message (send_session_message), or they take the session over
  # (`paneyard takeover`).
  #
  # Run-session-only, like report_idle: it acts for the calling session.
  class PermissionPromptTool < MCP::Tool
    tool_name "permission_prompt"
    description "Paneyard's permission prompt for a headless session: called by the CLI itself when a tool needs " \
      "permission. A session launched with permissions bypassed is allowed; any other is denied for now, the " \
      "question kept as a note on the run (reported blocked only if the session then stops without finishing). " \
      "Not for calling directly."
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

      shown_input = JSON.pretty_generate(input || {}).truncate(4000)
      if session.bypass_permissions?
        session.record_allowed_permission!(tool_name:, input: shown_input)
        return answer("behavior" => "allow", "updatedInput" => input || {})
      end

      session.record_denied_permission!(tool_name:, input: shown_input)
      answer("behavior" => "deny", "message" => DENIAL)
    rescue ArgumentError => error
      ToolResponse.error(error.message)
    end

    def self.answer(decision)
      MCP::Tool::Response.new([ { type: "text", text: JSON.generate(decision) } ])
    end
    private_class_method :answer
  end
end
