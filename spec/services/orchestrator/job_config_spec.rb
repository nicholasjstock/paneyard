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

  it "stores the process backend, with the headless timeout, and refuses it with herdr's own headless options" do
    expect(described_class.build!(backend: "process")).to eq(execution_mode: "interactive", finish_policy: "operator_review",
      job_config: { "backend" => "process", "timeout_minutes" => 240 })
    expect(described_class.build!(backend: "herdr")[:job_config]).to eq({})
    expect { described_class.build!(backend: "tmux") }.to raise_error(Orchestrator::SessionBackend::Invalid, /backend/)
    expect { described_class.build!(backend: "process", mode: "headless") }.to raise_error(described_class::Invalid, /herdr backend/)
    expect { described_class.build!(backend: "process", mode: "headless", herdr_session: "lab") }.to raise_error(described_class::Invalid)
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

  it "stores sessionTools report and the extra MCP servers a job gets, and nothing for the defaults" do
    expect(described_class.build!(session_tools: "report", extra_mcp_servers: [ "operator", "operator", " a-b " ])[:job_config])
      .to eq("session_tools" => "report", "extra_mcp_servers" => [ "operator", "a-b" ])
    expect(described_class.build!(extra_mcp_servers: [])[:job_config]).to eq("extra_mcp_servers" => [])
    expect(described_class.build!(session_tools: "all")[:job_config]).to eq({})
    expect(described_class.build!(session_tools: "")[:job_config]).to eq({})
  end

  it "refuses an unknown sessionTools, a malformed extraMcpServers, and either from a run session" do
    expect { described_class.build!(session_tools: "some") }.to raise_error(described_class::Invalid, /sessionTools/)
    expect { described_class.build!(extra_mcp_servers: "operator") }.to raise_error(described_class::Invalid, /extraMcpServers/)
    expect { described_class.build!(extra_mcp_servers: [ 1 ]) }.to raise_error(described_class::Invalid, /extraMcpServers/)
    expect { described_class.build!(extra_mcp_servers: [ "a b" ]) }.to raise_error(described_class::Invalid, /may only use/)
    expect { described_class.build!(session_tools: "report", from_run: true) }.to raise_error(described_class::Invalid, /only the operator/)
    expect { described_class.build!(extra_mcp_servers: [], from_run: true) }.to raise_error(described_class::Invalid, /only the operator/)
    expect(described_class.build!(session_tools: "all", from_run: true)[:job_config]).to eq({})
  end

  it "gives a successor the sessionTools and extra servers of its job" do
    run = create_run(prefix: "chain-small", **described_class.build!(finish_policy: "local_handoff", successors: 1,
      session_tools: "report", extra_mcp_servers: [ "operator" ]))
    expect(described_class.for_successor(run)[:job_config]).to eq("session_tools" => "report", "extra_mcp_servers" => [ "operator" ])
  end

  it "gives a successor the same configuration with one successor fewer" do
    run = create_run(prefix: "chain", **described_class.build!(finish_policy: "local_handoff", successors: 1, instructions: "Same"))
    expect(described_class.for_successor(run)).to eq(execution_mode: "interactive", finish_policy: "local_handoff",
      job_config: { "instructions" => "Same" })
  end

  it "takes a shared herdr session for a headless job only, never herdr's default or a run's own name" do
    built = described_class.build!(mode: "headless", herdr_session: " lab ")
    expect(built[:job_config]).to include("herdr_session" => "lab")
    expect { described_class.build!(herdr_session: "lab") }.to raise_error(described_class::Invalid, /needs mode headless/)
    [ "default", "pyd-20261207-1", "Lab", "has space", "x" * 41 ].each do |name|
      expect { described_class.build!(mode: "headless", herdr_session: name) }.to raise_error(described_class::Invalid, /herdrSession must match/)
    end
    expect(described_class.build!(mode: "headless", herdr_session: "")[:job_config]).not_to have_key("herdr_session")
  end

  it "names herdr sessions by the runner's own rule" do
    expect(described_class::HERDR_SESSION_NAME).to eq(Orchestrator::Runner::HerdrSessions::NAME)
    expect(described_class::RUN_HERDR_SESSION_PREFIX).to eq(Orchestrator::Runner::HerdrSessions::RUN_PREFIX)
    %w[lab default pyd-1 Bad].each do |name|
      expect(described_class.shared_herdr_session_name?(name)).to eq(Orchestrator::Runner::HerdrSessions.shared_name?(name))
    end
  end

  it "passes a shared herdr session on to a local handoff's successor" do
    run = create_run(prefix: "lab", **described_class.build!(mode: "headless", finish_policy: "local_handoff", successors: 1, herdr_session: "lab"))
    expect(described_class.for_successor(run)[:job_config]).to include("herdr_session" => "lab")
  end
end
