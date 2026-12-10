require "rails_helper"

# The backend a run gets when it names none: its workspace's, the instance
# setting, else the machine's -- herdr where the runner's herdr answers,
# process where herdr is not installed or not running.
RSpec.describe Orchestrator::SessionBackend, :herdr_presence do
  let(:workspace) { create_workspace }
  let(:local) { Orchestrator::Runner.local }

  def herdr(available, reason = "because")
    allow(local).to receive(:ping).and_return("capabilities" => [], "herdr" => { "available" => available, "reason" => reason })
  end

  it "defaults to herdr where herdr answers" do
    herdr(true, "herdr answers at /sock")

    expect(described_class.resolve(nil, workspace:)).to eq("herdr")
    expect(described_class.instance_default).to eq(backend: "herdr", source: "machine", reason: "herdr answers at /sock")
  end

  it "defaults to process where herdr is not installed or not reachable" do
    herdr(false, "herdr is not installed")

    expect(described_class.resolve(nil, workspace:)).to eq("process")
    expect(described_class.resolve("", workspace:, runner: RegisteredRunner.local)).to eq("process")
    expect(described_class.instance_default).to eq(backend: "process", source: "machine", reason: "herdr is not installed")
  end

  it "lets an explicit backend, the workspace's and the instance setting win over the machine's" do
    herdr(false)

    expect(described_class.resolve("herdr", workspace:)).to eq("herdr")
    workspace.update!(default_backend: "herdr")
    expect(described_class.resolve(nil, workspace:)).to eq("herdr")
    workspace.update!(default_backend: nil)
    Setting["default_backend"] = "herdr"
    expect(described_class.resolve(nil, workspace:)).to eq("herdr")
    expect(described_class.instance_default).to include(backend: "herdr", source: "setting")
  end

  it "keeps herdr when the runner cannot be asked, or does not say" do
    allow(local).to receive(:ping).and_raise(Orchestrator::Runner::Unreachable, "down")
    expect(described_class.resolve(nil, workspace:)).to eq("herdr")

    allow(local).to receive(:ping).and_return("capabilities" => [])
    expect(described_class.resolve(nil, workspace:)).to eq("herdr")
  end

  it "asks the run's own runner" do
    remote = RegisteredRunner.create!(name: "far", kind: "remote", url: "http://127.0.0.1:9")
    far = instance_double(Orchestrator::Runner::Remote, ping: { "herdr" => { "available" => false, "reason" => "none there" } })
    allow(Orchestrator::Runner).to receive(:for).and_call_original
    allow(Orchestrator::Runner).to receive(:for).with(remote).and_return(far)
    herdr(true)

    expect(described_class.resolve(nil, workspace:, runner: remote)).to eq("process")
    expect(described_class.resolve(nil, workspace:)).to eq("herdr")
  end
end
