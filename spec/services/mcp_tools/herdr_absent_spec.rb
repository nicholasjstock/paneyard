require "rails_helper"

# With no herdr (spec_helper's HERDR_SOCKET_PATH is a socket that does not
# exist, and :herdr_probe asks the runner for real) the herdr-only tools
# refuse with a plain reason and what to do instead, get_settings and
# list_runners say herdr is not there, and notifications fail quietly. And a
# process-backend run refuses what needs herdr, in the same words.
RSpec.describe "herdr-only tools without herdr", :herdr_probe do
  let(:repository) { create_source_checkout }
  let(:workspace) { create_workspace(prefix: "no-herdr", repository_path: repository) }

  def refused(response)
    expect(response.error?).to be(true)
    expect(response.structured_content).to include(error: "herdr_unavailable")
    message = response.structured_content[:message]
    expect(message).to include("needs herdr, and herdr is not reachable on this machine (herdr is not running")
    expect(message).to include("backend process", "get_run", "send_session_message", "paneyard attach")
    message
  end

  it "says in get_settings and list_runners that this machine's herdr is not there" do
    settings = McpTools::GetSettingsTool.call(server_context: {}).structured_content
    expect(settings[:herdr]).to match(available: false, reason: include("herdr is not running"))

    listed = McpTools::ListRunnersTool.call(server_context: {}).structured_content
    expect(listed[:herdr]).to eq([ { runner: "local", available: false, reason: settings[:herdr][:reason] } ])
    expect(listed[:runners].first).to include(name: "local", reachable: true)
  end

  it "refuses open_lobby before touching the checkout or herdr" do
    expect(Orchestrator::LobbyOpen).not_to receive(:call)

    refused(McpTools::OpenLobbyTool.call(server_context: {}, workspace: workspace.name))
    expect(workspace.lobbies).to be_empty
  end

  it "refuses update_workspace_layout and saves nothing" do
    response = McpTools::UpdateWorkspaceLayoutTool.call(server_context: {}, workspace: workspace.name,
      layout: "tabs:\n  - panes:\n      - name: agent\n")

    expect(refused(response)).to include("nothing was saved")
    expect(workspace.reload.layout).to be_nil
  end

  it "refuses a herdr-backend or headless job, and queues a process-backend one" do
    plain = McpTools::QueueRunTool.call(server_context: {}, workspace: workspace.name, task: "Herdr job.")
    expect(refused(plain)).to start_with("A herdr-backend job needs herdr")

    headless = McpTools::QueueRunTool.call(server_context: {}, workspace: workspace.name, task: "Headless.", mode: "headless")
    expect(refused(headless)).to start_with("A headless job (mode headless, herdrSession) needs herdr")
    shared = McpTools::QueueRunTool.call(server_context: {}, workspace: workspace.name, task: "Shared.", mode: "headless", herdrSession: "lab")
    refused(shared)
    expect(workspace.runs).to be_empty

    queued = McpTools::QueueRunTool.call(server_context: {}, workspace: workspace.name, task: "Process job.", backend: "process")
    expect(queued.error?).to be_falsey
    expect(workspace.runs.sole).to be_process_backend
  end

  it "queues a job with no backend named when the workspace's default is process" do
    workspace.update!(default_backend: "process")

    queued = McpTools::QueueRunTool.call(server_context: {}, workspace: workspace.name, task: "Defaults to process.")

    expect(queued.error?).to be_falsey
    expect(workspace.runs.sole).to be_process_backend
  end

  it "has no desktop notification, logging the miss once rather than per report" do
    runner = Orchestrator::Runner::Local.new(runtime_root: Dir.mktmpdir("no-herdr-notify"))
    allow(Rails.logger).to receive(:info)

    3.times { expect(runner.notify(title: "Run idle")).to be_nil }

    expect(Rails.logger).to have_received(:info).with(/herdr did not take a notification/).once
  end

  it "records report_idle without herdr, with no error" do
    run, session = create_run_and_session(run: create_run(workspace:, prefix: "no-herdr-report"))

    response = McpTools::ReportIdleTool.call(outcome: "done", summary: "All done.",
      server_context: { run_session_id: session.id })

    expect(response.error?).to be_falsey
    expect(run.checkpoints.sole).to have_attributes(outcome: "done", summary: "All done.")
  end
end

RSpec.describe Orchestrator::HerdrAvailability do
  it "says unknown, refusing nothing, when the runner cannot be asked (an older or unreachable one)" do
    runner = RegisteredRunner.create!(name: "old-mac", kind: "remote", url: "http://127.0.0.1:9")
    allow(described_class).to receive(:for).and_call_original
    allow(Orchestrator::Runner).to receive(:for).with(runner)
      .and_return(instance_double(Orchestrator::Runner::Remote).tap do |remote|
        allow(remote).to receive(:herdr_status).and_raise(Orchestrator::Runner::Error, "unknown method herdr_status")
      end)

    expect(described_class.for(runner)).to eq(available: nil, reason: "could not ask runner: unknown method herdr_status")
    expect(described_class.refusal("A layout", instead: "x", runner:)).to be_nil
  end

  it "names a remote runner in its refusal" do
    runner = RegisteredRunner.create!(name: "linux-box", kind: "remote", url: "http://127.0.0.1:9")
    allow(described_class).to receive(:for).with(runner).and_return(available: false, reason: "herdr is not running")

    expect(described_class.refusal("A herdr-backend job", instead: "Use backend process.", runner:))
      .to eq("A herdr-backend job needs herdr, and herdr is not reachable on runner linux-box (herdr is not running). Use backend process.")
  end
end

RSpec.describe "herdr-only features asked of a process-backend run" do
  it "refuses move_run in the same words as the other herdr-only refusals" do
    workspace = create_workspace(prefix: "process-move")
    RegisteredRunner.create!(name: "other", kind: "remote", url: "http://127.0.0.1:9", projects_dir: "/srv/src")
    run = create_run(workspace:, prefix: "process-move", job_config: { "backend" => "process" }, branch_name: "paneyard/x")

    response = McpTools::MoveRunTool.call(server_context: {}, runId: run.run_id, workspace: workspace.name, toRunner: "other")

    expect(response.structured_content).to include(error: "not_movable",
      message: "Moving a run between runners needs herdr, and run #{run.run_id} uses the process backend, which has no " \
        "herdr. Close its session and queue a follow-up on the other runner with baseBranch paneyard/x instead.")
  end

  it "refuses headless options with backend process, saying herdr is what they need" do
    expect { Orchestrator::JobConfig.build!(backend: "process", herdr_session: "lab") }
      .to raise_error(Orchestrator::JobConfig::Invalid, /herdrSession need herdr, and a process-backend job has none/)
  end

  it "saves a layout for a workspace whose jobs default to the process backend, saying it applies only to herdr jobs" do
    workspace = create_workspace(prefix: "process-layout", default_backend: "process")

    response = McpTools::UpdateWorkspaceLayoutTool.call(server_context: {}, workspace: workspace.name,
      layout: "tabs:\n  - panes:\n      - name: agent\n")

    expect(response.error?).to be_falsey
    expect(response.structured_content[:note]).to include("only to jobs queued with backend herdr")
  end

  it "refuses to take over a herdr session, pointing at herdr" do
    run, session = create_run_and_session(prefix: "herdr-take-over")
    session.update!(herdr_pane_id: "w1:p1")

    response = McpTools::TakeOverSessionTool.call(server_context: {}, runId: run.run_id, workspace: run.workspace.name)

    expect(response.structured_content).to include(error: "not_taken_over", message: include("attach to a herdr session with herdr"))
  end
end
