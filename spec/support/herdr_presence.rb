# A run that names no backend gets herdr where the runner's herdr answers and
# process where it does not (Orchestrator::SessionBackend). Specs point
# HERDR_SOCKET_PATH at a socket that does not exist (spec_helper), so without
# this every such run would become a process-backend one; specs that queue a
# herdr run with stubbed herdr calls expect herdr. Examples about the
# defaulting itself opt out with :herdr_presence.
RSpec.configure do |config|
  config.before do |example|
    unless example.metadata[:herdr_presence]
      allow(Orchestrator::SessionBackend).to receive(:herdr_presence)
        .and_return("available" => true, "reason" => "herdr answers (stubbed in specs)")
    end
  end
end
