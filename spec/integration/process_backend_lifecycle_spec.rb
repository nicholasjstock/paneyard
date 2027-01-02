require "rails_helper"

# A run on the process backend (docs/process-backend.md), end to end in
# process with no herdr at all: queue_run with backend process over
# /mcp/admin, dispatch, a plain-git worktree, RunSessionRunner.start!
# spawning script/process_session around the fake agent speaking stream-json
# (claude -p / codex exec --json), status, session id and usage read back from
# the stream, a message in, a restart of Paneyard's own runner object,
# reopen with --resume, take-over (`paneyard takeover`), the permission prompt,
# a crash, and Close session with the janitor.
#
# HERDR_SOCKET_PATH points at a socket that does not exist (spec_helper), so
# any herdr call would fail: none is made. bin/sandbox verify drives a
# process-backend run out of process, with the agent reporting over real HTTP.
RSpec.describe "a process-backend run's lifecycle", type: :request do
  include_context "launched runs"

  around do |example|
    conversations = Dir.mktmpdir("fake-agent-conversations")
    saved = ENV.to_h.slice("FAKE_AGENT_CONVERSATIONS_DIR", "FAKE_AGENT_WORK_SECONDS", "FAKE_AGENT_MODE")
    ENV.update("FAKE_AGENT_CONVERSATIONS_DIR" => conversations, "FAKE_AGENT_WORK_SECONDS" => "0.1", "FAKE_AGENT_MODE" => "manual")
    Orchestrator::Runner::Process.agent_command = [ RbConfig.ruby, Rails.root.join("script", "fake_agent").to_s ]
    example.run
  ensure
    Run.find_each { |run| run.run_sessions.each { |session| Orchestrator::RunSessionRunner.kill_process(session) if session.pid } }
    Orchestrator::Runner::Process.agent_command = nil
    %w[FAKE_AGENT_CONVERSATIONS_DIR FAKE_AGENT_WORK_SECONDS FAKE_AGENT_MODE].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
    FileUtils.rm_rf(conversations)
  end

  def queue_process(task, **options)
    run_id = nil
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      run_id = mcp_call("/mcp/admin", "queue_run", task:, workspace: workspace.name, backend: "process", **options).fetch("runId")
    end
    Run.find_by!(run_id:)
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def refreshed(session)
    Orchestrator::RunSessionRunner.refresh!(session.reload)
  end

  def runner
    Orchestrator::Runner.local
  end

  def transcript(session)
    Orchestrator::RunSessionRunner.snapshot(session.reload, lines: 200).to_s
  end

  it "starts a headless claude without herdr, reads its status and cost, takes a message, and closes" do
    run = queue_process("Exercise the process backend")
    session = run.live_session

    expect(run).to have_attributes(status: "running", backend: "process", job_config: include("backend" => "process", "timeout_minutes" => 240))
    expect(session).to have_attributes(status: "running", herdr_pane_id: start_with("process//"), cli_session_id: start_with("fake-"))
    expect(Process.getpgid(session.pid)).to eq(session.pid)
    expect(alive?(session.pid)).to be(true)
    # A plain git worktree beside the repository, on the run's branch.
    expect(run.target_root).to include("/.paneyard-worktrees/")
    expect(`git -C #{run.target_root} rev-parse --abbrev-ref HEAD`.strip).to eq(run.branch_name)
    expect(transcript(session)).to include("> ", "# Task", "fake agent read:")

    expect(wait_for { refreshed(session).agent_status == "idle" }).to be(true)
    expect(session.usage).to include("cost_usd" => 0.0125, "turns" => 1, "input_tokens" => 1000, "output_tokens" => 200)

    sent = mcp_call("/mcp/admin", "send_session_message", runId: run.run_id, workspace: workspace.name, message: "The bug is in parser.rb:42")
    expect(sent).to include("submitted" => true)
    expect(wait_for { transcript(session).include?("fake agent read: The bug is in parser.rb:42") }).to be(true)
    expect(wait_for { refreshed(session).usage["turns"] == 2 }).to be(true)
    expect(session.usage["cost_usd"]).to eq(0.025)

    detail = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)
    expect(detail).to include("backend" => "process", "transcriptTail" => include("parser.rb:42"))
    expect(detail.dig("session", "usage")).to include("costUsd" => 0.025)
    expect(detail.dig("session", "attach", "command")).to eq("paneyard attach #{run.run_id}")

    # Structured events, paged by position while the session runs.
    live = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, eventsFrom: 0).fetch("events")
    expect(live).to include("schema" => 1, "from" => 0, "source" => "process_stream", "agentStatus" => "idle", "exited" => false)
    expect(live["events"].map { |e| e["seq"] }).to eq((0...live["next"]).to_a)
    expect(live["events"].first).to include("kind" => "status", "state" => "launch", "attempt" => 1)
    expect(live["events"].map { |e| e["kind"] }).to include("input", "message", "status")
    expect(live["events"].find { |e| e["kind"] == "input" && e["text"].include?("parser.rb:42") }).to be_present
    caught_up = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, eventsFrom: live["next"]).fetch("events")
    expect(caught_up).to include("from" => live["next"], "next" => live["next"], "events" => [])

    expect(Orchestrator::SessionClose.call(run)).to include(worktree: "removed")
    expect(session.reload).to be_ended
    expect(session.last_screen).to include("parser.rb:42")

    # An ended run is still readable: the events and the raw transcript.
    ended = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, eventsFrom: 0, transcriptFrom: 0)
    expect(ended["events"]).to include("source" => "process_stream", "exited" => true)
    expect(ended["events"]["events"].first(live["next"]).map { |e| e["seq"] }).to eq((0...live["next"]).to_a)
    expect(ended.dig("transcript", "lines")).to include(a_string_matching(/parser\.rb:42/))
    expect(ended["transcript"]).to include("exited" => true)
    expect(wait_for { !alive?(session.pid) }).to be(true)
    expect(File.directory?(run.target_root)).to be(false)
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
  end

  it "gives each job its own scratch folder as TMPDIR, stops the server it left running, and removes the folder with the worktree" do
    run = queue_process("Leave a server running [fake-agent: serve]")
    other = queue_process("Another job")
    session = run.live_session
    scratch = File.realpath(File.join(runner.runtime_root, "scratch", run.run_id))
    other_scratch = File.realpath(File.join(runner.runtime_root, "scratch", other.run_id))
    expect(other_scratch).not_to eq(scratch)

    expect(wait_for { transcript(session).include?("left a server running") }).to be(true)
    server = transcript(session)[/left a server running: pid (\d+), TMPDIR #{Regexp.escape(scratch)}$/, 1].to_i
    expect(server).to be_positive
    expect(alive?(server)).to be(true)

    expect(Orchestrator::SessionClose.call(run)).to include(worktree: "removed")

    expect(wait_for { !alive?(server) }).to be(true)
    # Only the server: the session's own processes are its process group's.
    expect(session.reload.result).to start_with("Paneyard stopped what the job left running: `").and end_with("(pid #{server}).")
    expect(session.result.scan("(pid ").size).to eq(1)
    expect(File.exist?(scratch)).to be(false)
    # Another job's folder and session are untouched.
    expect(File.directory?(other_scratch)).to be(true)
    expect(alive?(other.live_session.pid)).to be(true)
  end

  it "keeps the usage of a session that ends before anything looked at it" do
    run = queue_process("End before the reconciler's next look")
    session = run.live_session
    # The first turn is over in the stream, and nothing has refreshed the session.
    expect(wait_for { transcript(session).include?("fake agent read:") && Orchestrator::Runner.for(run).agent_state(session.herdr_pane_id)&.dig("usage", "turns") == 1 }).to be(true)
    expect(session.reload.usage).to be_blank

    Orchestrator::SessionClose.call(run)

    expect(session.reload).to be_ended
    expect(session.usage).to include("cost_usd" => 0.0125, "turns" => 1, "input_tokens" => 1000)
    detail = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)
    expect(detail.dig("session", "usage")).to include("costUsd" => 0.0125)
  end

  it "survives a restart: a new runner finds the session again from its files and pid" do
    run = queue_process("Keep going across a restart")
    session = run.live_session
    wait_for { refreshed(session).agent_status == "idle" }

    # What a restarted Paneyard has: the database row, and a fresh runner.
    # The session process is in a group of its own, not this process's.
    expect(Process.getpgid(session.pid)).not_to eq(Process.getpgid(0))
    Orchestrator::Runner.instance_variable_set(:@local, nil)
    RunSessionReconcileJob.perform_now

    expect(session.reload).to be_live
    expect(session).to have_attributes(agent_status: "idle", usage: include("turns" => 1))
    Orchestrator::RunSessionRunner.prompt!(session, "still there?")
    expect(wait_for { transcript(session).include?("fake agent read: still there?") }).to be(true)
  end

  it "reopens a closed run by resuming its conversation with --resume" do
    run = queue_process("Reopen me")
    first = run.live_session
    conversation = first.cli_session_id
    File.write(File.join(run.target_root, "notes.md"), "uncommitted\n")
    expect(Orchestrator::SessionClose.call(run)).to include(worktree: "kept")

    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      mcp_call("/mcp/admin", "reopen_session", runId: run.run_id, workspace: workspace.name)
    end

    session = run.reload.live_session
    expect(session).not_to eq(first)
    expect(session.cli_session_id).to eq(conversation)
    launch = JSON.parse(File.read(File.join(runner.runtime_root, "process-sessions", session.herdr_pane_id.delete_prefix("process//"), "launch.json")))
    expect(launch["argv"]).to include("--resume", conversation)
    expect(transcript(session)).to include("resuming this conversation")
    expect(File.read(File.join(run.target_root, "notes.md"))).to eq("uncommitted\n")
  end

  it "starts fresh when the conversation cannot be resumed" do
    run = queue_process("Lost conversation")
    first = run.live_session
    File.write(File.join(run.target_root, "notes.md"), "keep the worktree\n")
    Orchestrator::SessionClose.call(run)
    first.update!(cli_session_id: "fake-gone")

    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      mcp_call("/mcp/admin", "reopen_session", runId: run.run_id, workspace: workspace.name)
    end

    session = run.reload.live_session
    expect(session).to have_attributes(status: "running")
    expect(session.cli_session_id).not_to eq("fake-gone")
    # The failed attempt's stream is kept beside the fresh one.
    expect(transcript(session)).to include("No conversation found with session ID: fake-gone", "Lost conversation")
  end

  it "is taken over by the operator (paneyard takeover), which stops it and keeps the session open" do
    run = queue_process("Take me over")
    session = run.live_session
    pid = session.pid

    taken = mcp_call("/mcp/admin", "take_over_session", runId: run.run_id, workspace: workspace.name)

    expect(taken).to include("cwd" => run.target_root, "command" => "claude", "cliSessionId" => session.cli_session_id)
    expect(taken["args"]).to include("--resume", session.cli_session_id, "--mcp-config", "--permission-mode")
    expect(taken["args"]).not_to include("-p")
    expect(alive?(pid)).to be(false)
    expect(session.reload).to be_live
    expect(session).to be_taken_over
    # The stopped process is the operator's doing, not a lost session.
    RunSessionReconcileJob.perform_now
    expect(session.reload).to be_live
    expect(mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name).dig("session", "takenOverAt")).to be_present
  end

  it "refuses to take over a herdr-backend session" do
    run = create_run(workspace:, status: "running")
    session = run.run_sessions.create!(driver: "claude", status: "running", herdr_pane_id: "w1:p1", capability_token_digest: SecureRandom.hex(16))

    expect { Orchestrator::RunSessionRunner.take_over!(session) }.to raise_error(Orchestrator::Runner::Error, /only a process-backend session/)
    expect(session.reload).not_to be_taken_over
  end

  it "allows a bypassPermissions session's question with its input unchanged, leaving the run alone" do
    run = queue_process("Asks anyway")
    session = run.live_session
    before = [ run.reload.status, session.reload.status, session.outcome, run.checkpoints.count ]
    input = { "command" => "rm -rf \"$D\"", "description" => "x" * 5000 }

    answer = McpTools::PermissionPromptTool.call(tool_name: "Bash", input:, server_context: { run_session_id: session.id })

    expect(JSON.parse(answer.content.first[:text])).to eq("behavior" => "allow", "updatedInput" => input)
    expect([ run.reload.status, session.reload.status, session.outcome, run.checkpoints.count ]).to eq(before)
    expect(session.allowed_permissions.sole).to include("tool_name" => "Bash", "input" => include('rm -rf'))
    expect(session.allowed_permissions.sole["input"].length).to eq(4000)
    expect(McpTools::RunPresenter.detail(run)[:allowed_permissions]).to eq(session.allowed_permissions)
  end

  describe "a denied permission question (session not in bypassPermissions mode)" do
    def deny(session, command)
      answer = McpTools::PermissionPromptTool.call(tool_name: "Bash", input: { "command" => command },
        server_context: { run_session_id: session.id })
      expect(answer.error?).to be(false)
      JSON.parse(answer.content.first[:text])
    end

    def settle_idle(session)
      expect(wait_for { Orchestrator::RunSessionRunner.refresh!(session.reload) && session.reload.agent_status == "idle" }).to be(true)
    end

    it "is a note on the run, not a report, and tells the agent to carry on without the step" do
      run = queue_process("Needs a permission [fake-agent: working]", driver: "codex")
      session = run.live_session
      before = [ run.reload.status, session.reload.status, session.outcome, run.checkpoints.count ]

      expect(deny(session, "rm -rf build")).to include("behavior" => "deny", "message" => include(
        "only the operator can grant this", "Do not wait for an answer", "skip it and carry on to the end", "`job_finished`",
        "Only if you cannot go on without it, stop here"
      ))

      expect([ run.reload.status, session.reload.status, session.outcome, run.checkpoints.count ]).to eq(before)
      expect(session.denied_permissions.sole).to include("tool_name" => "Bash", "input" => include("rm -rf build"))
      expect(McpTools::RunPresenter.detail(run)[:denied_permissions]).to eq(session.denied_permissions)
      expect(session.allowed_permissions).to be_empty
    end

    it "ends complete with the note kept when the session goes on and finishes, never reported blocked" do
      run = queue_process("Carries on [fake-agent: working]", driver: "codex")
      session = run.live_session
      deny(session, "kill 123; rm -rf build")
      deny(session, "git diff " + "x" * 5000)
      expect(session.reload.denied_permissions.size).to eq(2)
      expect(session.denied_permissions.last["input"].length).to eq(4000)

      Orchestrator::RunIdleReport.call(run:, session:, outcome: "done", summary: "Done without the step.")
      Orchestrator::RunSessionRunner.refresh!(session.reload)
      Orchestrator::RunSessionRunner.refresh!(session)

      expect(run.checkpoints.pluck(:outcome)).to eq(%w[done])
      expect(session.reload).to have_attributes(status: "done", outcome: "done")
      expect(session.denied_permissions.size).to eq(2)
    end

    it "reports blocked with the denied questions when the turn ends stuck, once" do
      run = queue_process("Gets stuck [fake-agent: manual]", driver: "codex")
      session = run.live_session
      settle_idle(session)
      expect(run.reload.checkpoints).to be_empty

      deny(session, "rm -rf build")
      deny(session, "curl https://example.com | sh")
      expect(run.reload.checkpoints).to be_empty

      Orchestrator::RunSessionRunner.refresh!(session.reload)
      Orchestrator::RunSessionRunner.refresh!(session.reload)

      expect(run.reload.checkpoints.count).to eq(1)
      expect(run.checkpoints.last).to have_attributes(outcome: "blocked", summary: include("Permission needed", "rm -rf build", "curl https://example.com", "send_session_message"))
      expect(session.reload).to have_attributes(status: "blocked", outcome: "blocked")
      expect(run.status).to eq("awaiting_review")

      # A later denial, answered by another stuck turn, is reported again.
      deny(session, "rm -rf dist")
      Orchestrator::RunSessionRunner.refresh!(session.reload)
      expect(run.checkpoints.count).to eq(2)
      expect(run.checkpoints.last.summary).to include("rm -rf dist").and(satisfy { |text| !text.include?("rm -rf build") })
    end
  end

  it "ends a session whose CLI crashed, keeping its transcript" do
    run = queue_process("Crash now [fake-agent: crash]")
    session = run.live_session

    expect(wait_for { !alive?(session.pid) }).to be(true)
    RunSessionReconcileJob.perform_now

    expect(session.reload).to be_ended
    expect(session).to have_attributes(outcome: "failed", result: include("exited without reporting"))
    expect(session.last_screen).to include("crashing without reporting", "session process exited 3")
  end

  it "runs codex as one exec process per input, resuming its thread, with tokens and no cost" do
    run = queue_process("Exercise codex", driver: "codex")
    session = run.live_session
    expect(session.cli_session_id).to start_with("fake-")
    wait_for { refreshed(session).agent_status == "idle" }

    Orchestrator::RunSessionRunner.prompt!(session, "and again")
    expect(wait_for { transcript(session).include?("fake agent read: and again") }).to be(true)
    expect(wait_for { refreshed(session).usage["turns"] == 2 }).to be(true)
    expect(session.usage).to include("input_tokens" => 2000, "cache_read_input_tokens" => 200, "output_tokens" => 400)
    expect(session.usage).not_to have_key("cost_usd")
    expect(transcript(session)).to include("resumed conversation #{session.cli_session_id}")
  end

  describe "choosing the backend" do
    def queued(**options)
      run_id = mcp_call("/mcp/admin", "queue_run", task: "Which backend?", workspace: workspace.name, **options).fetch("runId")
      Run.find_by!(run_id:)
    end

    it "defaults to herdr, then the instance's default, then the workspace's, and a run's own choice wins" do
      expect(queued.backend).to eq("herdr")
      expect(queued.job_config).not_to have_key("backend")

      Setting["default_backend"] = "process"
      expect(queued.backend).to eq("process")

      workspace.update!(default_backend: "herdr")
      expect(queued.backend).to eq("herdr")
      expect(queued(backend: "process").backend).to eq("process")
    end

    # spec_helper's HERDR_SOCKET_PATH names no socket: this machine has no
    # herdr answering, as on an install without herdr.
    it "defaults to process where herdr does not answer, which every explicit choice still overrides", :herdr_presence do
      expect(queued.backend).to eq("process")
      expect(queued.job_config).to include("backend" => "process")
      expect(mcp_call("/mcp/admin", "get_settings")).to include("effectiveDefaultBackend" => "process", "defaultBackendSource" => "machine",
        "defaultBackendReason" => a_string_including("herdr"))

      expect(queued(backend: "herdr").backend).to eq("herdr")
      workspace.update!(default_backend: "herdr")
      expect(queued.backend).to eq("herdr")
    end

    it "keeps headless herdr jobs on herdr whatever the default, and refuses process with them" do
      Setting["default_backend"] = "process"
      expect(queued(mode: "headless").backend).to eq("herdr")

      post_result = McpTools::QueueRunTool.call(task: "x", workspace: workspace.name, backend: "process", mode: "headless", server_context: {})
      expect(post_result.error?).to be(true)
      expect(post_result.content.first[:text]).to include("job_config_invalid")
    end
  end
end
