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

  # macOS's sun_path is 104 bytes, and a HOME under its /private/var/folders/
  # .../T/ makes ~/.config/herdr/herdr.sock longer than that (CI's
  # spec/integration/without_herdr_spec.rb); Ruby raises ArgumentError there,
  # not an Errno. Longer than any platform's limit, so Linux shows it too.
  it "is not, saying herdr is not installed, when the socket path is too long for a unix socket" do
    Dir.mktmpdir do |empty|
      ENV["PATH"] = empty
      socket = File.join(empty, "#{'h' * 200}/herdr.sock")
      allow(Orchestrator::Runner::Herdr).to receive(:socket_path).and_return(socket)

      expect(described_class.status).to eq("available" => false,
        "reason" => "herdr is not installed (no herdr on PATH) and nothing answers at #{socket}")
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
