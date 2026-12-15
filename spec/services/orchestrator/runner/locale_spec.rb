require "rails_helper"

RSpec.describe Orchestrator::Runner::Locale do
  let(:bare) { { "PATH" => "/usr/bin", "HOME" => "/home/x" } }

  it "gives an environment with no locale the platform's UTF-8 one" do
    expect(described_class.for(bare)).to eq(bare.merge("LANG" => described_class.default))
    expect(described_class.default).to eq(RUBY_PLATFORM.include?("darwin") ? "en_US.UTF-8" : "C.UTF-8")
  end

  it "leaves an environment that sets a locale exactly as it is" do
    [ { "LANG" => "de_DE.UTF-8" }, { "LC_ALL" => "C" }, { "LC_CTYPE" => "fr_FR.ISO-8859-1" } ].each do |locale|
      expect(described_class.for(bare.merge(locale))).to eq(bare.merge(locale))
    end
  end

  it "is what the agent CLI and a command session get when Paneyard has none, and only then" do
    Orchestrator::Runner::Process.agent_command = %w[true]
    allow(Orchestrator::Runner::HerdrSessions).to receive(:session_env).and_return(bare)
    allow(Orchestrator::Runner::ShellEnvironment).to receive(:for) { |env| env }
    expect(Orchestrator::Runner::Process.environment("/tmp/r")).to include("LANG" => described_class.default)
    expect(Orchestrator::Runner::Command.environment({})).to include("LANG" => described_class.default)

    allow(Orchestrator::Runner::HerdrSessions).to receive(:session_env).and_return(bare.merge("LC_ALL" => "C"))
    expect(Orchestrator::Runner::Process.environment("/tmp/r")).not_to have_key("LANG")
    expect(Orchestrator::Runner::Command.environment({})).not_to have_key("LANG")
  ensure
    Orchestrator::Runner::Process.agent_command = nil
  end
end
