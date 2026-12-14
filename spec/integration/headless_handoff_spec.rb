require "rails_helper"
require "open3"

# The opt-in unattended path, end to end, with nothing stubbed but the model:
# a Lab-style caller queues a job over /mcp/admin with its own instructions,
# finishPolicy local_handoff and mode headless; it launches in a named herdr
# session of its own (a fake one, FakeHerdrSessions) and never in the
# operator's herdr; get_run shows how to attach; the session hands off a local
# candidate commit and an artifact through job_finished over /mcp/run, queuing
# one successor exactly once; the slot is freed, the worktree removed, the
# branch and artifact kept; the successor starts from the handed-off commit.
# Failure paths: an unsafe handoff refused, a timeout, a crashed CLI, a named
# session that went away, operator close. The agent is FakeHerdr::Agent in
# "manual" mode; the spec makes its commits and calls its tools for it.
RSpec.describe "headless runs and local handoff", type: :request do
  include_context "launched runs"
  include ActiveSupport::Testing::TimeHelpers

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, *args)
    raise out unless status.success?

    out.strip
  end

  def commit_in(dir, file, content, message)
    FileUtils.mkdir_p(File.dirname(File.join(dir, file)))
    File.write(File.join(dir, file), content)
    git(dir, "add", file)
    git(dir, "-c", "user.name=Agent", "-c", "user.email=agent@example.test", "commit", "-qm", message)
    git(dir, "rev-parse", "HEAD")
  end

  # mcp_call without its expectation that the tool succeeded.
  def mcp_result(path, tool, token: nil, **arguments)
    headers = { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream" }
    headers["HTTP_AUTHORIZATION"] = "Bearer #{token}" if token
    post path, headers:, params: JSON.generate(jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: tool, arguments: })
    body = response.body
    body = body.lines.find { |line| line.start_with?("data:") }.delete_prefix("data:") if body.start_with?("event:", "data:")
    JSON.parse(body).fetch("result")
  end

  def queue_headless(task, **config)
    run_id = nil
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      run_id = mcp_call("/mcp/admin", "queue_run", task:, workspace: workspace.name, mode: "headless",
        finishPolicy: "local_handoff", **config).fetch("runId")
    end
    Run.find_by!(run_id:)
  end

  def dispatch
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) { RunDispatchJob.perform_now }
  end

  # What reached the operator's own herdr, beyond desktop notifications:
  # nothing, for a headless run.
  def operator_herdr_calls
    fake_herdr.requests.map(&:first) - [ "notification.show" ]
  end

  def process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  it "runs a Lab research job headless with caller instructions, hands off locally, frees its slot, and starts its successor from the candidate", :fake_herdr do
    run = queue_headless("Measure the queueing model [fake-agent: manual]",
      instructions: "Follow the Lab protocol: write results/summary.json and keep the notebook terse.",
      artifacts: [ "results/*.json" ], successors: 1, files: { "brief.md" => "long" })
    session = run.live_session
    name = session.herdr_session

    # Launched in its own named herdr session, nowhere in the operator's herdr.
    expect(run).to have_attributes(status: "running", execution_mode: "headless", finish_policy: "local_handoff")
    expect(name).to match(/\Apyd-/)
    expect(operator_herdr_calls).to be_empty
    expect(fake_herdr_sessions.names).to eq([ name ])
    named = fake_herdr_sessions.server(name)
    expect(named.requests_for("worktree.create").last).to include("cwd" => workspace.repository_path, "branch" => run.branch_name)
    expect(named.requests_for("agent.start").size).to eq(1)
    expect(session.herdr_pane_id).to eq("#{name}//w1:p1")
    expect(process_alive?(session.pid)).to be(true)

    # The prompt the agent got: Paneyard's rules, then the caller's section.
    prompt = named.requests_for("agent.prompt").last["text"]
    expect(prompt).to include("authorized for an unattended local handoff", "calling `job_finished`", "runs headless",
      "# Instructions from the caller", "Follow the Lab protocol", "`results/*.json`", "no more than 1 in a chain")
    expect(prompt).not_to include("Leave your changes uncommitted", "wait for the operator")
    expect(prompt.index("# Instructions from the caller")).to be < prompt.index("# Task")
    expect(File.read(session.prompt_path)).to eq(prompt)

    # Inspection: mode, policy, configuration, and how to attach.
    detail = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)
    expect(detail).to include("mode" => "headless", "finishPolicy" => "local_handoff", "promptPath" => session.prompt_path)
    expect(detail["jobConfig"]).to include("instructions" => a_string_including("Lab protocol"), "artifacts" => [ "results/*.json" ],
      "successors" => 1, "timeoutMinutes" => 240)
    expect(detail.dig("session", "attach", "command")).to eq("herdr session attach #{name}")
    expect(detail.dig("session", "herdrSession")).to eq(name)

    # Reconcile leaves a live headless session alone and reads it through
    # its named session.
    RunSessionReconcileJob.perform_now
    expect(session.reload).to be_live
    expect(session.cli_session_id).to start_with("fake-")

    # The agent's work: a committed candidate and an untracked result.
    report(run, "done", "Measured; writing up")
    candidate = commit_in(run.target_root, "analysis.md", "# Findings\n", "Record findings")
    FileUtils.mkdir_p(File.join(run.target_root, "results"))
    File.write(File.join(run.target_root, "results", "summary.json"), %({"throughput": 42}\n))
    File.write(File.join(run.target_root, "scratch.txt"), "notes\n")

    # Uncommitted work outside the artifacts is refused while the session
    # can still deal with it.
    refused = mcp_result("/mcp/run", "job_finished", token: session_token(run), summary: "Done")
    expect(refused["isError"]).to be(true)
    expect(refused.dig("structuredContent", "message")).to include("Uncommitted changes", "scratch.txt")
    expect(session.reload.finalization_requested_at).to be_nil
    FileUtils.rm_f(File.join(run.target_root, "scratch.txt"))

    finished = mcp_call("/mcp/run", "job_finished", token: session_token(run), summary: "## Handoff\nCandidate ready.",
      successor: { task: "Validate the candidate against the benchmark [fake-agent: manual]" })
    expect(finished).to include("finalization" => "accepted")
    expect(finished.dig("handoff", "commit")).to eq(candidate)
    expect(finished.dig("handoff", "commitsAhead")).to eq(1)
    saved = finished.dig("handoff", "artifacts").sole
    expect(saved).to include("path" => "results/summary.json")
    successor_id = finished.fetch("successorRunId")

    # A retry acknowledges the same request: no second successor or checkpoint.
    expect { mcp_call("/mcp/run", "job_finished", token: session_token(run), summary: "again", successor: { task: "Another" }) }
      .not_to change(Run, :count)
    expect(run.checkpoints.reload.map(&:summary)).to eq([ "Measured; writing up", "## Handoff\nCandidate ready." ])
    expect(Run.where(handoff_from_run_id: run.run_id).pluck(:run_id)).to eq([ successor_id ])

    # Shutdown: the slot is freed, the named session stopped, the worktree
    # removed, and the branch and artifact kept.
    JobFinalizationJob.perform_now(session.id)
    expect(session.reload.finalization_error).to be_nil
    expect(session).to be_ended
    expect(session.finalization_completed_at).to be_present
    expect(session.handoff).to include("worktree" => "removed", "commit" => candidate)
    expect(run.reload.status).to eq("completed")
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    expect(process_alive?(session.pid)).to be(false)
    expect(fake_herdr_sessions.names).to be_empty
    expect(File.directory?(run.target_root)).to be(false)
    expect(git(workspace.repository_path, "rev-parse", run.branch_name)).to eq(candidate)
    expect(git(workspace.repository_path, "rev-parse", "main")).not_to eq(candidate)
    expect(File.read(saved.fetch("savedTo"))).to eq(%({"throughput": 42}\n))
    expect(operator_herdr_calls).to be_empty

    # Finished runs are visible to list_runs by id.
    listed = mcp_call("/mcp/admin", "list_runs", workspace: workspace.name, runIds: [ run.run_id ])
    expect(listed["runs"].sole).to include("runId" => run.run_id, "status" => "completed", "mode" => "headless")

    # The successor inherits the authorization, one successor fewer, in the
    # same workspace, and starts from the handed-off commit.
    successor = Run.find_by!(run_id: successor_id)
    expect(successor).to have_attributes(workspace_id: run.workspace_id, runner_id: run.runner_id, base_branch: run.branch_name,
      expected_base_sha: candidate, handoff_from_run_id: run.run_id, execution_mode: "headless", finish_policy: "local_handoff",
      launched_by: "handoff", status: "queued")
    expect(successor.job_config).to include("instructions" => run.instructions, "artifacts" => [ "results/*.json" ])
    expect(successor.successor_budget).to eq(0)
    expect(successor.brief_files).to eq("brief.md" => "long")

    dispatch
    successor.reload
    expect(successor.status).to eq("running")
    expect(git(successor.target_root, "rev-parse", "HEAD")).to eq(candidate)
    expect(successor.base_sha).to eq(candidate)
    successor_session = successor.live_session
    expect(successor_session.herdr_session).not_to eq(name)

    # It may not queue a successor of its own.
    commit_in(successor.target_root, "validation.md", "ok\n", "Validate")
    FileUtils.mkdir_p(File.join(successor.target_root, "results"))
    File.write(File.join(successor.target_root, "results", "validation.json"), "{}\n")
    denied = mcp_result("/mcp/run", "job_finished", token: session_token(successor), summary: "Done", successor: { task: "More" })
    expect(denied.dig("structuredContent", "message")).to include("not authorized to queue a successor")

    # Cancellation: the operator closes it; the slot frees and its named
    # session goes, and the unmerged worktree is kept for review.
    closed = mcp_call("/mcp/admin", "close_session", runId: successor.run_id, workspace: workspace.name)
    expect(closed).to include("worktree" => "kept")
    expect(successor_session.reload).to be_ended
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    expect(fake_herdr_sessions.names).to be_empty
    expect(File.directory?(successor.target_root)).to be(true)
    expect(operator_herdr_calls).to be_empty
  end

  it "keeps a handed-off worktree that holds more than the candidate and its artifacts", :fake_herdr do
    run = queue_headless("Engineering candidate [fake-agent: manual]")
    session = run.live_session
    commit_in(run.target_root, ".gitignore", "build/\n", "Ignore build output")
    FileUtils.mkdir_p(File.join(run.target_root, "build"))
    File.write(File.join(run.target_root, "build", "out.bin"), "x")

    finished = mcp_call("/mcp/run", "job_finished", token: session_token(run), summary: "Candidate", outcome: "done")
    expect(finished.dig("handoff", "artifacts")).to eq([])
    JobFinalizationJob.perform_now(session.id)

    expect(session.reload).to be_ended
    expect(session.handoff).to include("worktree" => "kept")
    expect(File.exist?(File.join(run.target_root, "build", "out.bin"))).to be(true)
    expect(run.reload.status).to eq("completed")
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
  end

  it "records a failed self-finish as failed, and frees the slot", :fake_herdr do
    run = queue_headless("Try something impossible [fake-agent: manual]")
    session = run.live_session
    mcp_call("/mcp/run", "job_finished", token: session_token(run), summary: "Cannot be done: the data is missing.", outcome: "failed")
    JobFinalizationJob.perform_now(session.id)

    expect(run.reload.status).to eq("failed")
    expect(session.reload).to have_attributes(outcome: "failed")
    expect(session.handoff).to include("worktree" => "removed")
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
  end

  it "ends a session past its timeout, and one whose CLI exited or whose named session went away", :fake_herdr do
    timed = queue_headless("Runs too long [fake-agent: manual]", timeoutMinutes: 5)
    crashed = queue_headless("Crashes [fake-agent: manual]")
    vanished = queue_headless("Loses its herdr session [fake-agent: manual]")
    expect(Orchestrator::RunConcurrency.in_flight).to eq(3)
    report(vanished, "done", "Reported before its session went")

    Process.kill("TERM", -crashed.live_session.pid)
    wait_for { !process_alive?(crashed.run_sessions.last.pid) }
    fake_herdr_sessions.stop(vanished.live_session.herdr_session, nil)

    travel 6.minutes do
      RunSessionReconcileJob.perform_now
    end

    expect(timed.reload.status).to eq("failed")
    expect(timed.checkpoints.last).to have_attributes(outcome: "failed", summary: a_string_including("timeoutMinutes 5"))
    expect(crashed.reload.status).to eq("failed")
    expect(crashed.run_sessions.last.result).to include("exited without reporting")
    # Its own report stands: a lost session is not a failed run.
    expect(vanished.reload.status).to eq("completed")
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    expect(fake_herdr_sessions.names).to be_empty
    expect(operator_herdr_calls).to be_empty
  end

  it "takes a message into a headless session, and reopens it in a named session of its own", :fake_herdr do
    run = queue_headless("Waits for a nudge [fake-agent: manual]")
    session = run.live_session
    Orchestrator::RunSessionRunner.prompt!(session, "carry on")
    named = fake_herdr_sessions.server(session.herdr_session)
    expect(named.requests_for("agent.prompt").last["text"]).to eq("carry on")

    RunSessionReconcileJob.perform_now
    Orchestrator::SessionClose.call(run)
    expect(fake_herdr_sessions.names).to be_empty

    Orchestrator::SessionReopen.call(run)
    dispatch
    reopened = run.reload.live_session
    expect(reopened.herdr_session).to eq(session.herdr_session)
    expect(fake_herdr_sessions.names).to eq([ session.herdr_session ])
    # The same conversation, resumed in the same worktree.
    expect(fake_herdr_sessions.server(reopened.herdr_session).requests_for("agent.start").last["args"]).to include("--resume", session.reload.cli_session_id)
    expect(operator_herdr_calls).to be_empty
  end

  it "runs headless jobs side by side in one shared herdr session, ending each without stopping it", :fake_herdr do
    first = queue_headless("Shared one [fake-agent: manual]", herdrSession: "lab")
    second = queue_headless("Shared two [fake-agent: manual]", herdrSession: "lab")
    timed = queue_headless("Shared three [fake-agent: manual]", herdrSession: "lab", timeoutMinutes: 5)
    sessions = [ first, second, timed ].map(&:live_session)

    # One server, started once; a workspace per job in it; nothing in the
    # operator's herdr.
    expect(sessions.map(&:herdr_session).uniq).to eq([ "lab" ])
    expect(fake_herdr_sessions.started).to eq([ "lab" ])
    lab = fake_herdr_sessions.server("lab")
    expect(lab.requests_for("worktree.create").size).to eq(3)
    expect(sessions.map(&:herdr_workspace_id).uniq.size).to eq(3)
    expect(sessions.map(&:herdr_pane_id)).to all(start_with("lab//"))
    expect(operator_herdr_calls).to be_empty
    expect(mcp_call("/mcp/admin", "get_run", runId: first.run_id, workspace: workspace.name)
      .dig("session", "attach", "command")).to eq("herdr session attach lab")

    # The first finishes itself: only its workspace goes.
    commit_in(first.target_root, "one.md", "1\n", "One")
    mcp_call("/mcp/run", "job_finished", token: session_token(first), summary: "Done one")
    JobFinalizationJob.perform_now(sessions[0].id)
    expect(sessions[0].reload).to be_ended
    expect(sessions[0].finalization_error).to be_nil
    expect(File.directory?(first.target_root)).to be(false)
    expect(fake_herdr_sessions.names).to eq([ "lab" ])
    expect(process_alive?(sessions[1].pid)).to be(true)
    # worktree.remove closed its workspace; its id is never closed again,
    # since in a shared session it may name another job's by then.
    expect(lab.requests_for("workspace.close").map { |request| request["workspace_id"] })
      .not_to include(sessions[0].herdr_workspace_id.split("//").last)

    # The third times out: the same.
    travel 6.minutes do
      RunSessionReconcileJob.perform_now
    end
    expect(timed.reload.status).to eq("failed")
    expect(process_alive?(sessions[2].pid)).to be(false)
    expect(sessions[1].reload).to be_live
    expect(process_alive?(sessions[1].pid)).to be(true)
    expect(fake_herdr_sessions.names).to eq([ "lab" ])

    # The operator closes the last one: the session is left running, empty
    # of jobs, for the next.
    expect(mcp_call("/mcp/admin", "close_session", runId: second.run_id, workspace: workspace.name)).to include("worktree" => "removed")
    expect(Orchestrator::RunConcurrency.in_flight).to eq(0)
    expect(process_alive?(sessions[1].pid)).to be(false)
    expect(fake_herdr_sessions.names).to eq([ "lab" ])
    sessions.each { |session| expect(lab.workspace_ids).not_to include(session.herdr_workspace_id.split("//").last) }

    # The next job reuses it.
    another = queue_headless("Shared four [fake-agent: manual]", herdrSession: "lab")
    expect(another.live_session.herdr_session).to eq("lab")
    expect(fake_herdr_sessions.started).to eq([ "lab" ])
    expect(operator_herdr_calls).to be_empty
  end

  it "never closes another job's workspace through a stale id after the shared session restarted", :fake_herdr do
    finished = queue_headless("Shared before [fake-agent: manual]", herdrSession: "lab")
    finished_session = finished.live_session
    mcp_call("/mcp/admin", "close_session", runId: finished.run_id, workspace: workspace.name)
    expect(finished_session.reload).to be_ended

    # The shared server goes away (stopped by hand, crashed, a reboot); the
    # next job starts it again, and herdr's ids start again with it.
    fake_herdr_sessions.stop("lab", nil)
    current = queue_headless("Shared after [fake-agent: manual]", herdrSession: "lab")
    session = current.live_session
    expect(session.herdr_workspace_id).to eq(finished_session.herdr_workspace_id)

    # What ending a session does with its stored id (finish!, a lost pane).
    Orchestrator::RunSessionRunner.close_herdr_workspace(finished_session)
    expect(fake_herdr_sessions.server("lab").workspace_ids).to include(session.herdr_workspace_id.split("//").last)
    expect(process_alive?(session.pid)).to be(true)
    expect(Orchestrator::RunSessionRunner.refresh!(session.reload)).to be_live

    # Its own id, while it is its own, still closes it.
    Orchestrator::RunSessionRunner.close_herdr_workspace(session)
    expect(fake_herdr_sessions.server("lab").workspace_ids).not_to include(session.herdr_workspace_id.split("//").last)
  end

  it "tells the operator's own herdr once when a headless job stops at a question", :fake_herdr do
    run = queue_headless("Needs approval [fake-agent: approval]", herdrSession: "lab")
    session = run.live_session
    wait_for { Orchestrator::RunSessionRunner.refresh!(session.reload).agent_status == "blocked" }
    RunSessionReconcileJob.perform_now
    RunSessionReconcileJob.perform_now

    shown = fake_herdr.requests_for("notification.show")
    expect(shown.size).to eq(1)
    expect(shown.sole.to_json).to include("#{run.run_id} is waiting for you", "herdr session attach lab")
  end

  it "refuses a shared herdr session on a runner that cannot keep it running", :fake_herdr do
    allow_any_instance_of(Orchestrator::Runner::Local).to receive(:ping).and_return("capabilities" => %w[herdr_sessions local_handoff])
    run_id = mcp_call("/mcp/admin", "queue_run", task: "Old runner", workspace: workspace.name, mode: "headless",
      herdrSession: "lab").fetch("runId")
    run = Run.find_by!(run_id:)
    expect { Orchestrator::RunSessionRunner.start!(run) }
      .to raise_error(Orchestrator::Runner::LaunchError, /does not support shared herdr sessions/)
    expect(run.run_sessions.last).to have_attributes(status: "failed")
    expect(fake_herdr_sessions.names).to be_empty
  end

  it "keeps unattended authority with the operator and ordinary jobs as they were", :fake_herdr do
    interactive = queue_and_launch("An ordinary job")
    expect(interactive).to have_attributes(execution_mode: "interactive", finish_policy: "operator_review", job_config: {})
    prompt = fake_herdr.requests_for("agent.prompt").last["text"]
    expect(prompt).to include("Leave your changes uncommitted", "Only when the operator explicitly asks to end the job/session")
    expect(prompt).not_to include("Instructions from the caller", "headless")
    expect(interactive.live_session.herdr_session).to be_nil

    # A run session cannot grant itself (or a job it queues) unattended authority.
    token = session_token(interactive)
    refused = mcp_result("/mcp/run", "queue_run", token:, task: "Sneaky", mode: "headless")
    expect(refused.dig("structuredContent", "error")).to eq("job_config_invalid")
    refused = mcp_result("/mcp/run", "queue_run", token:, task: "Sneaky", finishPolicy: "local_handoff")
    expect(refused.dig("structuredContent", "message")).to include("only the operator")
    # Nor can an operator-review job use the handoff's arguments.
    refused = mcp_result("/mcp/run", "job_finished", token:, summary: "x", outcome: "failed")
    expect(refused.dig("structuredContent", "message")).to include("finish policy is operator_review")
    expect(interactive.live_session.finalization_requested_at).to be_nil
  end
end
