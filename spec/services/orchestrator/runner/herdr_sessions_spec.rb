require "rails_helper"

RSpec.describe Orchestrator::Runner::HerdrSessions do
  it "qualifies a named session's herdr ids and splits them back" do
    expect(described_class.qualify("pyd-1", "w1:p1")).to eq("pyd-1//w1:p1")
    expect(described_class.split("pyd-1//w1:p1")).to eq([ "pyd-1", "w1:p1" ])
    expect(described_class.split("w1:p1")).to eq([ nil, "w1:p1" ])
    expect(described_class.qualify(nil, "w1")).to eq("w1")
  end

  it "points Runner::Herdr at the session's socket only inside #within" do
    described_class.fake = Struct.new(:dir) { def socket_path(name) = File.join(dir, "#{name}.sock") }.new("/tmp/hs")
    expect(described_class.within("pyd-1") { Orchestrator::Runner::Herdr.socket_path }).to eq("/tmp/hs/pyd-1.sock")
    expect(Orchestrator::Runner::Herdr.socket_path).to eq(ENV["HERDR_SOCKET_PATH"])
  ensure
    described_class.fake = nil
  end

  it "refuses names herdr's sockets could not take" do
    expect(described_class.valid_name?("pyd-20261207-204203-1e44")).to be(true)
    expect(described_class.valid_name?("Bad Name")).to be(false)
    expect(described_class.valid_name?("p#{'x' * 40}")).to be(false)
  end

  it "names a run's session short enough for a Unix socket path" do
    run = Run.new(run_id: "run-20261207-204203-1e44")
    expect(Orchestrator::RunSessionRunner.herdr_session_name(run)).to eq("pyd-20261207-204203-1e44")
  end

  it "tells a run's own session from a shared one" do
    expect(described_class.shared_name?("lab")).to be(true)
    expect(described_class.shared_name?("pyd-20261207-204203-1e44")).to be(false)
    expect(described_class.shared_name?("default")).to be(false)
    expect(described_class.shared_name?(nil)).to be(false)
  end

  it "starts one server when two runs ensure the same session at once" do
    started = Queue.new
    fake = Class.new do
      define_method(:socket_path) { |name| "/tmp/hs-lock/#{name}.sock" }
      define_method(:start) { |name, _path, log:| started << name; sleep 0.3 }
      define_method(:stop) { |*| nil }
    end.new
    described_class.fake = fake
    up = false
    allow(described_class).to receive(:running?) { up }
    allow(fake).to receive(:start).and_wrap_original { |original, *args, **kwargs| original.call(*args, **kwargs); up = true }

    Dir.mktmpdir("hs-lock") do |dir|
      threads = 2.times.map { Thread.new { described_class.ensure!("lab", log_dir: dir) } }
      threads.each(&:join)
    end
    expect(started.size).to eq(1)
  ensure
    described_class.fake = nil
  end

  it "never starts a real herdr session from a fake-herdr sandbox" do
    allow(Orchestrator::Sandbox).to receive_messages(enabled?: true, real_herdr?: false)
    expect { Orchestrator::Sandbox.guard_real_herdr_session! }.to raise_error(Orchestrator::Sandbox::Violation)
  end
  describe "which herdr binary it runs" do
    around do |example|
      saved = ENV.to_h.slice("PANEYARD_HERDR_BIN", "HERDR_BIN_PATH", "PATH")
      # No real herdr on PATH: plain "herdr" must fail, never reach the operator's.
      ENV["PATH"] = "/usr/bin:/bin"
      Dir.mktmpdir("herdr-bin") do |dir|
        @dir = dir
        example.run
      end
    ensure
      %w[PANEYARD_HERDR_BIN HERDR_BIN_PATH PATH].each { |key| ENV[key] = saved[key] }
    end

    # A stand-in herdr that only says who it is.
    def fake_herdr(name)
      path = File.join(@dir, name)
      File.write(path, "#!/bin/sh\necho #{name}\n")
      File.chmod(0o755, path)
      path
    end

    it "uses herdr's own HERDR_BIN_PATH when PANEYARD_HERDR_BIN is unset" do
      ENV.delete("PANEYARD_HERDR_BIN")
      ENV["HERDR_BIN_PATH"] = fake_herdr("from-herdr-bin-path")
      expect(described_class.herdr_cli("session", "list", "--json")).to eq("from-herdr-bin-path\n")
    end

    it "prefers PANEYARD_HERDR_BIN to HERDR_BIN_PATH" do
      ENV["PANEYARD_HERDR_BIN"] = fake_herdr("from-paneyard-herdr-bin")
      ENV["HERDR_BIN_PATH"] = fake_herdr("from-herdr-bin-path")
      expect(described_class.herdr_cli("session", "list", "--json")).to eq("from-paneyard-herdr-bin\n")
    end
  end
end
