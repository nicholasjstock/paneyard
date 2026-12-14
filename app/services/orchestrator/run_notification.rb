module Orchestrator
  # The desktop notification for a job going idle or ending. Nobody watches a
  # process-backend job (no herdr pane; what Lab queues), so by default its
  # pop-up is shown without a sound. PANEYARD_UNATTENDED_NOTIFY changes that:
  # `quiet` (default), `sound` (as for any other job), or `off` (no
  # notification). Every other job keeps its sound, and so does a
  # process-backend session the operator has taken over.
  module RunNotification
    module_function

    SETTINGS = %w[quiet sound off].freeze

    def deliver(session, runner:, title:, body:, outcome:)
      sound = outcome == "done" ? "done" : "request"
      if session.run.process_backend? && !session.taken_over?
        case setting
        when "off" then return
        when "quiet" then sound = "none"
        end
      end
      runner.notify(title:, body:, sound:)
    end

    # An unknown value is read as the default.
    def setting
      value = ENV["PANEYARD_UNATTENDED_NOTIFY"].to_s.strip.downcase
      SETTINGS.include?(value) ? value : "quiet"
    end
  end
end
