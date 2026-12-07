require "rails_helper"

RSpec.describe Orchestrator::JobConfig do
  it "defaults to an interactive, operator-reviewed job with nothing stored" do
    expect(described_class.build!).to eq(execution_mode: "interactive", finish_policy: "operator_review", job_config: {})
  end

  it "stores what the caller set, with a default timeout for headless jobs" do
    built = described_class.build!(instructions: "  Be terse.  ", finish_policy: "local_handoff", mode: "headless",
      artifacts: [ "results/*.json", "" ], successors: "2")
    expect(built).to eq(execution_mode: "headless", finish_policy: "local_handoff", job_config: {
      "instructions" => "Be terse.", "artifacts" => [ "results/*.json" ], "successors" => 2, "timeout_minutes" => 240
    })
  end

  it "refuses what is out of range or needs local_handoff" do
    expect { described_class.build!(mode: "batch") }.to raise_error(described_class::Invalid, /mode/)
    expect { described_class.build!(artifacts: [ "x" ]) }.to raise_error(described_class::Invalid, /local_handoff/)
    expect { described_class.build!(finish_policy: "local_handoff", successors: 11) }.to raise_error(described_class::Invalid, /successors/)
    expect { described_class.build!(timeout_minutes: 0) }.to raise_error(described_class::Invalid, /timeoutMinutes/)
    expect { described_class.build!(instructions: "x" * 20_001) }.to raise_error(described_class::Invalid, /instructions/)
    %w[/etc/passwd ../up ~/x a\\b].each do |pattern|
      expect { described_class.build!(finish_policy: "local_handoff", artifacts: [ pattern ]) }
        .to raise_error(described_class::Invalid, /inside the worktree/)
    end
  end

  it "leaves unattended authority to the operator: a run session may only queue ordinary jobs" do
    expect { described_class.build!(mode: "headless", from_run: true) }.to raise_error(described_class::Invalid, /only the operator/)
    expect { described_class.build!(finish_policy: "local_handoff", from_run: true) }.to raise_error(described_class::Invalid, /only the operator/)
    expect(described_class.build!(instructions: "fine", from_run: true)[:job_config]).to eq("instructions" => "fine")
  end

  it "gives a successor the same configuration with one successor fewer" do
    run = create_run(prefix: "chain", **described_class.build!(finish_policy: "local_handoff", successors: 1, instructions: "Same"))
    expect(described_class.for_successor(run)).to eq(execution_mode: "interactive", finish_policy: "local_handoff",
      job_config: { "instructions" => "Same" })
  end
end
