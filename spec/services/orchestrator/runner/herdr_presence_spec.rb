require "rails_helper"

# Whether this machine has a herdr that answers, as the runner's ping reports
# it (and SessionBackend defaults a run by it).
RSpec.describe Orchestrator::Runner::HerdrPresence do
  around do |example|
    saved = ENV.to_h.slice("PATH", "PANEYARD_HERDR_BIN", "HERDR_BIN_PATH")
    ENV.delete("PANEYARD_HERDR_BIN")
    ENV.delete("HERDR_BIN_PATH")
    example.run
  ensure
    %w[PATH PANEYARD_HERDR_BIN HERDR_BIN_PATH].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
  end

  it "is available when herdr answers on its socket", :fake_herdr do
    expect(described_class.status).to eq("available" => true, "reason" => "herdr answers at #{fake_herdr.socket_path}")
    expect(Orchestrator::Runner.local.ping(herdr: true)["herdr"]).to include("available" => true)
    expect(fake_herdr.requests_for("ping").size).to eq(2)
    expect(Orchestrator::Runner.local.ping).not_to have_key("herdr")
    expect(fake_herdr.requests_for("ping").size).to eq(2)
  end

  it "is not, saying herdr is not installed, with no socket and no herdr on PATH" do
    Dir.mktmpdir do |empty|
      ENV["PATH"] = empty
      status = described_class.status

      expect(status["available"]).to be(false)
      expect(status["reason"]).to start_with("herdr is not installed (no herdr on PATH)")
    end
  end

  it "is not, saying herdr is not answering, when it is installed but its server is not running" do
    Dir.mktmpdir do |bin|
      File.write(File.join(bin, "herdr"), "#!/bin/sh\nexit 1\n")
      File.chmod(0o755, File.join(bin, "herdr"))
      ENV["PATH"] = bin

      expect(described_class.status).to include("available" => false,
        "reason" => a_string_starting_with("herdr is installed but not answering at #{ENV['HERDR_SOCKET_PATH']}"))
    end
  end
end
