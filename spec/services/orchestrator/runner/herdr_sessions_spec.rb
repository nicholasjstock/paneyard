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

  it "never starts a real herdr session from a fake-herdr sandbox" do
    allow(Orchestrator::Sandbox).to receive_messages(enabled?: true, real_herdr?: false)
    expect { Orchestrator::Sandbox.guard_real_herdr_session! }.to raise_error(Orchestrator::Sandbox::Violation)
  end
end
