# The herdr-only tools ask whether herdr answers (Orchestrator::HerdrAvailability)
# and refuse when it does not. Specs point HERDR_SOCKET_PATH at a socket that
# does not exist, so every spec would see herdr absent: assume it is there,
# as the specs written before the check did. Tag :herdr_probe to ask the
# runner for real (with that socket: herdr absent).
RSpec.configure do |config|
  config.before do |example|
    unless example.metadata[:herdr_probe]
      allow(Orchestrator::HerdrAvailability).to receive(:for).and_return(available: true)
    end
  end
end
