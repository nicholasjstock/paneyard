module Orchestrator
  module Runner
    # Claude Code starting while another session on the machine is rewriting
    # its shared .claude.json reads the file half-written, and stops at
    # startup. The file is valid again a second later (2026-12-11: two herdr
    # launches failed as "never became ready" on this; the same jobs started
    # again worked), so a launch that recognises it starts the CLI once more
    # (SessionLauncher#launch for a pane, Runner::Process.launch for claude -p).
    #
    # Everything that recognises it is here, against samples kept in
    # spec/fixtures/files/claude_config_error_*. Nothing here or in its callers
    # ever reads, repairs or writes a Claude settings file.
    module ClaudeConfigError
      module_function

      FAILURE = "Claude Code could not read its settings file (.claude.json was not valid JSON when it started)".freeze
      TWICE = "#{FAILURE}, twice".freeze

      # How long after the CLI stopped before it is started again: the other
      # session's write takes well under a second.
      RETRY_DELAY_SECONDS = 2

      # The interactive CLI's blocking prompt (claude 2.1.345, confirmed in a
      # throwaway HOME):
      #
      #   Configuration error
      #   <path>/.claude.json isn't valid JSON.
      #   > 1. Exit and fix manually
      #     2. Reset to default configuration
      #   enter to confirm · esc to cancel
      TITLE = "Configuration error".freeze
      DETAILS = [ "isn't valid JSON", "is corrupted" ].freeze

      # The one key sent to leave that prompt. Escape is the prompt's own
      # "cancel", which exits the CLI exactly as option 1 ("Exit and fix
      # manually") does: confirmed against claude 2.1.345 in a throwaway HOME
      # -- it exited with status 1 and left the .claude.json as it was. It is
      # not a selection key, so unlike Enter (which confirms whatever is
      # highlighted), a digit, or an arrow, it cannot choose option 2, "Reset
      # to default configuration", which would overwrite the operator's real
      # settings. `esc` is herdr's canonical name for it.
      EXIT_KEYS = [ "esc" ].freeze

      # The prompt's own options and footer, which a prompt that is showing
      # ends with.
      OPTIONS = [ "Exit and fix manually", "Reset to default configuration" ].freeze
      FOOTER = "esc to cancel".freeze

      # Whether the pane is sitting on that prompt now: its text ends with
      # the prompt itself -- the title, then both options, then the footer as
      # the last line -- and says "isn't valid JSON" or "is corrupted". The
      # words alone are not enough: a resumed conversation that talks about
      # this prompt shows all of them, quoted, above claude's input box (2026-12-11,
      # reproduced with claude 2.1.345 --resume), and an old prompt stays in
      # the scrollback above the shell after the CLI exits.
      def screen?(text)
        text = text.to_s.rstrip
        title = text.rindex(TITLE)
        return false unless title && text.lines.last.to_s.include?(FOOTER)

        prompt = text[title..]
        OPTIONS.all? { |option| prompt.include?(option) } && DETAILS.any? { |detail| text.include?(detail) }
      end

      # `claude -p` cannot prompt: it exits 1, after a stream-json `result`
      # event with startup_failure_reason "config_file_invalid" (confirmed
      # against claude 2.1.345 in a throwaway HOME) and "Configuration error
      # in <path>/.claude.json: ..." on stderr -- the stderr line is the only
      # sign from a version without that field. Only the global .claude.json
      # counts: an invalid settings.json is not fixed by starting again.
      def headless?(result_event: nil, stderr: nil)
        if result_event && result_event["startup_failure_reason"] == "config_file_invalid"
          path = result_event.dig("invalid_config_file", "path")
          return path.nil? || File.basename(path) == ".claude.json"
        end
        stderr.to_s.match?(/#{TITLE} in \S*\.claude\.json\b/o)
      end
    end
  end
end
