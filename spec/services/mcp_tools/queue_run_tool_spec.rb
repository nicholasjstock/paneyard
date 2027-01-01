require "rails_helper"

RSpec.describe McpTools::QueueRunTool do
  # A real repository: the base branch is checked before anything is queued.
  let(:repository) { create_source_checkout(branches: [ "feature/payments" ]) }

  it "queues a run in an explicitly named workspace, from its default base branch, with no run session behind the call" do
    workspace = create_workspace(prefix: "queue-run-explicit", repository_path: repository)

    response = described_class.call(task: "Fix the flaky spec.", workspace: workspace.name, server_context: {})

    expect(response.error?).to be_falsey
    expect(response.structured_content).to include(baseBranch: "main")
    run = workspace.runs.sole
    expect(run).to have_attributes(task: "Fix the flaky spec.", status: "queued", launcher_variant: "claude", launched_by: "mcp",
      base_branch: "main", target_root: repository)
  end

  describe "sessionTools and extraMcpServers" do
    let(:workspace) { create_workspace(prefix: "queue-run-small", repository_path: repository) }

    it "keeps them in the run's job config and shows them" do
      response = described_class.call(task: "Small.", workspace: workspace.name, sessionTools: "report", extraMcpServers: [ "operator" ],
        clientKey: "k-1", server_context: {})

      expect(response.error?).to be_falsey
      expect(response.structured_content[:jobConfig]).to eq(sessionTools: "report", extraMcpServers: [ "operator" ])
      run = workspace.runs.sole
      expect(run).to be_report_only_tools
      expect(run.extra_mcp_server_names).to eq([ "operator" ])
    end

    it "leaves a job queued without them with every tool and every server" do
      described_class.call(task: "Plain.", workspace: workspace.name, server_context: {})

      run = workspace.runs.sole
      expect(run).not_to be_report_only_tools
      expect(run.extra_mcp_server_names).to be_nil
    end

    it "refuses a run session that asks for either, for itself or another job, queueing nothing" do
      _run, session = create_run_and_session(run: create_run(workspace:, prefix: "queue-run-small-caller"))

      [ { sessionTools: "report" }, { extraMcpServers: [] } ].each do |arguments|
        response = described_class.call(task: "Wider.", server_context: { run_session_id: session.id }, **arguments)
        expect(response.error?).to be_truthy
        expect(response.structured_content[:error]).to eq("job_config_invalid")
      end
      expect(workspace.runs.count).to eq(1)
    end

    it "refuses an unknown sessionTools" do
      response = described_class.call(task: "Bad.", workspace: workspace.name, sessionTools: "few", server_context: {})
      expect(response.error?).to be_truthy
      expect(workspace.runs.count).to eq(0)
    end
  end

  it "queues one run for a clientKey however often it is asked, and answers each time with that run" do
    workspace = create_workspace(prefix: "queue-run-client-key", repository_path: repository)
    other = create_workspace(prefix: "queue-run-client-key-other", repository_path: create_source_checkout)

    first = described_class.call(task: "Once.", workspace: workspace.name, clientKey: "lab-1", server_context: {})
    again = described_class.call(task: "Once, said differently.", workspace: workspace.name, clientKey: "lab-1", driver: "codex", server_context: {})

    run = workspace.runs.sole
    expect(run).to have_attributes(task: "Once.", client_key: "lab-1", launcher_variant: "claude")
    expect(first.structured_content).to include(runId: run.run_id, clientKey: "lab-1")
    expect(first.structured_content).not_to have_key(:duplicate)
    expect(again.structured_content).to include(runId: run.run_id, duplicate: true, driver: "claude")
    expect(McpTools::RunPresenter.summary(run)).to include(client_key: "lab-1")

    # A key is the workspace's own; without one, every call queues.
    described_class.call(task: "Elsewhere.", workspace: other.name, clientKey: "lab-1", server_context: {})
    2.times { described_class.call(task: "No key.", workspace: other.name, server_context: {}) }
    expect(other.runs.count).to eq(3)

    refused = described_class.call(task: "Long.", workspace: workspace.name, clientKey: "k" * 201, server_context: {})
    expect(refused.error?).to be(true)
    expect(workspace.runs.count).to eq(1)
  end

  it "queues a run from the base branch the caller names, whatever the repository has checked out" do
    workspace = create_workspace(prefix: "queue-run-branch", repository_path: repository, default_base_branch: "main")
    system("git", "-C", repository, "switch", "-q", "-c", "unrelated", exception: true)

    response = described_class.call(task: "Pay.", workspace: workspace.name, baseBranch: "feature/payments", server_context: {})

    expect(response.structured_content).to include(baseBranch: "feature/payments")
    expect(workspace.runs.sole.base_branch).to eq("feature/payments")
  end

  it "queues the driver and model the caller names, and says which it queued" do
    workspace = create_workspace(prefix: "queue-run-model", repository_path: repository)

    response = described_class.call(task: "Model.", workspace: workspace.name, driver: "codex", model: "gpt-5.5", server_context: {})

    expect(response.structured_content).to include(driver: "codex", model: "gpt-5.5")
    expect(workspace.runs.sole).to have_attributes(launcher_variant: "codex", model: "gpt-5.5")
  end

  it "refuses a model id that could pass for a flag, queueing nothing" do
    workspace = create_workspace(prefix: "queue-run-bad-model", repository_path: repository)

    response = described_class.call(task: "Model.", workspace: workspace.name, model: "--yolo", server_context: {})

    expect(response.error?).to be(true)
    expect(workspace.runs).to be_empty
  end

  it "uses the workspace's default base branch when it is not main" do
    system("git", "-C", repository, "branch", "develop", exception: true)
    workspace = create_workspace(prefix: "queue-run-develop", repository_path: repository, default_base_branch: "develop")

    described_class.call(task: "Dev.", workspace: workspace.name, server_context: {})

    expect(workspace.runs.sole.base_branch).to eq("develop")
  end

  it "refuses a base branch the repository does not have, queueing nothing" do
    workspace = create_workspace(prefix: "queue-run-missing", repository_path: repository)

    response = described_class.call(task: "Nope.", workspace: workspace.name, baseBranch: "feature/missing", server_context: {})

    expect(response.error?).to be(true)
    expect(response.structured_content).to include(error: "base_branch_invalid")
    expect(response.structured_content[:message]).to include("Base branch `feature/missing`", "no local branch")
    expect(workspace.runs).to be_empty
  end

  it "defaults to the calling run session's own workspace" do
    run, session = create_run_and_session(run: create_run(workspace: create_workspace(repository_path: repository)))

    described_class.call(task: "Follow-up work.", server_context: { run_session_id: session.id })

    expect(run.workspace.runs.find_by(task: "Follow-up work.")).to be_present
  end

  # An agent opened in a repository nobody registered must not have its job
  # land in whichever workspace happens to be oldest.
  it "requires a workspace from outside a run, even when only one is registered, and points at register_workspace" do
    only = create_workspace(prefix: "queue-run-only")

    response = described_class.call(task: "Do something here.", server_context: {})

    expect(response.error?).to be(true)
    expect(response.structured_content[:message]).to include(
      "workspace is required", "#{only.name} (#{only.repository_path})", "register_workspace"
    )
    expect(only.runs).to be_empty
  end

  it "says no workspace is registered yet, and how to register one" do
    response = described_class.call(task: "Do something here.", server_context: {})

    expect(response.structured_content[:message]).to include("No workspace is registered yet", "register_workspace")
  end

  it "rejects a blank task" do
    workspace = create_workspace(prefix: "queue-run-blank")

    response = described_class.call(task: "", workspace: workspace.name, server_context: {})

    expect(response.error?).to be(true)
    expect(workspace.runs).to be_empty
  end

  it "errors on an unknown workspace instead of silently picking a default" do
    response = described_class.call(task: "Do something.", workspace: "no-such-workspace", server_context: {})

    expect(response.error?).to be(true)
  end

  describe "after" do
    let(:workspace) { create_workspace(prefix: "queue-run-after", repository_path: repository) }

    def queue(task, **arguments)
      described_class.call(task:, workspace: workspace.name, server_context: {}, **arguments)
    end

    it "records the runs to wait for, and says it is waiting for them" do
      first = create_run(workspace:, prefix: "after-first", status: "running", base_branch: "main")

      response = queue("Build on it.", after: [ first.run_id ])

      expect(response.error?).to be_falsey
      expect(response.structured_content).to include(status: "queued", after: [ first.run_id ])
      expect(response.structured_content[:dependencies]).to include(state: "waiting", reason: include(first.run_id, "`main`"))
      expect(workspace.runs.find_by(task: "Build on it.").dependency_run_ids).to eq([ first.run_id ])
    end

    it "is not told it is behind older runs that are waiting or blocked on their own after" do
      running = create_run(workspace:, prefix: "after-running", status: "running", base_branch: "main")
      failed = create_run(workspace:, prefix: "after-failed", status: "failed", base_branch: "main")
      create_run(workspace:, prefix: "after-waiting", status: "queued", base_branch: "main", dependency_run_ids: [ running.run_id ])
      create_run(workspace:, prefix: "after-blocked", status: "queued", base_branch: "main", dependency_run_ids: [ failed.run_id ])
      create_run(workspace:, prefix: "after-ready", status: "queued", base_branch: "main", created_at: 1.minute.ago)

      expect(queue("Next.").structured_content).to include(queuedBehind: 1)
    end

    {
      "a run that does not exist" => [ -> { "run-missing" }, "there is no run run-missing" ],
      "a run in another workspace" => [ -> { create_run(prefix: "after-elsewhere", base_branch: "main").run_id }, "is in workspace" ],
      "a run from another base branch" => [
        -> { create_run(workspace:, prefix: "after-payments", base_branch: "feature/payments").run_id }, "starts from `feature/payments`, not `main`"
      ],
      "a failed run" => [ -> { create_run(workspace:, prefix: "after-failed", status: "failed").run_id }, "is failed" ],
      "a stopped run" => [ -> { create_run(workspace:, prefix: "after-stopped", status: "stopped").run_id }, "is stopped" ]
    }.each do |what, (dependency, message)|
      it "refuses to wait for #{what}, queueing nothing" do
        id = instance_exec(&dependency)
        before = Run.count

        response = queue("Wait.", after: [ id ])

        expect(response.error?).to be(true)
        expect(response.structured_content).to include(error: "dependency_invalid", message: include(message))
        expect(Run.count).to eq(before)
      end
    end
  end

  describe "runner" do
    let(:workspace) { create_workspace(prefix: "queue-run-runner", repository_path: repository) }
    # Another machine's checkout of the same project. Remote runners have no
    # client yet, so the local one answers for it here, against this copy.
    let(:laptop_checkout) { create_source_checkout(name: "laptop-copy") }
    let(:laptop) { RegisteredRunner.create!(name: "laptop", kind: "remote", url: "http://laptop.tailnet:3100", max_concurrent_runs: 2) }

    before do
      allow(Orchestrator::Runner).to receive(:resolve).and_call_original
      allow(Orchestrator::Runner).to receive(:resolve).with(laptop).and_return(Orchestrator::Runner.local)
    end

    def check_out_on_laptop
      workspace.checkouts.create!(runner: laptop, repository_path: laptop_checkout)
    end

    it "queues on the local runner, saying so and nothing else new, when it is the only one" do
      response = described_class.call(task: "Here.", workspace: workspace.name, server_context: {})

      expect(response.structured_content).to include(runner: "local")
      expect(response.structured_content.keys).to contain_exactly(
        :runId, :workspace, :runner, :baseBranch, :driver, :model, :status, :after, :dependencies, :queuedBehind, :capacity
      )
      expect(workspace.runs.sole).to have_attributes(runner: RegisteredRunner.local, target_root: repository)
    end

    it "queues on the runner the caller names, in that runner's checkout, and reports its own cap" do
      check_out_on_laptop

      response = described_class.call(task: "There.", workspace: workspace.name, runner: "laptop", server_context: {})

      expect(response.error?).to be_falsey
      expect(response.structured_content).to include(runner: "laptop", runnerCapacity: { limit: 2, inFlight: 0 })
      expect(workspace.runs.sole).to have_attributes(runner: laptop, target_root: laptop_checkout)
    end

    it "checks the base branch in the named runner's own checkout" do
      check_out_on_laptop

      response = described_class.call(task: "There.", workspace: workspace.name, runner: "laptop",
        baseBranch: "feature/payments", server_context: {})

      expect(response.structured_content).to include(error: "base_branch_invalid")
      expect(workspace.runs).to be_empty
    end

    it "defaults to the calling run's own runner" do
      check_out_on_laptop
      _run, session = create_run_and_session(run: create_run(workspace:, runner: laptop))

      response = described_class.call(task: "Follow up.", server_context: { run_session_id: session.id })

      expect(response.structured_content).to include(runner: "laptop")
      expect(workspace.runs.find_by(task: "Follow up.").runner).to eq(laptop)
    end

    it "refuses a runner with no checkout of the workspace and nowhere to clone one, listing the valid runners" do
      laptop

      response = described_class.call(task: "There.", workspace: workspace.name, runner: "laptop", server_context: {})

      expect(response.structured_content).to include(error: "runner_invalid", message: include("no checkout", "no projects directory", "local"))
      expect(workspace.runs).to be_empty
    end

    it "queues on a runner with no checkout but a projects directory, without cloning yet: that waits for the launch" do
      laptop.update!(projects_dir: "/Users/me/Source")
      allow(Orchestrator::Runner.local).to receive(:ensure_checkout)

      response = described_class.call(task: "There.", workspace: workspace.name, runner: "laptop",
        baseBranch: "feature/anything", server_context: {})

      expect(response.error?).to be_falsey
      expect(response.structured_content).to include(runner: "laptop", clonesAtLaunch: true, baseBranch: "feature/anything")
      expect(workspace.runs.sole).to have_attributes(runner: laptop, target_root: "/Users/me/Source/#{workspace.name}")
      expect(Orchestrator::Runner.local).not_to have_received(:ensure_checkout)
      expect(workspace.checkouts.reload.map(&:runner)).to eq([ RegisteredRunner.local ])
    end

    it "defaults to a runner the workspace is checked out on, the local one first, else the one it is on" do
      laptop.update!(projects_dir: "/Users/me/Source")
      expect(described_class.call(task: "A.", workspace: workspace.name, server_context: {}).structured_content).to include(runner: "local")

      remote_only = Workspace.new(name: "remote-only", origin_url: "https://example.test/remote-only.git")
      remote_only.record_checkout(laptop, laptop_checkout)
      remote_only.save!

      response = described_class.call(task: "B.", workspace: "remote-only", server_context: {})
      expect(response.structured_content).to include(runner: "laptop")
      expect(response.structured_content).not_to have_key(:clonesAtLaunch)
      expect(remote_only.runs.sole).to have_attributes(runner: laptop, target_root: laptop_checkout)

      # The local runner can still be named: it clones the workspace at launch.
      response = described_class.call(task: "C.", workspace: "remote-only", runner: "local", server_context: {})
      expect(response.structured_content).to include(runner: "local", clonesAtLaunch: true)
    end

    it "refuses a runner that does not exist" do
      response = described_class.call(task: "There.", workspace: workspace.name, runner: "mars", server_context: {})

      expect(response.structured_content).to include(error: "runner_invalid", message: include("no runner named \"mars\"", "local"))
    end
  end
end
