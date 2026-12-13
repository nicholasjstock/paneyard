require "open3"
require "timeout"

module Orchestrator
  module Runner
    module CodexSubscriptionUsage
      module_function

      TIMEOUT = 4

      def windows(env)
        reply = account_limits(env)
        return unless reply.is_a?(Hash)

        limits = reply.dig("rateLimitsByLimitId", "codex") || reply["rateLimits"]
        return unless limits.is_a?(Hash)

        limits.values_at("primary", "secondary").grep(Hash).filter_map do |window|
          duration = window["windowDurationMins"]
          reset = window["resetsAt"]
          next unless duration.is_a?(Integer) && (reset.nil? || reset.is_a?(Integer))

          SubscriptionUsage.window(window["usedPercent"], (Time.at(reset) if reset), duration * 60)
        end.uniq { |window| window["id"] }
      rescue JSON::ParserError, TypeError, IOError, SystemCallError, Timeout::Error
        nil
      end

      # The account RPC needs a handshake, then returns quota without opening
      # a thread, prompting a model, or giving Paneyard the account token.
      def account_limits(env)
        Open3.popen2(env, "codex", "app-server", "--listen", "stdio://", err: File::NULL, pgroup: true, unsetenv_others: true) do |input, output, child|
          begin
            Timeout.timeout(TIMEOUT) do
              send_rpc(input, "initialize", id: 1, params: { clientInfo: { name: "paneyard", version: "0.1.0" } })
              return unless response(output, 1)&.key?("result")

              send_rpc(input, "initialized")
              send_rpc(input, "account/rateLimits/read", id: 2)
              response(output, 2)&.fetch("result", nil)
            end
          ensure
            input.close
            if !child.join(0.1)
              begin
                ::Process.kill("KILL", -child.pid)
              rescue Errno::ESRCH
                nil
              end
            end
          end
        end
      end

      def send_rpc(input, method, **fields)
        input.puts(JSON.generate({ method: }.merge(fields)))
        input.flush
      end

      def response(output, id)
        output.each_line do |line|
          message = JSON.parse(line)
          return message if message.is_a?(Hash) && message["id"] == id
        end
        nil
      end
    end
  end
end
