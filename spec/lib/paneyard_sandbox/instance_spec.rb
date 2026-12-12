require "spec_helper"
require "tmpdir"
require_relative "../../../lib/paneyard_sandbox"
require_relative "../../../lib/paneyard_sandbox/instance"

RSpec.describe PaneyardSandbox::Instance do
  # Orchestrator::Sandbox.allows_signal? lets a sandbox stop a command
  # session's supervisor only when its session directory is inside the root;
  # with the app's own tmp/run_sessions, cancel_run and close_session killed
  # nothing (bin/sandbox verify's command session steps show it end to end).
  it "keeps its sessions' runtime files inside its root" do
    Dir.mktmpdir do |root|
      instance = described_class.new(app_root: File.expand_path("../../..", __dir__), root:)
      runtime = instance.env(4000).fetch("PANEYARD_RUNTIME_DIR")

      expect(PaneyardSandbox.inside?(runtime, root)).to be(true)
    end
  end
end
