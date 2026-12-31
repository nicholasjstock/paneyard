require "rails_helper"

RSpec.describe Orchestrator::RunPrompt do
  let(:run) do
    create_run(
      prefix: "run-prompt", task: "Add a unique index on users.email.",
      worktree_name: "run-prompt-a1b2", branch_name: "paneyard/run-prompt-a1b2",
      base_sha: "0123456789abcdef0123456789abcdef01234567"
    )
  end

  subject(:prompt) { described_class.compose(run:, session_driver: "claude") }

  it "states the run's identity, where it is working, and what it branched from" do
    expect(prompt).to include(run.run_id)
    expect(prompt).to include(run.target_root)
    expect(prompt).to include("paneyard/run-prompt-a1b2")
    expect(prompt).to include("(from `main` at 0123456789ab)")
    expect(prompt).to include(run.task)
  end

  # A run from another branch merges back into that branch, wherever it is
  # checked out, and never by moving the operator's own checkout.
  it "merges back into the run's own base branch, never by switching the operator's checkout" do
    run.update!(base_branch: "feature/payments")

    expect(prompt).to include("(from `feature/payments` at 0123456789ab)")
    expect(prompt).to include("into `feature/payments`, the branch this run started from")
    expect(prompt).to include("git -C #{run.workspace.repository_path} fetch . paneyard/run-prompt-a1b2:feature/payments")
    expect(prompt).to include("Never switch, reset or stash the operator's checkout at `#{run.workspace.repository_path}`")
    expect(prompt).not_to include("into `main`")
  end

  # The operator tries a session's changes before anything is kept, so the
  # session must not commit on its own -- and must know where to merge when asked.
  it "tells the session to leave changes uncommitted and commit, push or merge each only when asked" do
    expect(prompt).to include("Leave your changes uncommitted")
    expect(prompt).to include("do only the one you are asked for")
    expect(prompt).to include('"Commit" means a local commit on this branch, nothing more')
    expect(prompt).to include("Push only when told to push")
    expect(prompt).to include("Merge only when told to merge, into `main`")
    expect(prompt).to include("no push needed first")
  end

  # A ready-made push command read as one step of a commit/push/merge recipe,
  # so sessions asked only to commit pushed their branch too.
  it "hands over no git push command" do
    expect(prompt).not_to match(/git push/)
    expect(prompt).not_to include("origin #{run.branch_name}")
  end

  # Everything downstream depends on report_idle arriving: Rails cannot tell
  # an idle session from a working one otherwise.
  it "spells out when to report and that questions belong in a blocked report" do
    expect(prompt).to include("report_idle")
    expect(prompt).to include("`done`,\n`blocked` or `failed`")
    expect(prompt).to include("question goes in a `blocked`\nsummary")
    expect(prompt).to include("does not end the run")
  end

  it "requires an explicit end request and permits merged or pushed completion" do
    expect(prompt).to include("Only when the operator explicitly asks to end", "job_finished", "A push or merge alone is not permission to end", "or fully pushed", "PR URL", "HTTP 401")
  end

  # 2026-12-12: a finished job's cleanup command waited on a permission
  # nobody granted until its timeout.
  it "tells the agent to keep scratch files in $TMPDIR and leave cleaning up to Paneyard" do
    expect(prompt).to include("Put scratch files in $TMPDIR (your own folder).",
      "do not delete files or stop servers when you finish.")
  end

  it "is short -- detail belongs in the repo's own files and the tool descriptions" do
    expect(prompt.bytesize - run.task.bytesize).to be < 2_700
  end

  it "gives the ToolSearch hint only to claude, the one driver that defers MCP tools" do
    expect(prompt).to include("ToolSearch")
    expect(described_class.compose(run:, session_driver: "codex")).not_to include("ToolSearch")
  end

  it "does not fence off any paths or mention the planner era" do
    expect(prompt).not_to include("off limits")
    expect(prompt).not_to match(/planner/i)
  end

  # Uploads are stored on the runner at queue time, before the worktree
  # exists, so the prompt must point there rather than at a tool.
  it "points the session at the absolute directory holding files attached at launch" do
    run.update!(launch_artifacts: [ { "name" => "failing-test.log", "source_path" => "failing-test.log" } ])
    dir = Orchestrator::Runner.for(run.workspace).attachments_dir(run_id: run.run_id)

    expect(described_class.compose(run:, session_driver: "claude"))
      .to include("failing-test.log", dir)
  end

  it "omits the attachments line when nothing was attached" do
    expect(prompt).not_to include("Attached files")
  end
end

RSpec.describe Orchestrator::RunPrompt, "with a caller's job configuration" do
  def run_with(**config)
    create_run(prefix: "configured", task: "Measure the lunch peak.", worktree_name: "configured-a1b2",
      branch_name: "paneyard/configured-a1b2", **Orchestrator::JobConfig.build!(**config))
  end

  it "names only the tools a report-only session has" do
    prompt = described_class.compose(run: run_with(session_tools: "report"), session_driver: "claude")

    expect(prompt).to include("report_idle", "job_finished")
    expect(prompt).not_to match(/queue_run|list_runs|get_run|list_workspaces|send_session_message/)
    expect(described_class.compose(run: run_with, session_driver: "claude")).to include("`get_run`")
  end

  it "adds the caller's instructions as their own section after Paneyard's rules and before the task" do
    prompt = described_class.compose(run: run_with(instructions: "Use the Lab notebook."), session_driver: "codex")

    expect(prompt).to include("# Instructions from the caller", "Use the Lab notebook.",
      "They do not override the worktree, authorization and reporting rules above.")
    expect(prompt.index("Whenever you stop")).to be < prompt.index("# Instructions from the caller")
    expect(prompt.index("# Instructions from the caller")).to be < prompt.index("# Task")
    # Still the operator-review rules: instructions alone authorize nothing.
    expect(prompt).to include("Leave your changes uncommitted", "A push or merge alone is not permission to end")
  end

  it "tells a local-handoff job to commit locally and end itself, never to push, merge or wait" do
    run = run_with(finish_policy: "local_handoff", artifacts: [ "results/*.json" ], successors: 2)
    prompt = described_class.compose(run:, session_driver: "claude")

    expect(prompt).to include("authorized for an unattended local handoff", "Commit your work on `paneyard/configured-a1b2`",
      "Do not push, merge", "calling `job_finished`", "`results/*.json`", "no more than 2 in a chain", "do not\nwait after it")
    expect(prompt).not_to include("Leave your changes uncommitted", "and wait.")
    expect(prompt).to include("ToolSearch")
    expect(described_class.compose(run: run_with(finish_policy: "local_handoff"), session_driver: "claude"))
      .to include("may not queue a successor")
  end

  it "says a headless session is unwatched, and resumes a handoff run under the same rules" do
    run = run_with(mode: "headless", finish_policy: "local_handoff")
    expect(described_class.compose(run:, session_driver: "codex")).to include("This session runs headless")
    expect(described_class.compose_resumed(run:)).to include("end the job yourself with `job_finished`")
    expect(described_class.compose_reopened(run:, session_driver: "codex")).to include("end the job with `job_finished` as above")
  end
end
