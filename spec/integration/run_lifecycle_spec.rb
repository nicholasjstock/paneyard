require "rails_helper"
require "open3"

# A run's whole life, end to end, with nothing stubbed but the model: queue
# through /mcp/admin, RunDispatchJob, StartRunSessionJob having (fake) herdr
# make a real git worktree, RunSessionRunner.start! driving that herdr over its real
# socket until a real agent process is running, report_idle through /mcp/run
# with the capability the session was launched with, operator steering,
# RunSessionReconcileJob, SessionClose and WorktreeJanitor.
#
# The agent is FakeHerdr::Agent in "manual" mode: it becomes ready and takes
# the prompt, and the spec reports on its behalf. bin/sandbox verify runs the
# same lifecycle out of process, with the agent reporting over real HTTP.
RSpec.describe "a run's lifecycle", type: :request do
  include_context "launched runs"

  def process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  it "queues, launches, reports, takes a message, and is closed with its worktree reclaimed", :fake_herdr do
    run = queue_and_launch("Exercise the lifecycle")
    session = run.live_session

    expect(run).to have_attributes(status: "running", branch_name: start_with("paneyard/"))
    expect(File.directory?(run.target_root)).to be(true)
    expect(session).to have_attributes(status: "running", herdr_pane_id: "w1:p1")
    expect(process_alive?(session.pid)).to be(true)
    create = fake_herdr.requests_for("worktree.create").last
    expect(create).to eq("cwd" => workspace.repository_path, "branch" => run.branch_name, "base" => "main",
                         "label" => run.worktree_name, "focus" => false)
    expect(run.target_root).not_to start_with(workspace.repository_path)
    expect(fake_herdr.requests_for("workspace.create")).to be_empty
    # No pane is given an environment of its own.
    expect(fake_herdr.requests.map(&:last)).to all(satisfy { |params| !params.key?("env") })
    expect(fake_herdr.requests_for("agent.start").last).to include("kind" => "claude", "pane_id" => "w1:p1")
    expect(fake_herdr.requests_for("agent.prompt").last["text"]).to include("# Task", "Exercise the lifecycle")

    report = mcp_call("/mcp/run", "report_idle", token: session_token, outcome: "done", summary: "## Did it")
    expect(report).to include("outcome" => "done", "status" => "awaiting_review")
    expect(run.reload.checkpoints.map(&:summary)).to eq([ "## Did it" ])

    # An idle session is not an anomaly: reconcile only refreshes it.
    RunSessionReconcileJob.perform_now
    expect(session.reload).to be_live
    expect(session.cli_session_id).to start_with("fake-")

    Orchestrator::RunSessionRunner.prompt!(session, "one more thing")
    expect(fake_herdr.requests_for("agent.prompt").last["text"]).to eq("one more thing")
    expect(wait_for { fake_herdr.pane("w1:p1")[:transcript].scan("received a").size == 2 }).to be(true)

    # Where claude keeps the conversation it held in the worktree.
    claude_project = Orchestrator::Runner::Transcripts.claude_project_dirs(run.target_root).last
    FileUtils.mkdir_p(claude_project)
    File.write(File.join(claude_project, "conversation-1.jsonl"), %({"type":"user","message":"Exercise the lifecycle"}\n))

    expect { Orchestrator::SessionClose.call(run) }.to have_enqueued_job(RunDispatchJob)

    expect(run.reload.status).to eq("completed")
    expect(session.reload).to have_attributes(outcome: "done", herdr_pane_id: nil)
    # What the pane showed before it was closed.
    expect(session.last_screen).to include("received a", "one more thing")
    # A copy of claude's own transcript, beside the run's runtime files.
    saved = session.transcript_paths.sole
    expect(saved).to end_with("/#{run.run_id}/transcripts/claude/conversation-1.jsonl")
    expect(File.read(saved)).to include("Exercise the lifecycle")
    FileUtils.rm_rf(claude_project)
    expect(session).to be_ended
    expect(fake_herdr.workspace_ids).to be_empty
    expect(wait_for { !process_alive?(session.pid) }).to be(true)
    expect(File.directory?(run.target_root)).to be(false)
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
  end

  # nicholasjstock/paneyard#83: one session passing a finding to another,
  # because the operator asked it to, instead of the operator copying it.
  describe "a message from one session to another" do
    it "types it into the other run's live agent, which reads it, over /mcp/run", :fake_herdr do
      sender = queue_and_launch("Find the bug")
      recipient = queue_and_launch("Fix the bug [fake-agent: working]")
      pane = -> { fake_herdr.pane(recipient.live_session.herdr_pane_id)[:transcript] }
      wait_for { recipient.live_session.reload.then { Orchestrator::RunSessionRunner.refresh!(_1).agent_status == "working" } }

      sent = mcp_call("/mcp/run", "send_session_message", token: session_token(sender),
        runId: recipient.run_id, message: "The bug is in parser.rb:42")

      expect(sent).to include("submitted" => true, "runId" => recipient.run_id, "agentStatus" => "working")
      expect(fake_herdr.requests_for("agent.prompt").last).to eq(
        "target" => recipient.live_session.herdr_pane_id,
        "text" => "[Paneyard: message relayed from run #{sender.run_id}]\n\nThe bug is in parser.rb:42"
      )
      # herdr showed it working when the message went in, and it took it as input.
      expect(wait_for { pane.call.include?("read: The bug is in parser.rb:42") }).to be(true)
      expect(fake_herdr.pane(sender.live_session.herdr_pane_id)[:transcript]).not_to include("parser.rb")

      # Its own run is refused, and nothing is typed anywhere.
      prompts = fake_herdr.requests_for("agent.prompt").size
      own = McpTools::SendSessionMessageTool.call(runId: sender.run_id, message: "Me?",
        server_context: { run_session_id: sender.live_session.id })
      expect(own.error?).to be(true)
      expect(fake_herdr.requests_for("agent.prompt").size).to eq(prompts)
    end

    it "refuses an agent waiting at an approval prompt, sending nothing", :fake_herdr do
      recipient = queue_and_launch("Ask first [fake-agent: approval]")
      session = recipient.live_session
      wait_for { Orchestrator::RunSessionRunner.refresh!(session.reload).agent_status == "blocked" }
      prompts = fake_herdr.requests_for("agent.prompt").size

      result = McpTools::SendSessionMessageTool.call(runId: recipient.run_id, workspace: workspace.name,
        message: "y", server_context: {})

      expect(result.error?).to be(true)
      expect(result.content.first[:text]).to include("permission or approval prompt")
      expect(fake_herdr.requests_for("agent.prompt").size).to eq(prompts)
      expect(fake_herdr.pane(session.herdr_pane_id)[:transcript]).not_to include("answer to its approval prompt")
      expect(session.reload).to be_live
    end
  end

  # run-20260929-191533-d44e: the prompt was typed into claude's input box but
  # never submitted, after herdr briefly reported the agent non-idle.
  it "submits a prompt the agent left unsubmitted after a flicker of activity", :fake_herdr do
    run = queue_and_launch("Stuck in the input box [fake-agent-prompt: unsubmitted]")

    expect(run.reload.live_session).to have_attributes(status: "running")
    expect(fake_herdr.requests_for("agent.send_keys").last).to include("target" => "w1:p1", "keys" => [ "Enter" ])
    transcript = -> { fake_herdr.pane("w1:p1")[:transcript] }
    expect(wait_for { transcript.call.include?("received a") }).to be(true)
    expect(transcript.call.index("left a")).to be < transcript.call.index("received a")
  end

  # run-20261012-174300-3933: agent.prompt was answered, claude then never
  # stirred, and the run sat "running / idle / live" with no agent at work.
  describe "an agent that never gets its task" do
    before do
      stub_const("Orchestrator::Runner::SessionLauncher::PROMPT_SUBMIT_POLL_ATTEMPTS", 8)
      stub_const("Orchestrator::Runner::SessionLauncher::PROMPT_SUBMIT_RETRY_WINDOWS", [ 4, 4 ])
    end

    it "starts the agent again in the same pane, and the run goes ahead when that one gets it", :fake_herdr do
      run = queue_and_launch("Lost the first time [fake-agent-prompt: lost-once]")

      session = run.reload.live_session
      expect(session).to have_attributes(status: "running", herdr_pane_id: "w1:p1")
      expect(fake_herdr.requests_for("agent.start").size).to eq(2)
      expect(fake_herdr.requests_for("agent.prompt").size).to eq(2)
      transcript = -> { fake_herdr.pane("w1:p1")[:transcript] }
      expect(wait_for { transcript.call.include?("received a") }).to be(true)
      expect(transcript.call).to include("lost a", "[fake agent exited]")
      expect(transcript.call.index("[fake agent exited]")).to be < transcript.call.index("received a")
      # The session's pid is the second CLI's, which is the one still running.
      expect(process_alive?(session.pid)).to be(true)
      # The workaround's record of firing. The fake agent reads from a pipe,
      # not a terminal, so there is no unread count to take.
      expect(session.lost_prompts.sole).to include(
        "herdr_version" => "fake", "cli" => "claude", "cli_version" => "claude 9.9.9 (spec)", "unread_input_bytes" => nil,
        "screen" => include("lost a")
      )
      expect(mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)["lostPrompts"].size).to eq(1)
    end

    it "fails the launch, saying what it saw, when the restarted agent never gets it either", :fake_herdr do
      run_id = nil
      perform_enqueued_jobs(only: RunDispatchJob) do
        run_id = mcp_call("/mcp/admin", "queue_run", task: "Always lost [fake-agent-prompt: lost]", workspace: workspace.name)
          .fetch("runId")
      end
      run = Run.find_by!(run_id:)
      expect { StartRunSessionJob.perform_now(run.id) }
        .to raise_error(Orchestrator::Runner::LaunchError, /never seen busy.*its task never arrived, on each of 2 starts of claude/)

      expect(run.reload).to have_attributes(status: "failed", launch_error: include("its task never arrived"))
      expect(run.latest_session.result).to include("lost a")
      expect(run.latest_session.last_screen).to include("lost a")
      expect(run.latest_session.lost_prompts.size).to eq(2)
      expect(fake_herdr.requests_for("agent.start").size).to eq(2)
      expect(fake_herdr.workspace_ids).to be_empty
      expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    end
  end

  it "gives the agent its scratch folder as TMPDIR through claude's settings, and stops the server it left on close", :fake_herdr do
    run = queue_and_launch("Leave a server running [fake-agent: serve]")
    session = run.live_session
    scratch = File.realpath(File.join(Orchestrator::Runner.local.runtime_root, "scratch", run.run_id))

    args = fake_herdr.requests_for("agent.start").last.fetch("args")
    expect(JSON.parse(args[args.index("--settings") + 1])).to eq("env" => { "TMPDIR" => scratch, "PANEYARD_SCRATCH" => scratch })
    expect(wait_for { fake_herdr.pane("w1:p1")[:transcript].include?("left a server running") }).to be(true)
    server = fake_herdr.pane("w1:p1")[:transcript][/left a server running: pid (\d+), TMPDIR #{Regexp.escape(scratch)}/, 1].to_i
    expect(process_alive?(server)).to be(true)

    expect(Orchestrator::SessionClose.call(run)).to include(worktree: "removed")

    expect(wait_for { !process_alive?(server) }).to be(true)
    expect(session.reload.result).to include("Paneyard stopped what the job left running", "(pid #{server})")
    expect(File.exist?(scratch)).to be(false)
  end

  it "keeps a worktree with uncommitted work when the session is closed", :fake_herdr do
    run = queue_and_launch("Leave something behind")
    mcp_call("/mcp/run", "report_idle", token: session_token, outcome: "done", summary: "Left a file")
    File.write(File.join(run.target_root, "notes.md"), "uncommitted\n")

    closed = Orchestrator::SessionClose.call(run)

    expect(closed[:worktree]).to eq("kept")
    expect(run.reload).to be_kept_worktree
    # Its scratch folder is kept with it, and goes when the janitor removes it.
    scratch = File.join(Orchestrator::Runner.local.runtime_root, "scratch", run.run_id)
    expect(File.directory?(scratch)).to be(true)
    File.delete(File.join(run.target_root, "notes.md"))
    expect(Orchestrator::WorktreeJanitor.sweep(workspace)).to eq(1)
    expect(File.exist?(scratch)).to be(false)
  end

  it "fails the run and frees its slot when the CLI dies without reporting", :fake_herdr do
    run = queue_and_launch("Crash")
    session = run.live_session

    Process.kill("KILL", -session.pid)
    wait_for { !process_alive?(session.pid) }
    RunSessionReconcileJob.perform_now

    expect(run.reload.status).to eq("failed")
    expect(session.reload).to have_attributes(outcome: "failed", result: include("exited without reporting"))
    expect(fake_herdr.workspace_ids).to be_empty
    expect(File.directory?(run.target_root)).to be(false)
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
  end

  it "completes a run whose herdr workspace the operator closed by hand after it reported done", :fake_herdr do
    run = queue_and_launch("Close me by hand")
    mcp_call("/mcp/run", "report_idle", token: session_token, outcome: "done", summary: "Done")

    fake_herdr.close_workspace!(run.live_session.herdr_workspace_id)
    RunSessionReconcileJob.perform_now

    expect(run.reload.status).to eq("completed")
    expect(File.directory?(run.target_root)).to be(false)
  end

  it "fails the launch, keeps the pane's last screen, and frees the slot when the CLI never starts",
    :fake_herdr, fake_agent_command: [ "sh", "-c", "echo 'claude: command not found'; exit 127" ] do
    stub_const("Orchestrator::Runner::SessionLauncher::AGENT_DETECT_POLL_ATTEMPTS", 4)

    run_id = nil
    perform_enqueued_jobs(only: RunDispatchJob) do
      run_id = mcp_call("/mcp/admin", "queue_run", task: "Never starts", workspace: workspace.name).fetch("runId")
    end
    run = Run.find_by!(run_id:)
    expect { StartRunSessionJob.perform_now(run.id) }.to raise_error(Orchestrator::Runner::LaunchError, /never detected/)

    expect(run.reload).to have_attributes(status: "failed", launch_error: include("never detected claude"))
    expect(run.latest_session.result).to include("claude: command not found")
    expect(fake_herdr.workspace_ids).to be_empty
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
  end

  # run-20261004-132411-8668: herdr answered agent.prompt after the request
  # timeout while it was still delivering the text, and the launch was failed.
  describe "a slow agent.prompt" do
    before do
      stub_const("Orchestrator::Runner::Herdr::AGENT_PROMPT_TIMEOUT_SECONDS", 0.3)
      stub_const("Orchestrator::Runner::SessionLauncher::PROMPT_SUBMIT_POLL_ATTEMPTS", 8)
      stub_const("Orchestrator::Runner::SessionLauncher::PROMPT_SUBMIT_RETRY_WINDOWS", [ 4, 4 ])
    end

    it "launches the run when herdr delivers the prompt but answers late, and never sends it twice", :fake_herdr do
      fake_herdr.slow!("agent.prompt", seconds: 1)

      run = queue_and_launch("Slow to arrive")

      expect(run.reload).to have_attributes(status: "running")
      expect(run.live_session).to have_attributes(status: "running")
      expect(fake_herdr.requests_for("agent.prompt").size).to eq(1)
      transcript = -> { fake_herdr.pane("w1:p1")[:transcript] }
      expect(wait_for { transcript.call.include?("received a") }).to be(true)
      expect(transcript.call.scan("received a").size).to eq(1)
    end

    it "fails the launch, saying what it saw, when the agent never picks anything up", :fake_herdr do
      fake_herdr.slow!("agent.prompt", seconds: 1, deliver: false)

      run_id = nil
      perform_enqueued_jobs(only: RunDispatchJob) do
        run_id = mcp_call("/mcp/admin", "queue_run", task: "Never arrives", workspace: workspace.name).fetch("runId")
      end
      run = Run.find_by!(run_id:)
      expect { StartRunSessionJob.perform_now(run.id) }
        .to raise_error(Orchestrator::Runner::LaunchError, /agent.prompt gave no reply within [\d.]+s.*never seen busy/)

      expect(run.reload).to have_attributes(status: "failed", launch_error: include("its task never arrived, on each of 2 starts"))
      # Never twice to one CLI: once to the first start, once to the restart.
      expect(fake_herdr.requests_for("agent.prompt").size).to eq(2)
      expect(fake_herdr.requests_for("agent.send_keys").size).to eq(4)
      expect(fake_herdr.workspace_ids).to be_empty
      expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    end
  end

  describe "reopening a closed session" do
    def reopen(run)
      result = nil
      perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
        result = mcp_call("/mcp/admin", "reopen_session", runId: run.run_id, workspace: workspace.name)
      end
      result
    end

    # Launched, reported, and its conversation id picked up by the reconcile
    # job, as it would be on any minute the session was live.
    def launched_and_reported(task)
      run = queue_and_launch(task)
      report(run, "done", "## First pass")
      RunSessionReconcileJob.perform_now
      run.reload
    end

    it "queues the run again and resumes its conversation in the worktree it kept, then closes again", :fake_herdr do
      run = launched_and_reported("Reopen me")
      first = run.live_session
      conversation = first.cli_session_id
      File.write(File.join(run.target_root, "notes.md"), "uncommitted\n")
      expect(Orchestrator::SessionClose.call(run)).to include(worktree: "kept")
      expect(run.reload.status).to eq("completed")

      reopened = reopen(run)

      expect(reopened).to include("status" => "queued", "worktree" => "kept", "branch" => run.branch_name)
      session = run.reload.live_session
      expect(run.status).to eq("running")
      expect(session).not_to eq(first)
      expect(fake_herdr.requests_for("worktree.create").size).to eq(1)
      expect(fake_herdr.requests_for("worktree.open").last).to include("path" => run.target_root)
      expect(fake_herdr.requests_for("agent.start").last["args"]).to include("--resume", conversation)
      expect(fake_herdr.requests_for("agent.prompt").last["text"]).to include("resuming this conversation")
      expect(wait_for { fake_herdr.pane(session.herdr_pane_id)[:transcript].include?("resumed conversation #{conversation}") }).to be(true)
      expect(File.read(File.join(run.target_root, "notes.md"))).to eq("uncommitted\n")
      expect(Orchestrator::RunConcurrency.in_flight).to eq(1)

      report(run, "done", "## Second pass")
      expect(run.reload.checkpoints.map(&:summary)).to eq([ "## First pass", "## Second pass" ])
      expect(Orchestrator::SessionClose.call(run)).to include(outcome: "done")
      expect(run.reload.status).to eq("completed")
      expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    end

    it "makes the worktree again from the branch when it was removed, with the run's commits", :fake_herdr do
      run = launched_and_reported("Merged then reopened")
      conversation = run.live_session.cli_session_id
      commit_in(run.target_root, "fix.txt", "Fix it")
      work = git(run.target_root, "rev-parse", "HEAD")
      git(workspace.repository_path, "merge", "-q", "--ff-only", run.branch_name)
      expect(Orchestrator::SessionClose.call(run)).to include(worktree: "removed")
      path = run.target_root
      expect(File.directory?(path)).to be(false)

      expect(reopen(run)).to include("worktree" => "recreated")

      expect(run.reload).to have_attributes(status: "running", target_root: path)
      expect(git(path, "rev-parse", "HEAD")).to eq(work)
      expect(fake_herdr.requests_for("worktree.create").last).to include("branch" => run.branch_name, "base" => nil)
      # herdr put it back at the same path, so the conversation could resume.
      expect(fake_herdr.requests_for("agent.start").last["args"]).to include("--resume", conversation)

      report(run, "done", "## Back")
      expect(Orchestrator::SessionClose.call(run)).to include(outcome: "done", worktree: "removed")
    end

    it "starts a fresh conversation, with the task and the last report, when the old one cannot be resumed", :fake_herdr do
      run = launched_and_reported("Resume will fail")
      # The resumed CLI exits before herdr sees it, which costs the full
      # detection wait (2 s at the specs' poll interval). Not shortened: the
      # same wait applies to the fresh start that follows, and a shorter one
      # failed that start under the full suite's load.
      File.write(File.join(run.target_root, "notes.md"), "keep me\n")
      Orchestrator::SessionClose.call(run)
      # The CLI no longer has it (its history was cleared, say).
      run.latest_session.update!(cli_session_id: "fake-forgotten")

      reopen(run)

      session = run.reload.live_session
      expect(session).to have_attributes(status: "running")
      starts = fake_herdr.requests_for("agent.start").last(2)
      expect(starts.map { |start| start["pane_id"] }.uniq).to eq([ session.herdr_pane_id ])
      expect(starts.first["args"]).to include("--resume", "fake-forgotten")
      expect(starts.last["args"]).not_to include("--resume")
      expect(fake_herdr.pane(session.herdr_pane_id)[:transcript]).to include("No conversation found with session ID: fake-forgotten")
      expect(fake_herdr.requests_for("agent.prompt").last["text"]).to include("# Reopened", "## First pass", "Resume will fail")

      report(run, "done", "## Fresh")
      expect(Orchestrator::SessionClose.call(run)).to include(outcome: "done")
    end

    it "refuses once the branch is gone as well as the worktree", :fake_herdr do
      run = launched_and_reported("Gone for good")
      Orchestrator::SessionClose.call(run)
      git(workspace.repository_path, "branch", "-q", "-D", run.branch_name)

      result = McpTools::ReopenSessionTool.call(runId: run.run_id, workspace: workspace.name, server_context: {})

      expect(result.error?).to be(true)
      expect(result.content.first[:text]).to include("not_reopenable", "no longer exists")
      expect(run.reload.status).to eq("completed")
    end
  end

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir.to_s, *args)
    raise out unless status.success?

    out.strip
  end

  def commit_in(dir, file, message)
    File.write(File.join(dir, file), "#{message}\n")
    git(dir, "add", file)
    git(dir, "-c", "user.email=agent@example.test", "-c", "user.name=Agent", "commit", "-qm", message)
  end

  describe "base branches" do
    let(:workspace) { create_workspace(repository_path: create_source_checkout(branches: [ "feature/payments" ])) }

    def queue(task, **arguments)
      run_id = nil
      perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
        run_id = mcp_call("/mcp/admin", "queue_run", task:, workspace: workspace.name, **arguments).fetch("runId")
      end
      Run.find_by!(run_id:)
    end

    it "runs two sessions from different base branches of one workspace at once", :fake_herdr do
      git(workspace.repository_path, "switch", "-q", "-c", "operator-wip")

      from_main = queue("From main")
      from_payments = queue("From payments", baseBranch: "feature/payments")

      expect([ from_main, from_payments ].map(&:reload).map(&:status)).to eq(%w[running running])
      expect(from_main.base_branch).to eq("main")
      expect(from_payments.base_branch).to eq("feature/payments")
      expect(git(from_main.target_root, "rev-parse", "HEAD")).to eq(git(workspace.repository_path, "rev-parse", "main"))
      expect(git(from_payments.target_root, "rev-parse", "HEAD")).to eq(git(workspace.repository_path, "rev-parse", "feature/payments"))
      expect(fake_herdr.requests_for("worktree.create").map { |request| request["base"] }).to eq(%w[main feature/payments])
      # The operator's checkout is left exactly as it was.
      expect(git(workspace.repository_path, "branch", "--show-current")).to eq("operator-wip")
      expect(fake_herdr.requests_for("agent.prompt").last["text"]).to include("from `feature/payments`", "into `feature/payments`")
    end

    it "refuses a base branch the repository does not have, queueing nothing", :fake_herdr do
      result = McpTools::QueueRunTool.call(task: "Nope", workspace: workspace.name, baseBranch: "feature/missing", server_context: {})

      expect(result.error?).to be(true)
      expect(result.content.first[:text]).to include("no local branch `feature/missing`")
      expect(workspace.runs.count).to eq(0)
      expect(fake_herdr.requests_for("worktree.create")).to be_empty
    end

    it "removes the worktree once its work is merged into its own base branch, not main", :fake_herdr do
      run = queue("Payments fix", baseBranch: "feature/payments")
      mcp_call("/mcp/run", "report_idle", token: session_token(run), outcome: "done", summary: "Fixed")
      commit_in(run.target_root, "fix.txt", "Fix payments")
      # The merge the prompt describes: feature/payments is checked out nowhere,
      # so it fast-forwards without touching any checkout.
      git(workspace.repository_path, "fetch", "-q", ".", "#{run.branch_name}:feature/payments")
      expect(system("git", "-C", workspace.repository_path, "merge-base", "--is-ancestor", run.branch_name, "main")).to be(false)

      closed = Orchestrator::SessionClose.call(run)

      expect(closed[:worktree]).to eq("removed")
      expect(File.directory?(run.target_root)).to be(false)
      expect(git(workspace.repository_path, "branch", "--list", run.branch_name)).to include(run.branch_name)
      expect(fake_herdr.requests_for("worktree.remove").size).to eq(1)
    end

    it "keeps a worktree whose commits are in main but not in its own base branch", :fake_herdr do
      run = queue("Payments fix", baseBranch: "feature/payments")
      mcp_call("/mcp/run", "report_idle", token: session_token(run), outcome: "done", summary: "Fixed")
      commit_in(run.target_root, "fix.txt", "Fix payments")
      git(workspace.repository_path, "merge", "-q", "--ff-only", run.branch_name)

      closed = Orchestrator::SessionClose.call(run)

      expect(closed[:worktree]).to eq("kept")
      expect(run.reload).to be_kept_worktree
    end

    it "never reclaims worktrees that are not a run's, or the operator's checkout", :fake_herdr do
      run = queue("A run")
      mcp_call("/mcp/run", "report_idle", token: session_token(run), outcome: "done", summary: "Done")
      operators = File.join(File.dirname(workspace.repository_path), "operators-own")
      git(workspace.repository_path, "worktree", "add", "-q", "-b", "operator/own", operators, "main")
      Orchestrator::SessionClose.call(run)

      expect(Orchestrator::WorktreeJanitor.sweep(workspace)).to eq(0)

      expect(File.directory?(operators)).to be(true)
      expect(File.exist?(File.join(workspace.repository_path, "README.md"))).to be(true)
      expect(git(workspace.repository_path, "worktree", "list")).to include("operators-own")
      expect(fake_herdr.requests_for("worktree.open").map { |request| request["path"] }).to all(eq(run.target_root))
    end
  end

  # queue_run's after: the dependent run waits, holding no slot and with no
  # worktree, until the run it is queued after has its work merged into the
  # base branch they share; its worktree then starts from that merge.
  describe "runs queued after other runs" do
    def queue(task, **arguments)
      run_id = nil
      perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
        run_id = mcp_call("/mcp/admin", "queue_run", task:, workspace: workspace.name, **arguments).fetch("runId")
      end
      Run.find_by!(run_id:)
    end

    def dispatch
      perform_enqueued_jobs(only: StartRunSessionJob) { RunDispatchJob.perform_now }
    end

    it "waits until the first run's work is merged, then branches from the base including it", :fake_herdr do
      first = queue("Lay the groundwork")
      second = queue("Build on it", after: [ first.run_id ])

      expect(second.reload).to have_attributes(status: "queued", branch_name: nil)
      expect(fake_herdr.requests_for("worktree.create").size).to eq(1)
      expect(Orchestrator::RunConcurrency.occupied_run_ids).to eq([ first.id ])
      listed = mcp_call("/mcp/admin", "list_runs", workspace: workspace.name).fetch("runs").find { |run| run["runId"] == second.run_id }
      expect(listed).to include("after" => [ first.run_id ])
      expect(listed.dig("dependencies", "state")).to eq("waiting")

      # Committed but not merged yet: still waiting.
      commit_in(first.target_root, "groundwork.txt", "Lay the groundwork")
      report(first, "done", "Groundwork laid")
      dispatch
      expect(second.reload.status).to eq("queued")

      # The merge the prompt describes, into main where it is checked out.
      git(workspace.repository_path, "merge", "-q", "--ff-only", first.branch_name)
      dispatch

      expect(second.reload).to have_attributes(status: "running", branch_name: start_with("paneyard/"))
      expect(File.exist?(File.join(second.target_root, "groundwork.txt"))).to be(true)
      expect(second.base_sha).to eq(git(workspace.repository_path, "rev-parse", "main"))
      expect(mcp_call("/mcp/admin", "get_run", runId: second.run_id, workspace: workspace.name)).not_to have_key("dependencies")
    end

    it "stays queued as blocked when the first run fails, and launches once released", :fake_herdr do
      first = queue("Lay the groundwork")
      second = queue("Build on it", after: [ first.run_id ])
      report(first, "failed", "Could not")
      Orchestrator::SessionClose.call(first)
      expect(first.reload.status).to eq("failed")

      dispatch

      expect(second.reload.status).to eq("queued")
      detail = mcp_call("/mcp/admin", "get_run", runId: second.run_id, workspace: workspace.name)
      expect(detail.fetch("dependencies")).to include("state" => "blocked", "reason" => include("#{first.run_id} failed"))

      perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
        mcp_call("/mcp/admin", "update_run_dependencies", runId: second.run_id, workspace: workspace.name, after: [])
      end

      expect(second.reload.status).to eq("running")
    end

    # A blocked run is not counted ahead of a new one, and cancel_run takes it
    # out of the queue for good: it never gets a worktree.
    it "is not counted ahead of a later run, and is cancelled without ever launching", :fake_herdr do
      first = queue("Lay the groundwork")
      second = queue("Build on it", after: [ first.run_id ])
      report(first, "failed", "Could not")
      Orchestrator::SessionClose.call(first)

      # second is older and still queued, but blocked: it will not delay this one.
      queued = mcp_call("/mcp/admin", "queue_run", task: "Something else", workspace: workspace.name)
      expect(queued).to include("queuedBehind" => 0)
      third = Run.find_by!(run_id: queued.fetch("runId"))

      cancelled = mcp_call("/mcp/admin", "cancel_run", runId: second.run_id, workspace: workspace.name)
      expect(cancelled).to include("status" => "stopped", "stopReason" => Orchestrator::RunCancel::REASON)
      dispatch

      expect(second.reload).to have_attributes(status: "stopped", branch_name: nil)
      expect(second.run_sessions).to be_empty
      expect(third.reload.status).to eq("running")
      expect(fake_herdr.requests_for("worktree.create").size).to eq(2)
      detail = mcp_call("/mcp/admin", "get_run", runId: second.run_id, workspace: workspace.name)
      expect(detail).to include("status" => "stopped", "stopReason" => Orchestrator::RunCancel::REASON)
    end
  end

  describe "a workspace's lobby" do
    let(:workspace) { create_workspace(repository_path: create_source_checkout(branches: [ "release" ])) }

    def current_branch
      Open3.capture2("git", "-C", workspace.repository_path, "branch", "--show-current").first.strip
    end

    it "opens on the checkout itself, switched to the branch asked for, with an agent on /mcp/admin", :fake_herdr do
      opened = mcp_call("/mcp/admin", "open_lobby", workspace: workspace.name, branch: "release")

      expect(opened).to include("state" => "opened", "branch" => "release", "switchedFrom" => "main", "herdrWorkspace" => "w1")
      expect(current_branch).to eq("release")
      expect(fake_herdr.requests_for("workspace.create").sole).to include("cwd" => workspace.repository_path, "focus" => false)
      expect(fake_herdr.requests_for("worktree.create")).to be_empty
      expect(fake_herdr.requests_for("agent.start").sole).to include("kind" => "claude", "pane_id" => "w1:p1")
      expect(fake_herdr.requests_for("agent.prompt")).to be_empty
      lobby = workspace.open_lobby
      expect(process_alive?(lobby.pid)).to be(true)
      config = JSON.parse(File.read(fake_herdr.requests_for("agent.start").sole["args"].then { |args| args[args.index("--mcp-config") + 1] }))
      expect(config.dig("mcpServers", "paneyard")).to eq("type" => "http", "url" => "#{Orchestrator::RunSessionRunner.mcp_url}/admin")
      # It is not a run: it holds no slot.
      expect(Orchestrator::RunConcurrency.in_flight).to eq(0)

      again = mcp_call("/mcp/admin", "open_lobby", workspace: workspace.name, branch: "release")
      expect(again).to include("state" => "already_open", "herdrWorkspace" => "w1")
      listed = mcp_call("/mcp/admin", "list_workspaces")["workspaces"].find { |w| w["name"] == workspace.name }
      expect(listed["lobby"]).to include("branch" => "release", "live" => true)

      # Its agent quits: the next open closes what was left and starts afresh,
      # staying on the branch the checkout is on when none is named.
      Process.kill("TERM", -lobby.pid)
      expect(wait_for { !process_alive?(lobby.pid) }).to be(true)
      reopened = mcp_call("/mcp/admin", "open_lobby", workspace: workspace.name)

      expect(reopened).to include("state" => "opened", "branch" => "release", "switchedFrom" => nil, "herdrWorkspace" => "w2")
      expect(fake_herdr.workspace_ids).to eq([ "w2" ])
      expect(lobby.reload.closed_at).to be_present
      expect(current_branch).to eq("release")
    end
  end
end
