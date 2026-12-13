require "time"

module Orchestrator
  module Runner
    # Provider-specific observations stay on the machine that owns the login.
    # Cache only the normalized counters, including when the provider is down.
    module SubscriptionUsage
      module_function

      CACHE_FOR = 90.seconds
      WINDOWS = { 5.hours.to_i => "five-hour", 1.week.to_i => "weekly" }.freeze
      LOCK = Mutex.new

      def read(driver)
        LOCK.synchronize do
          Rails.cache.fetch("runner/subscription-usage/#{driver}", expires_in: CACHE_FOR) do
            env = ShellEnvironment.for(HerdrSessions.session_env)
            windows = case driver
            when "claude" then ClaudeSubscriptionUsage.windows(env)
            when "codex" then CodexSubscriptionUsage.windows(env)
            end
            { "observedAt" => Time.current.iso8601, "windows" => windows } if windows.present?
          end
        end
      end

      def window(percent, reset, duration)
        return unless percent.is_a?(Numeric) && percent.finite? && duration.is_a?(Integer) && duration.positive?

        now = Time.current
        # A provider can report an unused window that has not started yet.
        return unless reset ? reset > now && reset <= now + duration + 10.seconds : percent.zero?

        {
          "id" => WINDOWS.fetch(duration) { "#{duration}s" },
          "usedFraction" => (percent / 100.0).clamp(0, 1),
          "resetAt" => reset&.utc&.iso8601,
          "durationSeconds" => duration
        }
      end
    end
  end
end
