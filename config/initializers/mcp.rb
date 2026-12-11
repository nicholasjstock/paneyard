# The mcp gem answers a tool that raised with a bare "Internal error" and
# deliberately keeps the exception from the client; without a reporter it is
# not recorded anywhere either. Log it, so the instance's log says what went
# wrong (both /mcp/admin and /mcp/run build their servers from this default).
MCP.configure do |config|
  config.exception_reporter = lambda do |exception, server_context|
    request = server_context.is_a?(Hash) ? server_context[:request] : nil
    request = (JSON.parse(request) rescue nil) if request.is_a?(String) # the transport's raw JSON-RPC body
    tool = request.dig("params", "name") if request.is_a?(Hash) && request["params"].is_a?(Hash)
    Rails.logger.error([ "MCP #{tool ? "tool #{tool}" : 'request'} raised #{exception.class}: #{exception.message}",
      *Array(exception.backtrace).first(10) ].join("\n  "))
  end
end
