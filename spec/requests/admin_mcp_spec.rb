require "rails_helper"

RSpec.describe "the admin MCP endpoint", type: :request do
  def post_mcp(body)
    post "/mcp/admin",
      params: JSON.generate(body),
      headers: { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream" }
  end

  it "accepts requests with no credentials at all -- this endpoint is deliberately unauthenticated" do
    post_mcp(jsonrpc: "2.0", id: 1, method: "tools/list")

    expect(response).not_to have_http_status(:unauthorized)
  end

  it "exposes exactly the external tool set" do
    names = Orchestrator::AdminMcpServer::TOOLS.map(&:tool_name)

    expect(names).to contain_exactly("ping_tool", "queue_run", "list_runs", "get_run", "list_workspaces", "list_models", "get_subscription_usage", "list_runners", "register_workspace", "register_runner",
      "create_workspace", "get_settings", "update_settings", "update_workspace_layout", "update_workspace", "close_session", "reopen_session", "move_run", "cancel_run",
      "update_run_dependencies", "open_lobby", "send_session_message", "take_over_session")
  end

  it "tells clients how to find or register the workspace before queuing" do
    host! "127.0.0.1"
    post_mcp(jsonrpc: "2.0", id: 1, method: "initialize",
      params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "spec", version: "1" } })

    body = response.body
    body = body.lines.find { |line| line.start_with?("data:") }.delete_prefix("data:") if body.start_with?("event:", "data:")
    expect(JSON.parse(body).dig("result", "instructions")).to include("list_workspaces", "register_workspace", "create_workspace", "update_settings", "queue_run",
      "never queue a job to create a workspace", "after: [the earlier runId]")
  end

  # An operator's own client may sit idle for hours, and stays connected
  # while Paneyard restarts; neither may make it 404 (the mcp gem's stateful
  # default forgot a session after 30 idle minutes, and all of them on a restart).
  it "keeps answering a client long idle, or connected before a restart" do
    host! "127.0.0.1"
    post_mcp(jsonrpc: "2.0", id: 1, method: "initialize",
      params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "spec", version: "1" } })
    expect(response).to have_http_status(:ok)
    later = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 6.hours
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(later)

    post "/mcp/admin", params: JSON.generate(jsonrpc: "2.0", id: 2, method: "tools/list"),
      headers: { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream",
                 "HTTP_MCP_SESSION_ID" => SecureRandom.uuid }

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body).dig("result", "tools")).to be_present
  end

  # The client gets the mcp gem's bare "Internal error"; the log says why.
  it "logs what a tool raised" do
    host! "127.0.0.1"
    allow(McpTools::GetSettingsTool).to receive(:present).and_raise(ArgumentError, "too long unix socket path")
    allow(Rails.logger).to receive(:error).and_call_original

    post_mcp(jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "get_settings", arguments: {} })

    expect(JSON.parse(response.body).dig("error", "message")).to eq("Internal error")
    expect(Rails.logger).to have_received(:error)
      .with(a_string_starting_with("MCP tool get_settings raised ArgumentError: too long unix socket path"))
  end

  it "keeps the admin mutations off the run endpoint" do
    expect(Orchestrator::RunMcpServer::TOOLS).not_to include(
      McpTools::RegisterWorkspaceTool, McpTools::CreateWorkspaceTool, McpTools::GetSettingsTool,
      McpTools::UpdateSettingsTool, McpTools::UpdateWorkspaceLayoutTool, McpTools::CloseSessionTool,
      McpTools::ReopenSessionTool, McpTools::CancelRunTool, McpTools::UpdateRunDependenciesTool
    )
    expect(Orchestrator::RunMcpServer::TOOLS.map(&:tool_name)).not_to include("cancel_run")
  end

  # The full handshake a real client makes, then the call; the raw result,
  # since a failed call is an error result the caller must read.
  def call_tool(name, **arguments)
    headers = { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream" }
    post "/mcp/admin", headers:, params: JSON.generate(
      jsonrpc: "2.0", id: 1, method: "initialize",
      params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "spec", version: "1" } }
    )
    headers["HTTP_MCP_SESSION_ID"] = response.headers["mcp-session-id"]
    post "/mcp/admin", headers:, params: JSON.generate(jsonrpc: "2.0", method: "notifications/initialized")
    post "/mcp/admin", headers:, params: JSON.generate(
      jsonrpc: "2.0", id: 2, method: "tools/call", params: { name:, arguments: }
    )
    body = response.body
    body = body.lines.find { |line| line.start_with?("data:") }.delete_prefix("data:") if body.start_with?("event:", "data:")
    JSON.parse(body).fetch("result")
  end

  it "answers quota reads without a workspace and reports an unavailable observer" do
    host! "127.0.0.1"
    usage = { "observedAt" => "2026-12-13T12:00:00Z", "windows" => [] }
    allow(Orchestrator::Runner.local).to receive(:subscription_usage).with("claude").and_return(usage)
    allow(Orchestrator::Runner.local).to receive(:subscription_usage).with("codex").and_return(nil)

    expect(call_tool("get_subscription_usage", driver: "claude").fetch("structuredContent")).to eq(usage)
    expect(call_tool("get_subscription_usage", driver: "codex")).to include(
      "isError" => true, "structuredContent" => include("error" => "subscription_usage_unavailable")
    )
    expect(Orchestrator::RunMcpServer::TOOLS.map(&:tool_name)).not_to include("get_subscription_usage")
  end

  describe "reopen_session" do
    before { host! "127.0.0.1" }

    let(:workspace) { create_workspace(prefix: "reopen") }
    let(:run) do
      create_run(workspace:, prefix: "reopen", status: "completed", worktree_name: "fix-a1b2", branch_name: "paneyard/fix-a1b2",
        source_root: workspace.repository_path, target_root: "/worktrees/fix-a1b2")
    end

    it "queues a closed run again and says which worktree it will get" do
      allow(Orchestrator::Runner.local).to receive(:worktree_registered?).and_return(false)
      allow(Orchestrator::Runner.local).to receive(:branch_exists?).and_return(true)

      result = call_tool("reopen_session", runId: run.run_id, workspace: workspace.name)

      expect(result["isError"]).to be_falsey
      expect(result["structuredContent"]).to include("runId" => run.run_id, "status" => "queued", "worktree" => "recreated",
        "branch" => "paneyard/fix-a1b2", "queuedBehind" => 0, "capacity" => include("limit" => 4))
      expect(run.reload.status).to eq("queued")
    end

    it "explains why a run cannot be reopened" do
      _run, _session = create_run_and_session(run:)

      result = call_tool("reopen_session", runId: run.run_id, workspace: workspace.name)

      expect(result["isError"]).to be(true)
      expect(result["structuredContent"]).to include("error" => "not_reopenable", "message" => include("still has a live session"))
    end
  end

  describe "cancel_run" do
    before { host! "127.0.0.1" }

    let(:workspace) { create_workspace(prefix: "cancel") }

    it "stops a queued run and says why, which get_run then shows" do
      run = create_run(workspace:, prefix: "cancel", status: "queued")

      result = call_tool("cancel_run", runId: run.run_id, workspace: workspace.name)

      expect(result["isError"]).to be_falsey
      expect(result["structuredContent"]).to include("runId" => run.run_id, "status" => "stopped",
        "stopReason" => Orchestrator::RunCancel::REASON)
      shown = call_tool("get_run", runId: run.run_id, workspace: workspace.name)
      expect(shown["structuredContent"]).to include("status" => "stopped", "stopReason" => Orchestrator::RunCancel::REASON)
    end

    it "refuses a run that has launched, pointing at close_session" do
      run, _session = create_run_and_session(run: create_run(workspace:, prefix: "cancel", status: "running"))

      result = call_tool("cancel_run", runId: run.run_id, workspace: workspace.name)

      expect(result["isError"]).to be(true)
      expect(result["structuredContent"]).to include("error" => "not_cancellable", "message" => include("close_session"))
      expect(run.reload.status).to eq("running")
    end
  end

  describe "register_workspace" do
    before { host! "127.0.0.1" }

    def register(path)
      call_tool("register_workspace", path:)
    end

    it "registers an existing checkout over the wire from its path alone" do
      repository = File.realpath(create_source_checkout(name: "over-the-wire"))

      result = register(repository)

      expect(result["isError"]).to be_falsey
      expect(result["structuredContent"]).to include(
        "name" => "over-the-wire", "repositoryPath" => repository, "defaultBaseBranch" => "main",
        "originUrl" => "https://example.test/paneyard.git"
      )
      expect(Workspace.find_by(name: "over-the-wire")&.repository_path).to eq(repository)
    end

    it "creates nothing for a directory that is not a checkout, and says why" do
      empty = Dir.mktmpdir("no-checkout")

      result = register(empty)

      expect(result["isError"]).to be(true)
      expect(result["structuredContent"]["problems"].map { |problem| problem["code"] }).to eq(%w[not_git])
      expect(Workspace.count).to eq(0)
    end
  end
  describe "register_runner" do
    before { host! "127.0.0.1" }

    let(:runtime_root) { Dir.mktmpdir("registered-runner") }
    let!(:workspace) { create_workspace(name: "app", repository_path: create_source_checkout) }

    def register(url, **arguments)
      call_tool("register_runner", name: "mac", url:, orchestratorUrl: "https://box.tailnet.ts.net/", **arguments)
    end

    it "records a runner that answers, with each checkout it names checked there, and again idempotently" do
      there = create_source_checkout(name: "app-on-mac")

      with_runner_endpoint(runner: Orchestrator::Runner::Local.new(runtime_root:)) do |url|
        result = register(url, checkouts: [ { workspace: "app", path: there }, { workspace: "nope", path: there } ])

        expect(result["isError"]).to be_falsey, result.to_s
        expect(result["structuredContent"]).to include(
          "name" => "mac", "url" => url, "orchestratorUrl" => "https://box.tailnet.ts.net", "hostname" => Socket.gethostname,
          "checkouts" => [ { "workspace" => "app", "repositoryPath" => File.realpath(there) } ]
        )
        expect(result.dig("structuredContent", "problems")).to contain_exactly(include("workspace" => "nope", "code" => "workspace_not_found"))

        runner = RegisteredRunner.find_by!(name: "mac")
        expect(runner).to have_attributes(kind: "remote", url:, orchestrator_url: "https://box.tailnet.ts.net")
        expect(workspace.repository_path_for(runner)).to eq(File.realpath(there))
        expect(Orchestrator::RunSessionRunner.mcp_url(runner)).to eq("https://box.tailnet.ts.net/mcp")

        # Every plugin start registers again: the same runner, nothing doubled.
        again = register(url, checkouts: [ { workspace: "app", path: there } ])
        expect(again["isError"]).to be_falsey
        expect(RegisteredRunner.remote.count).to eq(1)
        expect(runner.workspace_checkouts.count).to eq(1)
      end
    end

    it "reports a checkout that is not a repository there, and records the runner anyway" do
      with_runner_endpoint(runner: Orchestrator::Runner::Local.new(runtime_root:)) do |url|
        result = register(url, checkouts: [ { workspace: "app", path: Dir.mktmpdir("not-a-repo") } ])

        expect(result.dig("structuredContent", "problems").sole).to include("workspace" => "app", "code" => "not_git")
        expect(RegisteredRunner.find_by!(name: "mac").workspace_checkouts).to be_empty
      end
    end

    it "saves nothing when the runner does not answer, and never takes the local runner's name" do
      closed = TCPServer.new("127.0.0.1", 0).then { |server| server.addr[1].tap { server.close } }

      unreachable = register("http://127.0.0.1:#{closed}")
      local = call_tool("register_runner", name: "local", url: "http://127.0.0.1:#{closed}", orchestratorUrl: "http://x")

      expect(unreachable["isError"]).to be(true)
      expect(unreachable.dig("structuredContent", "message")).to include("did not answer, so nothing was registered")
      expect(local.dig("structuredContent", "message")).to include("local runner's name")
      expect(RegisteredRunner.remote).to be_empty
    end
  end
end
