module Orchestrator
  # Whether a runner's herdr answers, for the MCP tools that need herdr
  # (docs/process-backend.md, "Without herdr"): they refuse with a plain
  # reason and what to do instead rather than let a herdr socket error
  # through, and get_settings / list_runners show it so a client can tell
  # which features apply.
  #
  # Asked of the runner (Runner#herdr_status) each time, never cached: herdr
  # can be started or stopped at any moment, and the answer is a socket
  # connect.
  module HerdrAvailability
    module_function

    # { available: true }, { available: false, reason: }, or, when the
    # runner itself did not answer or predates herdr_status,
    # { available: nil, reason: } -- unknown, which nothing refuses on.
    def for(runner = nil)
      status = Runner.for(runner).herdr_status
      { available: status["available"] == true, reason: status["reason"] }.compact
    rescue Runner::Error => error
      { available: nil, reason: "could not ask runner: #{error.message}" }
    end

    def absent?(runner = nil)
      self.for(runner)[:available] == false
    end

    # The refusal when herdr is known to be absent on `runner`, else nil.
    # `feature` names what was asked for; `instead` is what to do.
    def refusal(feature, instead:, runner: nil)
      status = self.for(runner)
      return unless status[:available] == false

      where = runner.nil? || (runner.respond_to?(:local?) && runner.local?) ? "this machine" : "runner #{runner.name}"
      "#{feature} needs herdr, and herdr is not reachable on #{where} (#{status[:reason]}). #{instead}"
    end

    # The refusal for a herdr-only feature asked of a process-backend run.
    def process_refusal(feature, run_id:, instead:)
      "#{feature} needs herdr, and run #{run_id} uses the process backend, which has no herdr. #{instead}"
    end

    # What a client can use without herdr: one sentence, shared by the
    # refusals so they point the same way.
    WITHOUT_HERDR = "Without herdr, queue jobs with backend process (or set defaultBackend process with " \
      "update_settings), read a job's transcriptTail with get_run, talk to it with send_session_message, watch and " \
      "message it from a terminal with `paneyard attach <run>`, and take it over with `paneyard takeover <run>`.".freeze
  end
end
