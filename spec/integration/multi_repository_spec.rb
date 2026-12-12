require "rails_helper"
require "open3"

# A workspace with two repositories (docs/multi-repository.md), end to end
# with nothing stubbed but the model: the second repository added over
# /mcp/admin, one job queued, a job directory with a worktree of each made
# at launch and the agent started in it, job_finished recording a candidate
# per changed repository (and refusing uncommitted work in either), merge-
# back of each into its own base, `after` waiting on the repository the
# earlier job changed, and a command session checking out each repository at
# its own ref. The agent is FakeHerdr::Agent in "manual" mode; the spec makes
# its commits and calls its tools for it.
RSpec.describe "a workspace with several repositories", type: :request do
  include_context "launched runs"

  let(:workspace) { create_workspace(repository_path: create_source_checkout(name: "app")) }
  let!(:lib_path) { create_source_checkout(name: "lib", branches: [ "feature" ]) }

  before do
    added = mcp_call("/mcp/admin", "update_workspace", workspace: workspace.name, addRepository: { path: lib_path })
    expect(added["repositories"].map { |repository| repository.slice("name", "primary", "repositoryPath") }).to eq([
      { "name" => "app", "primary" => true, "repositoryPath" => workspace.repository_path },
      { "name" => "lib", "primary" => false, "repositoryPath" => File.realpath(lib_path) }
    ])
  end

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, *args)
    raise out unless status.success?

    out.strip
  end

  def commit_in(dir, file, content, message)
    File.write(File.join(dir, file), content)
    git(dir, "add", file)
    git(dir, "-c", "user.name=Agent", "-c", "user.email=agent@example.test", "commit", "-qm", message)
    git(dir, "rev-parse", "HEAD")
  end

  def mcp_result(path, tool, token: nil, **arguments)
    headers = { "CONTENT_TYPE" => "application/json", "ACCEPT" => "application/json, text/event-stream" }
    headers["HTTP_AUTHORIZATION"] = "Bearer #{token}" if token
    post path, headers:, params: JSON.generate(jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: tool, arguments: })
    body = response.body
    body = body.lines.find { |line| line.start_with?("data:") }.delete_prefix("data:") if body.start_with?("event:", "data:")
    JSON.parse(body).fetch("result")
  end

  def queue(task, **arguments)
    run_id = nil
    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
      run_id = mcp_call("/mcp/admin", "queue_run", task:, workspace: workspace.name, **arguments).fetch("runId")
    end
    Run.find_by!(run_id:)
  end

  def handoff_job(task)
    queue("#{task} [fake-agent: manual]", finishPolicy: "local_handoff")
  end

  it "gives one job a worktree of each repository in one job directory, and starts the agent there", :fake_herdr do
    run = handoff_job("Change the API and its client")
    app, lib = run.worktrees

    root = run.job_root
    expect(app).to include("name" => "app", "path" => File.join(root, "app"), "base_branch" => "main", "branch" => run.branch_name)
    expect(lib).to include("name" => "lib", "path" => File.join(root, "lib"), "base_branch" => "main", "branch" => run.branch_name)
    expect(git(app["path"], "rev-parse", "--abbrev-ref", "HEAD")).to eq(run.branch_name)
    expect(git(lib["path"], "rev-parse", "--abbrev-ref", "HEAD")).to eq(run.branch_name)
    expect(git(lib_path, "worktree", "list")).to include(lib["path"])
    expect(lib["base_sha"]).to eq(git(lib_path, "rev-parse", "main"))
    expect(File.dirname(root)).to end_with("/.paneyard-jobs/app")

    # herdr opened its workspace on the job directory, not a worktree.
    expect(fake_herdr.requests_for("worktree.create")).to be_empty
    expect(fake_herdr.requests_for("workspace.create").last).to include("cwd" => root)
    prompt = fake_herdr.requests_for("agent.prompt").last["text"]
    expect(prompt).to include("Job directory `#{root}`", "`app` (primary): worktree `#{app['path']}`",
      "`lib`: worktree `#{lib['path']}`", "candidate commit for each repository")

    detail = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)
    expect(detail["repositories"].map { |repository| repository.slice("name", "worktree", "baseBranch") }).to eq([
      { "name" => "app", "worktree" => app["path"], "baseBranch" => "main" },
      { "name" => "lib", "worktree" => lib["path"], "baseBranch" => "main" }
    ])
  end

  it "records a candidate for the one repository the agent changed, none for the other, and removes the job directory", :fake_herdr do
    run = handoff_job("Fix the client")
    session = run.live_session
    lib = run.worktrees.last
    candidate = commit_in(lib["path"], "client.rb", "fixed\n", "Fix the client")

    finished = mcp_call("/mcp/run", "job_finished", token: session_token(run), summary: "Fixed the client")
    expect(finished.dig("handoff", "candidates")).to eq([ { "name" => "lib", "branch" => run.branch_name, "commit" => candidate } ])
    expect(finished.dig("handoff", "commitsAhead")).to eq(0)

    JobFinalizationJob.perform_now(session.id)
    expect(session.reload.finalization_error).to be_nil
    expect(session.handoff).to include("worktree" => "removed")
    expect(run.reload.status).to eq("completed")
    expect(File.exist?(run.job_root)).to be(false)
    expect(fake_herdr.workspace_ids).to be_empty
    expect(git(lib_path, "rev-parse", run.branch_name)).to eq(candidate)
    expect(git(workspace.repository_path, "rev-parse", run.branch_name)).to eq(git(workspace.repository_path, "rev-parse", "main"))

    detail = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name)
    expect(detail["candidates"]).to eq([ { "name" => "lib", "branch" => run.branch_name, "commit" => candidate } ])
    expect(detail.dig("handoff", "commit")).to eq(git(workspace.repository_path, "rev-parse", "main"))
  end

  it "records two candidates when the agent changes both", :fake_herdr do
    run = handoff_job("Change the API and its client")
    app, lib = run.worktrees
    app_commit = commit_in(app["path"], "api.rb", "v2\n", "API v2")
    lib_commit = commit_in(lib["path"], "client.rb", "v2\n", "Client for API v2")

    finished = mcp_call("/mcp/run", "job_finished", token: session_token(run), summary: "Both")
    expect(finished.dig("handoff", "candidates")).to eq([
      { "name" => "app", "branch" => run.branch_name, "commit" => app_commit },
      { "name" => "lib", "branch" => run.branch_name, "commit" => lib_commit }
    ])
    expect(finished.dig("handoff", "commit")).to eq(app_commit)
  end

  it "refuses to finish while the second repository has an uncommitted change", :fake_herdr do
    run = handoff_job("Leave something behind")
    app, lib = run.worktrees
    commit_in(app["path"], "api.rb", "v2\n", "API v2")
    File.write(File.join(lib["path"], "draft.rb"), "half done\n")

    refused = mcp_result("/mcp/run", "job_finished", token: session_token(run), summary: "Done")
    expect(refused["isError"]).to be(true)
    expect(refused.dig("structuredContent", "message")).to include("lib:", "Uncommitted changes", "draft.rb")
    expect(run.live_session.reload.finalization_requested_at).to be_nil
    expect(File.exist?(File.join(lib["path"], "draft.rb"))).to be(true)
  end

  it "merges each repository back into its own base, and a job queued after it waits on the repository it changed", :fake_herdr do
    first = queue("Change the client [fake-agent: manual]")
    _app, lib = first.worktrees
    commit_in(lib["path"], "client.rb", "v2\n", "Client v2")
    report(first, "done", "Client changed")

    waiting = queue("Build on the client", after: [ first.run_id ])
    expect(waiting.reload.status).to eq("queued")
    expect(Orchestrator::RunDependencies.status(waiting)).to include(state: "waiting")

    # Merging the untouched repository's branch is not what it waits for.
    git(workspace.repository_path, "merge", "-q", "--ff-only", first.branch_name)
    expect(Orchestrator::RunDependencies.status(waiting)).to include(state: "waiting")

    # Merge-back of each, into its own base where it is checked out, as the
    # session does when asked.
    git(lib_path, "merge", "-q", "--ff-only", first.branch_name)
    expect(Orchestrator::RunDependencies.status(waiting)).to include(state: "met")

    # job_finished verifies every repository against its own base.
    finished = mcp_call("/mcp/run", "job_finished", token: session_token(first), summary: "Merged both")
    expect(finished).to include("finalization" => "accepted")
    JobFinalizationJob.perform_now(first.live_session.id)
    expect(first.reload.status).to eq("completed")
    expect(File.exist?(first.job_root)).to be(false)

    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) { RunDispatchJob.perform_now }
    expect(waiting.reload.status).to eq("running")
    expect(File.read(File.join(waiting.worktrees.last["path"], "client.rb"))).to eq("v2\n")
  end

  it "takes a base branch per repository, a string still meaning the primary's", :fake_herdr do
    run = queue("Work on the feature [fake-agent: manual]", baseBranch: { lib: "feature" })
    expect(run.worktrees.map { |worktree| worktree.slice("name", "base_branch") }).to eq([
      { "name" => "app", "base_branch" => "main" }, { "name" => "lib", "base_branch" => "feature" }
    ])
    expect(File.exist?(File.join(run.worktrees.last["path"], "feature.txt"))).to be(true)

    unknown = mcp_result("/mcp/admin", "queue_run", task: "x", workspace: workspace.name, baseBranch: { nope: "main" })
    expect(unknown["isError"]).to be(true)
  end

  it "refuses to remove a repository a queued job uses, and removes it once none does", :fake_herdr do
    run = queue("Hold lib [fake-agent: manual]")
    refused = mcp_result("/mcp/admin", "update_workspace", workspace: workspace.name, removeRepository: "lib")
    expect(refused["isError"]).to be(true)
    expect(refused.dig("content", 0, "text")).to include(run.run_id)

    Orchestrator::SessionClose.call(run)
    removed = mcp_call("/mcp/admin", "update_workspace", workspace: workspace.name, removeRepository: "lib")
    expect(removed["repositories"].map { |repository| repository["name"] }).to eq([ "app" ])
  end

  it "keeps every worktree on close while one holds work, and reopens the job on them", :fake_herdr do
    run = queue("Leave work in lib [fake-agent: manual]")
    root = run.job_root
    File.write(File.join(root, "lib", "draft.rb"), "half done\n")
    report(run, "done", "Draft in lib")

    closed = Orchestrator::SessionClose.call(run)
    expect(closed[:worktree]).to eq("kept")
    expect(run.reload).to be_kept_worktree
    expect(fake_herdr.workspace_ids).to be_empty
    # The janitor's sweep leaves the unsaved one, and removes the clean one.
    Orchestrator::WorktreeJanitor.sweep(workspace)
    expect(File.exist?(File.join(root, "lib", "draft.rb"))).to be(true)
    expect(File.exist?(File.join(root, "app"))).to be(false)

    perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) { Orchestrator::SessionReopen.call(run) }
    expect(run.reload.live_session).to be_present
    expect(run.job_root).to eq(root)
    expect(File.read(File.join(root, "lib", "draft.rb"))).to eq("half done\n")
    expect(git(File.join(root, "app"), "rev-parse", "--abbrev-ref", "HEAD")).to eq(run.branch_name)
    expect(fake_herdr.requests_for("workspace.create").last).to include("cwd" => root)
  end

  describe "a command session" do
    before { allow(Orchestrator::Runner::ShellEnvironment).to receive(:for) { |env| env } }

    it "checks each repository out at its own ref, side by side" do
      run_id = nil
      perform_enqueued_jobs(only: [ RunDispatchJob, StartRunSessionJob ]) do
        run_id = mcp_call("/mcp/admin", "queue_run", workspace: workspace.name, kind: "command",
          command: "LC_ALL=C ls app lib > \"$PANEYARD_OUT/listing.txt\"", ref: { lib: "feature" }).fetch("runId")
      end
      run = Run.find_by!(run_id:)
      wait_for(timeout: 15) do
        perform_enqueued_jobs(only: [ RunDispatchJob ]) { RunSessionReconcileJob.perform_now }
        run.reload.terminal?
      end

      expect(run.status).to eq("completed")
      command = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name).fetch("command")
      expect(command["repositories"]).to eq([
        { "name" => "app", "ref" => "main", "commit" => git(workspace.repository_path, "rev-parse", "main") },
        { "name" => "lib", "ref" => "feature", "commit" => git(lib_path, "rev-parse", "feature") }
      ])
      listing = mcp_call("/mcp/admin", "get_run", runId: run.run_id, workspace: workspace.name, outFile: "listing.txt")
      expect(listing.dig("outFile", "content")).to eq("app:\nREADME.md\n\nlib:\nREADME.md\nfeature.txt\n")
    end
  end
end
