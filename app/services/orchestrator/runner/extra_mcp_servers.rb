module Orchestrator
  module Runner
    # Extra MCP servers for a job's agent: PANEYARD_EXTRA_MCP_SERVERS names a
    # JSON file, { "mcpServers": { "<name>": { "command", "args", "env",
    # "timeout" (ms) } } }, whose servers SessionArgs adds beside `paneyard`
    # in claude's mcp.json and as codex -c overrides. Paneyard's own server
    # wins a name clash. A file that is missing, unreadable, not JSON or the
    # wrong shape is said once in the log and ignored: a job never fails for it.
    module ExtraMcpServers
      ENV_NAME = "PANEYARD_EXTRA_MCP_SERVERS".freeze
      SCRATCH_ENV = "PANEYARD_SCRATCH".freeze
      # The job's clientKey (queue_run), when it has one: a server started for
      # a job knows which job it serves.
      CLIENT_KEY_ENV = "PANEYARD_CLIENT_KEY".freeze

      module_function

      # { name => { "command" =>, "args" =>, "env" =>, "timeout" => } } (only
      # the keys the file gave), empty when there is no usable file.
      def load(path: ENV[ENV_NAME])
        return {} if path.blank?

        parsed = JSON.parse(File.read(path))
        servers = parsed.is_a?(Hash) ? parsed["mcpServers"] : nil
        return warn_and_empty(path, "it has no \"mcpServers\" object") unless servers.is_a?(Hash)

        servers.each_with_object({}) do |(name, server), valid|
          if name == "paneyard"
            Rails.logger.warn("[ExtraMcpServers] #{path}: its server \"paneyard\" is ignored; Paneyard's own server keeps that name")
          elsif !name.match?(/\A[A-Za-z0-9_-]+\z/)
            Rails.logger.warn("[ExtraMcpServers] #{path}: server #{name.inspect} is ignored; its name may only use letters, digits, - and _")
          elsif (problem = problem_with(server))
            Rails.logger.warn("[ExtraMcpServers] #{path}: server #{name.inspect} is ignored; #{problem}")
          else
            valid[name] = server.slice("command", "args", "env", "timeout")
          end
        end
      rescue Errno::ENOENT
        warn_and_empty(path, "there is no such file")
      rescue SystemCallError, JSON::ParserError => error
        warn_and_empty(path, "it cannot be read as JSON (#{error.message.lines.first.to_s.strip})")
      end

      # The servers one job gets: `names` (queue_run's extraMcpServers; nil
      # all), each with the job's PANEYARD_SCRATCH and PANEYARD_CLIENT_KEY in
      # its environment when it has them.
      def for_job(names: nil, scratch: nil, client_key: nil)
        job_env = { SCRATCH_ENV => scratch, CLIENT_KEY_ENV => client_key.presence }.compact
        load.select { |name, _| names.nil? || names.include?(name) }.transform_values do |entry|
          job_env.empty? ? entry : entry.merge("env" => (entry["env"] || {}).merge(job_env))
        end
      end

      def problem_with(server)
        return "it is not an object" unless server.is_a?(Hash)
        return "it has no \"command\" string" unless server["command"].is_a?(String) && server["command"].present?
        return "\"args\" is not a list of strings" unless server["args"].nil? || (server["args"].is_a?(Array) && server["args"].all?(String))
        return "\"env\" is not an object of strings" unless server["env"].nil? || (server["env"].is_a?(Hash) && server["env"].values.all?(String))

        "\"timeout\" is not a number of milliseconds" unless server["timeout"].nil? || server["timeout"].is_a?(Numeric)
      end

      def warn_and_empty(path, why)
        Rails.logger.warn("[ExtraMcpServers] #{ENV_NAME} names #{path}, but #{why}; the job starts with only the paneyard MCP server")
        {}
      end
    end
  end
end
