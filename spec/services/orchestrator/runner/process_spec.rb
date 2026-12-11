require "rails_helper"

# Runner::Process's own pieces: reading a session back from its stream (what
# a restarted Paneyard has to go on), its transcript tail, inputs to a
# session that is not running, plain-git worktrees, and the sandbox's refusal
# to run a real CLI. A session's whole life is in
# spec/integration/process_backend_lifecycle_spec.rb.
RSpec.describe Orchestrator::Runner::Process do
  let(:runtime_root) { Dir.mktmpdir("process-runtime") }
  let(:id) { "process//run-a-1b2c3d" }
  let(:dir) { described_class.session_dir(runtime_root, id) }

  before { FileUtils.mkdir_p(File.join(dir, "inbox", "delivered")) }
  after { FileUtils.rm_rf(runtime_root) }

  def stream(*events)
    File.write(File.join(dir, "events.jsonl"), events.map { |event| event.is_a?(String) ? event : JSON.generate(event) }.join("\n") + "\n")
  end

  it "reads a claude session's id, status and cost back from its stream" do
    stream({ "type" => "paneyard_input", "text" => "do it" },
      { "type" => "system", "subtype" => "init", "session_id" => "abc", "model" => "claude-x" },
      { "type" => "assistant", "message" => { "content" => [ { "type" => "text", "text" => "On it." },
        { "type" => "tool_use", "name" => "Bash", "input" => { "command" => "ls" } } ] } },
      { "type" => "result", "subtype" => "success", "session_id" => "abc", "total_cost_usd" => 0.5,
        "usage" => { "input_tokens" => 10, "output_tokens" => 5, "cache_read_input_tokens" => 100 } },
      { "type" => "paneyard_input", "text" => "more" },
      "not json at all")

    expect(described_class.state(runtime_root, id)).to eq(
      "agent_status" => "working", "cli_session_id" => "abc",
      "usage" => { "input_tokens" => 10, "output_tokens" => 5, "cache_read_input_tokens" => 100,
                   "cache_creation_input_tokens" => 0, "cost_usd" => 0.5, "turns" => 1 }
    )

    File.open(File.join(dir, "events.jsonl"), "a") do |file|
      file.puts(JSON.generate("type" => "result", "subtype" => "success", "total_cost_usd" => 0.75, "usage" => { "input_tokens" => 1 }))
    end
    expect(described_class.state(runtime_root, id)).to include("agent_status" => "idle",
      "usage" => include("cost_usd" => 0.75, "input_tokens" => 11, "turns" => 2))

    # An input not yet delivered is work waiting.
    File.write(File.join(dir, "inbox", "x.json"), JSON.generate("text" => "next"))
    expect(described_class.state(runtime_root, id)["agent_status"]).to eq("working")

    expect(described_class.snapshot(runtime_root, id, lines: 50)).to eq(
      "> do it\n[claude-x session abc]\nOn it.\n* Bash {\"command\":\"ls\"}\n[turn success, total $0.5000]\n> more\nnot json at all\n" \
      "[turn success, total $0.7500]"
    )
  end

  it "reads a codex session's thread, turns and tokens, with no cost" do
    stream({ "type" => "paneyard_input", "text" => "go" }, { "type" => "thread.started", "thread_id" => "t-1" },
      { "type" => "item.completed", "item" => { "type" => "command_execution", "command" => "make", "aggregated_output" => "ok" } },
      { "type" => "turn.completed", "usage" => { "input_tokens" => 7, "cached_input_tokens" => 3, "output_tokens" => 2 } },
      { "type" => "paneyard_turn_end", "status" => 0 })

    expect(described_class.state(runtime_root, id)).to eq(
      "agent_status" => "idle", "cli_session_id" => "t-1",
      "usage" => { "input_tokens" => 7, "output_tokens" => 2, "cache_read_input_tokens" => 3, "cache_creation_input_tokens" => 0, "turns" => 1 }
    )
    expect(described_class.snapshot(runtime_root, id, lines: 3)).to eq("  -> ok\n[turn done: 7 in, 2 out]\n[turn process exited 0]")
  end

  it "has no session for an id it never made, and refuses input to one that is not running" do
    expect(described_class.state(runtime_root, "process//other-000000")).to be_nil
    expect { described_class.key("w1:p1") }.to raise_error(described_class::Error)
    expect { described_class.key("process//../x") }.to raise_error(described_class::Error)

    File.write(File.join(dir, "pid"), "999999\n")
    expect { described_class.send_prompt(runtime_root, id, "hello") }.to raise_error(described_class::Error, /not running/)
    expect(Dir.glob(File.join(dir, "inbox", "*.json"))).to be_empty
  end

  it "makes and reopens worktrees with git alone, which git alone removes" do
    repository = create_source_checkout
    made = described_class.provision_worktree(repository_path: repository, branch: "paneyard/p-1", base_branch: "main", label: "p 1")

    expect(made).to include("branch" => "paneyard/p-1", "reused" => false, "base_sha" => match(/\A\h{40}\z/), "pane_id" => start_with("process//p-1-"))
    expect(made["workspace_id"]).to eq(made["pane_id"])
    path = made.fetch("target_root")
    expect(path).to eq(File.join(File.dirname(File.realpath(repository)), ".paneyard-worktrees", "repo", "paneyard-p-1"))
    expect(described_class.worktree?(path)).to be(true)

    again = described_class.provision_worktree(repository_path: repository, branch: "paneyard/p-1", base_branch: "main", label: "p 1",
      current_target_root: path)
    expect(again).to include("target_root" => path, "reused" => true)
    expect(again["pane_id"]).not_to eq(made["pane_id"])

    # No herdr: HERDR_SOCKET_PATH is a socket that does not exist in specs.
    expect(Orchestrator::Runner::Worktrees.release(repository_path: repository, path:, base_branch: "main")).to be(true)
    expect(File.exist?(path)).to be(false)
    expect(`git -C #{repository} branch --list paneyard/p-1`).to include("paneyard/p-1")

    recreated = described_class.provision_worktree(repository_path: repository, branch: "paneyard/p-1", base_branch: "gone", label: "p 1")
    expect(recreated).to include("target_root" => path, "base_sha" => nil)
  ensure
    FileUtils.rm_rf(File.dirname(repository)) if repository
  end

  describe "in a sandbox" do
    around do |example|
      ENV["PANEYARD_SANDBOX"] = "1"
      ENV["PANEYARD_SANDBOX_ROOT"] = runtime_root
      example.run
    ensure
      ENV.delete("PANEYARD_SANDBOX")
      ENV.delete("PANEYARD_SANDBOX_ROOT")
    end

    it "runs the fake agent, and refuses a real CLI" do
      expect(described_class.configured_agent.last).to end_with("script/fake_agent")
      expect { described_class.guard_agent!("driver" => "claude", "argv" => %w[claude -p]) }
        .to raise_error(Orchestrator::Runner::LaunchError, /sandbox refuses to start a real claude/)
      expect { described_class.guard_agent!("driver" => "codex", "exec_argv" => [ RbConfig.ruby, "/x/script/fake_agent", "exec" ]) }
        .not_to raise_error
    end
  end
end
