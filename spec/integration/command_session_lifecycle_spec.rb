require "rails_helper"
require "socket"
require "timeout"
require_relative "../../lib/paneyard_plugin/cli"

# A command session end to end in process, with real processes and no herdr:
# queue_run's kind command over /mcp/admin, dispatch on its own slots, the
# runner's checkout and script/command_session, get_run (state, exit status,
# log, out files, port), the reconciler completing it, cancel_run killing its
# process group, a timeout, and `paneyard attach` following its log.
RSpec.describe "a command session's lifecycle", type: :request do
  include_context "launched runs"

  before { allow(Orchestrator::Runner::ShellEnvironment).to receive(:for) { |env| env } }

  around do |example|
    conversations = Dir.mktmpdir("fake-agent-conversations")
    saved = ENV.to_h.slice("FAKE_AGENT_CONVERSATIONS_DIR", "FAKE_AGENT_MODE", "PANEYARD_MAX_CONCURRENT_RUNS", "PANEYARD_MAX_CONCURRENT_COMMANDS")
    ENV.update("FAKE_AGENT_CONVERSATIONS_DIR" => conversations, "FAKE_AGENT_MODE" => "manual")
    Orchestrator::Runner::Process.agent_command = [ RbConfig.ruby, Rails.root.join("script", "fake_agent").to_s ]
    example.run
  ensure
    Run.find_each do |run|
      run.run_sessions.each do |session|
        next unless session.herdr_pane_id

        Orchestrator::Runner.local.close_workspace(session.herdr_pane_id)
      end
    end
    Orchestrator::Runner::Process.agent_command = nil
    %w[FAKE_AGENT_CONVERSATIONS_DIR FAKE_AGENT_MODE PANEYARD_MAX_CONCURRENT_RUNS PANEYARD_MAX_CONCURRENT_COMMANDS].each do |key|
      saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key)
    end
    FileUtils.rm_rf(conversations)
  end

  def queue(**arguments)
    run_id = nil
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      run_id = mcp_call("/mcp/admin", "queue_run", workspace: workspace.name, **arguments).fetch("runId")
    end
    Run.find_by!(run_id:)
  end

  def get_run(run, **arguments)
    mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, **arguments)
  end

  def reconcile
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) { RunSessionReconcileJob.perform_now }
  end

  def until_ended(run)
    wait_for(timeout: 15) do
      reconcile
      run.reload.terminal?
    end
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  it "runs a command in a checkout, reports exit 0 with its log and out files, and merges or hands off nothing" do
    allow(Orchestrator::WorktreeJanitor).to receive(:release!).and_call_original
    run = queue(kind: "command", command: "echo checking; echo \"$MODE\"; echo '{\"status\":\"complete\"}' > \"$PANEYARD_OUT/summary.json\"",
      env: { "MODE" => "fast" })
    session = run.live_session

    expect(run).to have_attributes(status: "running", launcher_variant: "command", branch_name: nil, worktree_name: nil,
      base_sha: `git -C #{workspace.repository_path} rev-parse main`.strip)
    expect(session).to have_attributes(driver: "command", herdr_pane_id: start_with("command//"), capability_token_digest: nil)

    until_ended(run)
    expect(run).to have_attributes(status: "completed")
    expect(session.reload).to have_attributes(outcome: "done", exit_status: 0, result: "The command exited with status 0.")

    detail = get_run(run)
    expect(detail).to include("kind" => "command", "driver" => "command", "status" => "completed")
    expect(detail["command"]).to include("state" => "ended", "exitStatus" => 0, "ref" => "main", "env" => [ "MODE" ],
      "logTail" => "checking\nfast", "outFiles" => [ { "path" => "summary.json", "bytes" => 22 } ])
    expect(get_run(run, outFile: "summary.json")["outFile"]).to include("content" => "{\"status\":\"complete\"}\n")
    expect(get_run(run, transcriptFrom: 0)["transcript"]).to include("lines" => [ "checking", "fast" ], "exited" => true)

    # Nothing merged back or handed off: no branch, no worktree of the
    # repository, no handoff, no checkpoints; its own checkout is gone.
    expect(`git -C #{workspace.repository_path} branch --format='%(refname:short)'`.split).to eq([ "main" ])
    expect(`git -C #{workspace.repository_path} worktree list`.lines.size).to eq(1)
    expect(detail).not_to include("handoff", "branch")
    expect(run.checkpoints).to be_empty
    expect(File.exist?(run.target_root)).to be(false)
    expect(Orchestrator::WorktreeJanitor.release!(run)).to be(false)
    expect(Orchestrator::SessionReopen.problem(run)).to include("command session")
  end

  it "reports a non-zero exit as failed" do
    run = queue(kind: "command", command: "echo broken >&2; exit 4", task: "a failing check")
    until_ended(run)

    expect(run).to have_attributes(status: "failed", task: "a failing check")
    expect(get_run(run)["command"]).to include("state" => "ended", "exitStatus" => 4, "logTail" => "broken")
  end

  it "gives a server a free port it can bind, takes no agent slot, and cancel_run kills its whole process group" do
    ENV["PANEYARD_MAX_CONCURRENT_RUNS"] = "1"
    ENV["PANEYARD_MAX_CONCURRENT_COMMANDS"] = "1"
    server = queue(kind: "command", port: true,
      command: %(sleep 300 & echo $! > "$PANEYARD_OUT/child.pid"; exec ruby -rsocket -e 'server = TCPServer.new("127.0.0.1", Integer(ENV["PORT"])); puts "listening on #{'#{ENV["PORT"]}'}"; $stdout.flush; loop { c = server.accept; c.puts "preview"; c.close }'))
    session = server.live_session
    port = get_run(server)["command"].fetch("port")
    expect(session.port).to eq(port)
    expect(wait_for(timeout: 10) { get_run(server)["command"]["logTail"].to_s.include?("listening on #{port}") }).to be(true)
    expect(TCPSocket.new("127.0.0.1", port).gets).to eq("preview\n")
    expect(get_run(server)).to include("status" => "running", "command" => include("state" => "up", "longLived" => true, "timeoutMinutes" => 1440))

    # Long-lived: no agent slot and no command slot. An agent job and an
    # ordinary command still start beside it.
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    agent = queue(task: "Work beside the preview", backend: "process")
    expect(agent.reload).to have_attributes(status: "running")
    check = queue(kind: "command", command: "sleep 30")
    expect(check.reload.status).to eq("running")
    # The ordinary command took the one command slot.
    waiting = queue(kind: "command", command: "true")
    expect(waiting.reload.status).to eq("queued")

    child = File.read(File.join(get_run(server)["command"].fetch("outDir"), "child.pid")).to_i
    expect(alive?(child)).to be(true)
    cancelled = mcp_call("/mcp/admin", "cancel_run", runId: server.run_id, workspace: workspace.name)
    expect(cancelled).to include("status" => "stopped", "stopReason" => "Cancelled by the operator.")
    expect(wait_for { !alive?(child) && !alive?(session.pid) }).to be(true)
    expect { TCPSocket.new("127.0.0.1", port) }.to raise_error(Errno::ECONNREFUSED)
    expect(session.reload).to have_attributes(outcome: "failed", result: start_with("The command was stopped"))
    expect(get_run(server)["command"]).to include("state" => "ended")

    # Its slot freed, the waiting command starts.
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      mcp_call("/mcp/admin", "cancel_run", runId: check.run_id, workspace: workspace.name)
    end
    expect(waiting.reload.status).not_to eq("queued")
  end

  it "ends a command at its timeout" do
    allow_any_instance_of(Run).to receive(:timeout_minutes) { |run| run.command? ? 0.02 : nil }
    run = queue(kind: "command", command: "echo waiting; sleep 300")
    until_ended(run)

    expect(run).to have_attributes(status: "failed")
    expect(run.latest_session.result).to start_with("The command was ended at its timeout")
  end

  it "is the operator's: refused from a run session, and wrong options are refused" do
    agent = queue(task: "An agent", backend: "process")
    token = session_token(agent)
    post "/mcp/run", headers: { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream",
                                "HTTP_AUTHORIZATION" => "Bearer #{token}" },
      params: JSON.generate(jsonrpc: "2.0", id: 2, method: "tools/call",
        params: { name: "queue_run", arguments: { kind: "command", command: "true", workspace: workspace.name } })
    expect(response.body).to include("only the operator")
    expect(Run.where(launcher_variant: "command")).to be_empty

    errors = [ { kind: "command" }, { kind: "command", command: "true", driver: "codex" },
               { kind: "command", command: "true", env: { "PORT" => "1" } }, { task: "x", command: "true" } ].map do |arguments|
      post "/mcp/admin", headers: { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream" },
        params: JSON.generate(jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "queue_run", arguments: { workspace: workspace.name, **arguments } })
      response.body
    end
    expect(errors).to all(include("isError"))
    expect(Run.where(launcher_variant: "command")).to be_empty
  end

  describe "paneyard attach" do
    let(:state) { Dir.mktmpdir("paneyard-attach-state") }
    let(:out) { StringIO.new }

    after { FileUtils.rm_rf(state) }

    class CommandAttachClient
      def initialize(example, workspace)
        @example = example
        @workspace = workspace
      end

      def runs(include_finished:, limit:)
        [ [ { "name" => @workspace }, admin("list_runs", workspace: @workspace, includeFinished: include_finished, limit:) ] ]
      end

      def run(run_id, workspace:, transcript_from: nil)
        admin("get_run", runId: run_id, workspace:, **{ transcriptFrom: transcript_from }.compact)
      end

      def send_message(*)
        raise "a command takes no input"
      end

      private

      def admin(tool, **arguments)
        @example.mcp_call("/mcp/admin", tool, **arguments)
      end
    end

    it "follows the log live until the command ends, and sends nothing typed" do
      run = queue(kind: "command", command: "for i in 1 2 3; do echo line $i; sleep 0.3; done; exit 2")
      typed, typing = IO.pipe
      typing.puts("hello")
      env = { "HERDR_PLUGIN_STATE_DIR" => state, "HERDR_PLUGIN_CONFIG_DIR" => state, "PATH" => ENV["PATH"] }
      cli = PaneyardPlugin::Cli.new(env:, out:, input: typed, poll_seconds: 0.1)
      allow(cli).to receive(:connect!).and_return(CommandAttachClient.new(self, workspace.name))

      expect(Timeout.timeout(30) { cli.call([ "attach", run.run_id ]) }).to eq(0)
      text = out.string
      expect(text).to include("Attached to command #{run.run_id}", "line 1", "line 2", "line 3", "(a command takes no input)",
        "#{run.run_id} is finished (failed), exit status 2; nothing more to follow.")
      expect(text.index("line 1")).to be < text.index("line 3")
      expect(run.reload.status).to eq("failed")
    end
  end
end
