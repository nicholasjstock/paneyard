require "rails_helper"
require "timeout"
require_relative "../../lib/paneyard_plugin/cli"

# `paneyard attach <run>` on a process-backend job, end to end in process:
# the real CLI view (PaneyardPlugin::Cli, AttachView) talking to /mcp/admin
# through a client whose calls are this app's own tools, and a real
# script/process_session around the fake agent. Attaching follows the job
# without stopping it; a typed line goes into its inbox and is delivered;
# /takeover and `paneyard takeover` take it over as attach used to; ctrl+c
# detaches and leaves it running.
RSpec.describe "paneyard attach on a process-backend job", type: :request do
  include_context "launched runs"

  around do |example|
    conversations = Dir.mktmpdir("fake-agent-conversations")
    saved = ENV.to_h.slice("FAKE_AGENT_CONVERSATIONS_DIR", "FAKE_AGENT_WORK_SECONDS", "FAKE_AGENT_MODE")
    # Each turn takes long enough that a line typed at once arrives mid-turn.
    ENV.update("FAKE_AGENT_CONVERSATIONS_DIR" => conversations, "FAKE_AGENT_WORK_SECONDS" => "1.5", "FAKE_AGENT_MODE" => "manual")
    Orchestrator::Runner::Process.agent_command = [ RbConfig.ruby, Rails.root.join("script", "fake_agent").to_s ]
    example.run
  ensure
    Run.find_each { |run| run.run_sessions.each { |session| Orchestrator::RunSessionRunner.kill_process(session) if session.pid } }
    Orchestrator::Runner::Process.agent_command = nil
    %w[FAKE_AGENT_CONVERSATIONS_DIR FAKE_AGENT_WORK_SECONDS FAKE_AGENT_MODE].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
    FileUtils.rm_rf(conversations)
  end

  let(:state) { Dir.mktmpdir("paneyard-attach-state") }
  let(:out) { StringIO.new }
  let(:execs) { [] }

  after { FileUtils.rm_rf(state) }

  # PaneyardPlugin::Client's calls, answered by this app's /mcp/admin. Before
  # each get_run it plays the first of `steps` whose condition holds, so the
  # scenario advances in the CLI's own thread.
  class AttachSpecClient
    def initialize(example, workspace, steps)
      @example = example
      @workspace = workspace
      @steps = steps
    end

    def runs(include_finished:, limit:)
      [ [ { "name" => @workspace }, admin("list_runs", workspace: @workspace, includeFinished: include_finished, limit:) ] ]
    end

    def run(run_id, workspace:, transcript_from: nil)
      if (step = @steps.first) && step[:when].call
        @steps.shift
        step[:then].call
      end
      admin("get_run", runId: run_id, workspace:, **{ transcriptFrom: transcript_from }.compact)
    end

    def send_message(run_id, workspace:, message:)
      admin("send_session_message", runId: run_id, workspace:, message:)
    end

    def take_over(run_id, workspace:)
      admin("take_over_session", runId: run_id, workspace:)
    end

    private

    def admin(tool, **arguments)
      @example.mcp_call("/mcp/admin", tool, **arguments)
    end
  end

  def queue_process(task)
    run_id = nil
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      run_id = mcp_call("/mcp/admin", "queue_run", task:, workspace: workspace.name, backend: "process").fetch("runId")
    end
    Run.find_by!(run_id:)
  end

  def paneyard(*argv, input:, steps: [])
    env = { "HERDR_PLUGIN_STATE_DIR" => state, "HERDR_PLUGIN_CONFIG_DIR" => state, "PATH" => ENV["PATH"] }
    cli = PaneyardPlugin::Cli.new(env:, out:, input:, poll_seconds: 0.1, exec: ->(cwd, command, args) { execs << [ cwd, command, args ] })
    allow(cli).to receive(:connect!).and_return(AttachSpecClient.new(self, workspace.name, steps))
    Timeout.timeout(30) { cli.call(argv) }
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def inbox(session, *path)
    Dir.glob(File.join(Orchestrator::Runner.local.runtime_root, "process-sessions", session.herdr_pane_id.delete_prefix("process//"), "inbox", *path))
  end

  it "follows the transcript, status and reports live, delivers a typed line, and detaches leaving the job running" do
    run = queue_process("Watch me work")
    session = run.live_session
    typed, typing = IO.pipe
    # Typed straight away: the agent is still on its first turn.
    typing.puts("The bug is in parser.rb:42")

    status = paneyard("attach", run.run_id, input: typed, steps: [
      { when: -> { out.string.include?("fake agent read: The bug is in parser.rb:42") },
        then: -> { report(run, "blocked", "Which parser do you mean?") } },
      # ctrl+c, once the report and the idle agent have been shown.
      { when: -> { out.string.include?("Which parser do you mean?") && out.string.scan(/#{run.run_id}: (\w+) ──/).last == [ "idle" ] },
        then: -> { raise Interrupt } }
    ])

    expect(status).to eq(0)
    text = out.string
    expect(text).to include("# Task", "Watch me work", "#{run.run_id}: working ──", "(queued: the agent is mid-turn",
      "(the agent picked up your message: The bug is in parser.rb:42)", "fake agent read: The bug is in parser.rb:42",
      "report: blocked", "Which parser do you mean?", "#{run.run_id}: idle ──", "Detached from #{run.run_id}; it keeps running.")
    # Queued before the transcript showed it delivered.
    expect(text.index("(queued:")).to be < text.index("(the agent picked up your message")
    # The typed line went through the inbox and was delivered.
    expect(inbox(session, "*.json")).to be_empty
    expect(inbox(session, "delivered", "*.json").map { |path| JSON.parse(File.read(path))["text"] }).to include(include("The bug is in parser.rb:42"))

    # Detaching left it alone: still running, never taken over, still taking input.
    expect(session.reload).to be_live
    expect(session).not_to be_taken_over
    expect(alive?(session.pid)).to be(true)
    Orchestrator::RunSessionRunner.prompt!(session, "still there?")
    expect(wait_for { Orchestrator::RunSessionRunner.snapshot(session, lines: 200).to_s.include?("fake agent read: still there?") }).to be(true)
  end

  it "takes the job over with /takeover typed in the view, as attach used to" do
    run = queue_process("Take me over from the view")
    session = run.live_session
    pid = session.pid
    typed, typing = IO.pipe
    typing.puts("/takeover")

    expect(paneyard("attach", run.run_id, input: typed)).to eq(0)

    expect(execs.size).to eq(1)
    cwd, command, args = execs.first
    expect([ cwd, command ]).to eq([ run.target_root, "claude" ])
    expect(args).to include("--resume", session.cli_session_id)
    expect(alive?(pid)).to be(false)
    expect(session.reload).to be_live
    expect(session).to be_taken_over
    expect(out.string).to include("Took #{run.run_id} over")
  end

  it "takes the job over with paneyard takeover" do
    run = queue_process("Take me over directly")
    session = run.live_session

    expect(paneyard("takeover", run.run_id, input: StringIO.new)).to eq(0)

    expect(execs.first.first(2)).to eq([ run.target_root, "claude" ])
    expect(alive?(session.pid)).to be(false)
    expect(session.reload).to be_taken_over
  end

  it "reads the transcript by position through get_run's transcriptFrom" do
    run = queue_process("Read me by position")
    wait_for { Orchestrator::RunSessionRunner.snapshot(run.live_session, lines: 200).to_s.include?("fake agent read:") }

    whole = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, transcriptFrom: 0).fetch("transcript")
    expect(whole).to include("from" => 0, "next" => whole["lines"].size, "agentStatus" => be_in(%w[working idle]), "exited" => false)
    expect(whole["lines"]).to include("fake agent read: Read me by position")
    rest = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, transcriptFrom: 2).fetch("transcript")
    expect(rest["lines"]).to eq(whole["lines"].drop(2).first(rest["lines"].size))
    tail = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, transcriptFrom: -1).fetch("transcript")
    expect(tail).to include("from" => tail["next"] - 1, "lines" => [ be_a(String) ])
    expect(mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)).not_to have_key("transcript")
  end
end
