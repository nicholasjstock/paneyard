require "digest"
require "net/http"
require "timeout"

module Orchestrator
  module Runner
    module ClaudeSubscriptionUsage
      module_function

      ENDPOINT = URI("https://api.anthropic.com/api/oauth/usage").freeze
      PERIODS = { "five_hour" => 5.hours.to_i, "seven_day" => 1.week.to_i }.freeze
      TIMEOUT = 4

      def windows(env)
        token = access_token(env)
        return if token.blank?

        usage = account_usage(token)
        return unless usage.is_a?(Hash)

        PERIODS.filter_map do |key, duration|
          value = usage[key]
          next unless value.is_a?(Hash)

          percent = value["utilization_precise"] || value["utilization"]
          reset = Time.iso8601(value["resets_at"].to_s) if value["resets_at"]
          SubscriptionUsage.window(percent, reset, duration)
        rescue ArgumentError
          nil
        end
      rescue JSON::ParserError, TypeError, KeyError, IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError
        nil
      end

      def access_token(env)
        # These settings select billing other than the local subscription.
        return if %w[ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY].any? { |key| env[key].present? }
        return env["CLAUDE_CODE_OAUTH_TOKEN"] if env["CLAUDE_CODE_OAUTH_TOKEN"].present?

        default_dir = File.expand_path("~/.claude")
        directory = File.expand_path(env["CLAUDE_SECURESTORAGE_CONFIG_DIR"].presence || env["CLAUDE_CONFIG_DIR"].presence || default_dir)
        credentials = mac_keychain(directory, default_dir) if RUBY_PLATFORM.include?("darwin")
        credentials ||= File.read(File.join(directory, ".credentials.json"), 256 * 1024)
        oauth = JSON.parse(credentials).fetch("claudeAiOauth")
        oauth["accessToken"] if oauth.is_a?(Hash) && oauth["accessToken"].is_a?(String)
      end

      def mac_keychain(directory, default_dir)
        service = "Claude Code-credentials"
        service += "-#{Digest::SHA256.hexdigest(directory)[0, 8]}" unless directory == default_dir
        ModelDiscovery.capture("/usr/bin/security", "find-generic-password", "-s", service, "-w", timeout: 2)
      end

      # Use the same first-party account endpoint as the CLI's Usage screen.
      # Never refresh or persist credentials here, or relay response bodies.
      def account_usage(token)
        request = Net::HTTP::Get.new(ENDPOINT)
        request["Authorization"] = "Bearer #{token}"
        request["Anthropic-Beta"] = "oauth-2025-04-20"
        answer = Timeout.timeout(TIMEOUT) do
          Net::HTTP.start(ENDPOINT.host, ENDPOINT.port, nil, use_ssl: true, open_timeout: TIMEOUT, read_timeout: TIMEOUT, max_retries: 0) do |http|
            http.request(request)
          end
        end
        JSON.parse(answer.body) if answer.is_a?(Net::HTTPSuccess)
      end
    end
  end
end
