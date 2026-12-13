require "rails_helper"

# queue_run's files, end to end: queued over /mcp/admin, written into the
# job's scratch folder before its session starts, named in its prompt, and
# gone with the scratch folder; on the herdr backend (fake herdr) and the
# process backend (the fake agent as a headless claude).
RSpec.describe "a job's brief files", type: :request do
  include_context "launched runs"

  let(:files) { { "brief.md" => "Combine these.\n", "inputs/run-146.md" => "conflict: é\n" } }

  around do |example|
    conversations = Dir.mktmpdir("fake-agent-conversations")
    saved = ENV.to_h.slice("FAKE_AGENT_CONVERSATIONS_DIR", "FAKE_AGENT_WORK_SECONDS")
    ENV.update("FAKE_AGENT_CONVERSATIONS_DIR" => conversations, "FAKE_AGENT_WORK_SECONDS" => "0.1")
    Orchestrator::Runner::Process.agent_command = [ RbConfig.ruby, Rails.root.join("script", "fake_agent").to_s ]
    example.run
  ensure
    Run.find_each { |run| run.run_sessions.each { |session| Orchestrator::RunSessionRunner.kill_process(session) if session.pid } }
    Orchestrator::Runner::Process.agent_command = nil
    %w[FAKE_AGENT_CONVERSATIONS_DIR FAKE_AGENT_WORK_SECONDS].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
    FileUtils.rm_rf(conversations)
  end

  def queue(**arguments)
    result = nil
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      result = mcp_call("/mcp/admin", "queue_run", task: "Do it [fake-agent: manual]", workspace: workspace.name, **arguments)
    end
    [ Run.find_by!(run_id: result.fetch("runId")), result ]
  end

  def scratch(run)
    File.join(File.realpath(Orchestrator::Runner.local.runtime_root), "scratch", run.run_id)
  end

  def prompt(run)
    File.read(run.latest_session.prompt_path)
  end

  def expect_files_where_told(run)
    dir = File.join(scratch(run), "brief")
    expect(prompt(run)).to include("# Instructions from the caller", "Brief files, part of what you are asked (read them): in `#{dir}`: " \
      "`brief.md` (15 bytes), `inputs/run-146.md` (13 bytes).")
    files.each { |name, content| expect(File.binread(File.join(dir, name))).to eq(content.b) }
    # Nothing in the worktree, ignored or not.
    expect(`git -C #{run.target_root} status --porcelain --ignored`).to eq("")
    expect(Dir.glob("**/{brief.md,run-146.md}", base: run.target_root)).to be_empty
    dir
  end

  it "writes them for a herdr job, gives it PANEYARD_BRIEF_DIR, reports names and sizes, and removes them with the scratch folder", :fake_herdr do
    run, queued = queue(files:, instructions: "Mind the conflicts.")
    listing = [ { "name" => "brief.md", "bytes" => 15 }, { "name" => "inputs/run-146.md", "bytes" => 13 } ]

    dir = expect_files_where_told(run)
    expect(prompt(run)).to include("Mind the conflicts.\n\nBrief files")
    args = fake_herdr.requests_for("agent.start").last.fetch("args")
    expect(JSON.parse(args[args.index("--settings") + 1]).dig("env", "PANEYARD_BRIEF_DIR")).to eq(dir)
    expect(queued["files"]).to eq(listing)
    detail = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)
    expect(detail["files"]).to eq(listing)
    expect(detail.to_json).not_to include("Combine these")

    # A reopened run gets them again, even if its folder went with the worktree.
    Orchestrator::SessionClose.call(run)
    expect(File.exist?(scratch(run))).to be(false)
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) { Orchestrator::SessionReopen.call(run.reload) }
    expect(File.read(File.join(dir, "brief.md"))).to eq("Combine these.\n")

    Orchestrator::SessionClose.call(run.reload)
    expect(File.exist?(dir)).to be(false)
  end

  it "writes them for a process job, with PANEYARD_BRIEF_DIR in its environment" do
    run, = queue(files:, backend: "process")

    dir = expect_files_where_told(run)
    environ = "/proc/#{run.live_session.pid}/environ"
    expect(File.binread(environ).split("\0")).to include("PANEYARD_BRIEF_DIR=#{dir}") if File.exist?(environ)

    Orchestrator::SessionClose.call(run)
    expect(File.exist?(dir)).to be(false)
  end

  it "leaves a job with no files as it was", :fake_herdr do
    run, queued = queue

    expect(prompt(run)).not_to include("Brief files", "# Instructions from the caller")
    args = fake_herdr.requests_for("agent.start").last.fetch("args")
    expect(JSON.parse(args[args.index("--settings") + 1]).fetch("env").keys).to eq(%w[TMPDIR PANEYARD_SCRATCH])
    expect(File.exist?(File.join(scratch(run), "brief"))).to be(false)
    expect(queued).not_to have_key("files")
    expect(mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)).not_to have_key("files")
  end

  it "takes them from a run session too, and refuses them past a limit or for a command session, queuing nothing", :fake_herdr do
    run, = queue
    queued = mcp_call("/mcp/run", "queue_run", token: session_token(run), task: "Follow up", files: { "a.md" => "a" })
    expect(queued["files"]).to eq([ { "name" => "a.md", "bytes" => 1 } ])

    count = Run.count
    [ { files: { "../a" => "" } }, { files: { "a" => "x" * 200_001 } }, { files: { "a" => "x" }, kind: "command", command: "true" } ].each do |arguments|
      result = McpTools::QueueRunTool.call(server_context: {}, task: "t", workspace: workspace.name, **arguments)
      expect(result.to_h[:isError]).to be(true)
    end
    expect(Run.count).to eq(count)
  end

  it "advertises files in tools/list, and takes the full limit escaped past the transport's usual 4 MiB" do
    schema = McpTools::QueueRunTool.input_schema.to_h
    expect(schema.dig(:properties, :files, :type)).to eq("object")
    expect(Orchestrator::AdminMcpServer::TOOLS).to include(McpTools::QueueRunTool)

    full = (1..5).to_h { |i| [ "f#{i}", "é" * 200_000 ] }
    body = JSON.generate({ jsonrpc: "2.0", id: 2, method: "tools/call",
      params: { name: "queue_run", arguments: { task: "Big", workspace: workspace.name, backend: "process", files: full } } },
      script_safe: false).gsub("é") { format("%cu%04x", 92, "é".ord) }
    expect(body.bytesize).to be > 4 * 1024 * 1024

    post "/mcp/admin", params: body, headers: { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream" }

    expect(response).to have_http_status(:ok)
    expect(Run.find_by!(task: "Big").brief_files).to eq(full)
  end
end
