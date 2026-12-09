require "rails_helper"

RSpec.describe Orchestrator::Runner::Local do
  subject(:runner) { described_class.new(runtime_root: Dir.mktmpdir("runner-local")) }

  let(:herdr) { Orchestrator::Runner::Herdr }

  it "is the runner every workspace gets, for now" do
    expect(Orchestrator::Runner.for(Workspace.new)).to be_a(described_class)
    expect(Orchestrator::Runner.for(nil)).to be(Orchestrator::Runner.for(Workspace.new))
  end

  describe "Orchestrator::Runner.for" do
    let(:local) { Orchestrator::Runner.local }

    it "resolves a run, its session and the local runner record to the local runner" do
      run, session = create_run_and_session

      expect(Orchestrator::Runner.for(run)).to be(local)
      expect(Orchestrator::Runner.for(session)).to be(local)
      expect(Orchestrator::Runner.for(RegisteredRunner.local)).to be(local)
      expect(Orchestrator::Runner.for(Run.new)).to be(local)
    end

    it "resolves a remote runner, and its runs, to a client for its url" do
      mac = RegisteredRunner.create!(name: "mac", kind: "remote", url: "http://mac.tailnet:3100")
      workspace = create_workspace
      workspace.checkouts.create!(runner: mac, repository_path: "/Users/me/src/app")
      run = create_run(workspace:, runner: mac)

      expect(Orchestrator::Runner.for(mac)).to be_a(Orchestrator::Runner::Remote)
        .and(have_attributes(name: "mac", url: "http://mac.tailnet:3100", id: "remote:mac"))
      expect(Orchestrator::Runner.for(run)).to have_attributes(id: "remote:mac")
      expect(Orchestrator::Runner.for(workspace)).to be(local)
    end

    it "takes nothing else" do
      expect { Orchestrator::Runner.for("local") }.to raise_error(ArgumentError)
    end
  end

  describe "#agent_state" do
    it "answers with herdr's agent status and the CLI's own session id" do
      allow(herdr).to receive(:agent_get).with("w1:p1")
        .and_return("agent_status" => "working", "agent_session" => { "value" => "cli-7" })

      expect(runner.agent_state("w1:p1")).to eq("agent_status" => "working", "cli_session_id" => "cli-7")
    end

    it "is nil when herdr says the pane is gone" do
      allow(herdr).to receive(:agent_get).and_raise(herdr::Error, "pane_not_found")

      expect(runner.agent_state("w1:p1")).to be_nil
    end

    it "raises Unreachable, not nil, when herdr never answered" do
      allow(herdr).to receive(:agent_get).and_raise(herdr::Unreachable, "herdr is not running")

      expect { runner.agent_state("w1:p1") }.to raise_error(Orchestrator::Runner::Unreachable, "herdr is not running")
    end
  end

  it "never lets herdr's own errors cross the boundary" do
    allow(herdr).to receive(:agent_prompt).and_raise(herdr::Error, "no such pane")
    expect { runner.send_prompt("w1:p1", "hi") }.to raise_error(Orchestrator::Runner::Error, "no such pane") { |error|
      expect(error).not_to be_a(herdr::Error)
    }

    allow(herdr).to receive(:agent_prompt).and_raise(herdr::Unreachable, "timed out")
    expect { runner.send_prompt("w1:p1", "hi") }.to raise_error(Orchestrator::Runner::Unreachable, "timed out")
  end

  it "degrades a snapshot it cannot read, and a workspace it cannot close, to nothing" do
    allow(herdr).to receive(:pane_read).and_raise(herdr::Unreachable, "timed out")
    allow(herdr).to receive(:workspace_close).and_raise(herdr::Error, "gone")

    expect(runner.snapshot("w1:p1", lines: 10)).to be_nil
    expect(runner.close_workspace("w1")).to be_nil
  end

  describe "closing a workspace in a shared named herdr session" do
    let(:sessions) { Orchestrator::Runner::HerdrSessions }

    before do
      allow(sessions).to receive(:running?).with("lab").and_return(true)
      allow(sessions).to receive(:within).with("lab").and_yield
      allow(sessions).to receive(:stop!)
      allow(herdr).to receive(:workspace_close!)
    end

    it "closes it only while it is still the given worktree's, since ids start again when the server restarts" do
      worktree = Dir.mktmpdir("worktree")
      allow(herdr).to receive(:workspace_get).with("w2").and_return("worktree" => { "checkout_path" => "/elsewhere/other-job" })
      runner.close_workspace!("lab//w2", path: worktree)
      expect(herdr).not_to have_received(:workspace_close!)

      allow(herdr).to receive(:workspace_get).with("w2").and_return(nil)
      runner.close_workspace("lab//w2", path: worktree)
      expect(herdr).not_to have_received(:workspace_close!)

      allow(herdr).to receive(:workspace_get).with("w2").and_return("worktree" => { "checkout_path" => File.realpath(worktree) })
      runner.close_workspace!("lab//w2", path: worktree)
      expect(herdr).to have_received(:workspace_close!).with("w2").once
      expect(sessions).not_to have_received(:stop!)
    end

    it "closes whatever the id names when no worktree is given" do
      runner.close_workspace!("lab//w2")
      expect(herdr).to have_received(:workspace_close!).with("w2")
    end
  end

  it "reports whether a process is alive, and treats one it may not signal as alive" do
    expect(runner.process_alive?(Process.pid)).to be(true)
    allow(Process).to receive(:kill).with(0, 999_999).and_raise(Errno::ESRCH)
    expect(runner.process_alive?(999_999)).to be(false)
    allow(Process).to receive(:kill).with(0, 1).and_raise(Errno::EPERM)
    expect(runner.process_alive?(1)).to be(true)
  end

  it "writes a session's runtime files under its own runtime root, and builds the layout in herdr's worktree workspace" do
    opened = runner.open_session(
      run_id: "run/1", label: "run-1", driver: "claude", model: "opus", cwd: "/tmp", capability_token: "tok",
      prompt: "Do it", mcp_url: "http://127.0.0.1:3000/mcp", layout: [ { "name" => nil, "panes" => [ { "name" => "agent" } ] } ],
      herdr_workspace_id: "w1", herdr_tab_id: "w1:t1", herdr_pane_id: "w1:p1"
    )

    expect(opened).to include("pane_id" => "w1:p1", "tab_id" => "w1:t1", "workspace_id" => "w1")
    expect(opened["prompt_path"]).to eq(File.join(runner.runtime_root, "run_1", "prompt.txt"))
    expect(File.read(opened["prompt_path"])).to eq("Do it")
    server = JSON.parse(File.read(opened["mcp_config_path"])).dig("mcpServers", "paneyard")
    expect(server).to include("url" => "http://127.0.0.1:3000/mcp/run", "headers" => { "Authorization" => "Bearer tok" })
  end

  it "keeps launch attachments beside the run's runtime files, never in the repository" do
    path = runner.store_attachment(run_id: "run-7", name: "notes.md", content: "hi")

    expect(path).to eq(File.join(runner.runtime_root, "run-7", "attachments", "notes.md"))
    expect(runner.attachments_dir(run_id: "run-7")).to eq(File.dirname(path))
    expect(runner.attachments(run_id: "run-7")).to eq([ { "name" => "notes.md", "content" => "hi" } ])
  end
end
