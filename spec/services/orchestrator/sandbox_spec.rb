require "rails_helper"
require "open3"

# A sandbox instance can boot against a copy of production's database, full
# of real workspace paths and real session pids. These are the lines that
# keep it from acting on any of them.
RSpec.describe Orchestrator::Sandbox do
  let(:sandbox_root) { Dir.mktmpdir("sandbox-root") }

  # Fixtures are created first, as the real instance would have: the point is
  # what a sandbox does with records it did not create.
  def sandbox_on!
    ENV["PANEYARD_SANDBOX"] = "1"
  end

  around do |example|
    ENV["PANEYARD_SANDBOX_ROOT"] = sandbox_root
    example.run
  ensure
    ENV.delete("PANEYARD_SANDBOX")
    ENV.delete("PANEYARD_SANDBOX_ROOT")
  end

  it "ignores an inherited HERDR_SOCKET_PATH and only talks to its own fake herdr" do
    original = ENV["HERDR_SOCKET_PATH"]
    ENV["HERDR_SOCKET_PATH"] = File.expand_path("~/.config/herdr/herdr.sock")
    sandbox_on!

    expect(Orchestrator::Runner::Herdr.socket_path).to eq(PaneyardSandbox.herdr_socket_path(sandbox_root))
    expect(Orchestrator::Runner::Herdr.socket_path).to start_with(Dir.tmpdir)
    expect(Orchestrator::Runner::Herdr.socket_path.bytesize).to be < 104
  ensure
    ENV["HERDR_SOCKET_PATH"] = original
  end

  it "only accepts workspaces inside the sandbox root" do
    sandbox_on!
    outside = Workspace.new(name: "real", repository_path: Dir.mktmpdir("real-project"))
    inside = Workspace.new(name: "scratch", repository_path: File.join(sandbox_root, "repos", "demo"))

    expect(outside).not_to be_valid
    expect(outside.errors["checkouts.repository_path"].join).to include("inside the sandbox root")
    expect(inside).to be_valid
  end

  it "clones a workspace onto a runner only into its root, from an origin inside it" do
    sandbox_on!
    inside = File.join(sandbox_root, "Source", "app")

    expect { Orchestrator::Sandbox.guard_clone!(path: "/home/me/Source/app", origin_path: File.join(sandbox_root, "origin.git")) }
      .to raise_error(Orchestrator::Sandbox::Violation, /clone a repository into/)
    expect { Orchestrator::Sandbox.guard_clone!(path: inside, origin_path: nil) }
      .to raise_error(Orchestrator::Sandbox::Violation, /origin outside/)
    expect { Orchestrator::Sandbox.guard_clone!(path: inside, origin_path: "/home/me/code/app") }
      .to raise_error(Orchestrator::Sandbox::Violation, /origin outside/)
    expect { Orchestrator::Sandbox.guard_clone!(path: inside, origin_path: File.join(sandbox_root, "origin.git")) }.not_to raise_error
    expect { Orchestrator::Runner.local.ensure_checkout(path: inside, origin_url: "git@github.com:me/app.git") }
      .to raise_error(Orchestrator::Runner::Error, /origin outside/)
    expect(File.exist?(inside)).to be(false)
  end

  it "never starts a new project: no directory outside it, and no GitHub repository even inside it" do
    # The plan also checks git's identity; give it one rather than depend on
    # the machine's (a CI runner has none), so only the sandbox guard objects.
    identity = File.join(sandbox_root, "gitconfig")
    File.write(identity, "[user]\n\tname = Spec\n\temail = spec@example.test\n")
    saved = ENV.to_h.slice("GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM")
    ENV["GIT_CONFIG_GLOBAL"] = identity
    ENV["GIT_CONFIG_NOSYSTEM"] = "1"
    gh = use_fake_gh!(File.join(sandbox_root, "fake-gh"))
    sandbox_on!

    outside = Orchestrator::WorkspaceCreation.create(name: "real", path: File.join(Dir.tmpdir, "paneyard-sandbox-real")).last
    inside = Orchestrator::WorkspaceCreation.create(name: "scratch", path: File.join(sandbox_root, "scratch")).last

    expect(outside["problems"].map { |problem| problem["code"] }).to eq(%w[outside_sandbox])
    expect(inside["problems"].map { |problem| problem["message"] }).to eq([ "sandbox refuses to create or clone a GitHub repository: GitHub is outside #{sandbox_root}" ])
    expect(Orchestrator::Runner::GitHub.create_repository(full_name: "a/b", visibility: "private", source: sandbox_root))
      .to eq([ false, "sandbox refuses to create a GitHub repository: GitHub is outside #{sandbox_root}" ])
    expect(Orchestrator::Runner::GitHub.clone_repository(full_name: "a/b", target: File.join(sandbox_root, "b")))
      .to eq([ false, "sandbox refuses to clone a GitHub repository: GitHub is outside #{sandbox_root}" ])
    expect(gh.calls).to be_empty
    expect(File.exist?(File.join(sandbox_root, "scratch"))).to be(false)
    expect(Workspace.count).to eq(0)
  ensure
    %w[GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM].each { |key| saved&.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
  end

  it "will not even look at a repository outside the sandbox when registering one" do
    repository = create_source_checkout
    sandbox_on!

    result = Orchestrator::WorkspaceRegistration.register(name: "real", path: repository).last

    expect(result["problems"].map { |problem| problem["code"] }).to eq(%w[outside_sandbox])
    expect(result["problems"].first["message"]).to match(/sandbox refuses to register a workspace at .* outside/)
    expect(Workspace.find_by(name: "real")).to be_nil
  end

  it "refuses to provision a worktree outside the sandbox, whatever the database says" do
    workspace = create_workspace(repository_path: create_source_checkout)
    run, session = create_run_and_session(run: create_run(workspace:, status: "launching"))
    sandbox_on!

    expect { Orchestrator::GitWorktree.provision!(run, session:) }.to raise_error(Orchestrator::Runner::Error, /sandbox refuses .* outside/)
    output, = Open3.capture2("git", "-C", workspace.repository_path, "worktree", "list")
    expect(output.lines.size).to eq(1)
  end

  it "will not switch the checkout of, or open a lobby on, a workspace outside the sandbox" do
    workspace = create_workspace(repository_path: create_source_checkout)
    branch, = Open3.capture2("git", "-C", workspace.repository_path, "branch", "--show-current")
    sandbox_on!
    allow(Orchestrator::Runner::Herdr).to receive(:workspace_create)

    expect { Orchestrator::LobbyOpen.call(workspace, branch: "elsewhere") }
      .to raise_error(Orchestrator::Runner::Error, /sandbox refuses to switch the checkout of .* outside/)
    expect { Orchestrator::Runner.for(workspace).open_checkout_workspace(repository_path: workspace.repository_path, label: "x") }
      .to raise_error(Orchestrator::Runner::Error, /sandbox refuses to open a workspace on .* outside/)
    expect(Orchestrator::Runner::Herdr).not_to have_received(:workspace_create)
    expect(Open3.capture2("git", "-C", workspace.repository_path, "branch", "--show-current").first).to eq(branch)
  end

  it "never sweeps or releases worktrees of a workspace outside the sandbox" do
    workspace = create_workspace(repository_path: create_source_checkout)
    worktree = File.join(Dir.mktmpdir("outside-worktrees"), "done")
    system("git", "-C", workspace.repository_path, "worktree", "add", "-q", "-b", "paneyard/done", worktree, "main", exception: true)
    run = create_run(workspace:, status: "completed", worktree_name: "done", branch_name: "paneyard/done", target_root: worktree)
    sandbox_on!

    expect(Orchestrator::WorktreeJanitor.sweep_all).to eq(0)
    expect { Orchestrator::WorktreeJanitor.release!(run) }
      .to raise_error(Orchestrator::Runner::Error, /sandbox refuses/)
    expect(File.directory?(run.target_root)).to be(true)
  end

  it "will not copy the CLI transcripts of a worktree outside the sandbox" do
    run = create_run(status: "running", target_root: Dir.mktmpdir("outside-worktree"))
    sandbox_on!

    expect { Orchestrator::Runner.local.save_transcripts(run_id: run.run_id, driver: "claude", cwd: run.target_root, since: nil) }
      .to raise_error(Orchestrator::Runner::Error, /sandbox refuses to save the CLI transcripts of .* outside/)
    expect(Orchestrator::Runner::Transcripts).not_to have_received(:claude_config_dir)
  end

  it "refuses job finalization verification outside the sandbox before any Git or Herdr action" do
    repository = create_source_checkout
    sandbox_on!

    expect { Orchestrator::Runner.local.verify_job_finished!(repository_path: repository, path: repository, branch: "main", base_branch: "main") }
      .to raise_error(Orchestrator::Runner::Error, /sandbox refuses/)
  end

  it "allows push verification only for local remotes inside the sandbox" do
    sandbox_on!
    expect { described_class.guard_git_remote!(nil) }.to raise_error(described_class::Violation, /remote outside/)
    expect { described_class.guard_git_remote!(Dir.mktmpdir("outside-origin")) }.to raise_error(described_class::Violation)
    expect { described_class.guard_git_remote!(File.join(sandbox_root, "origin.git")) }.not_to raise_error
    ENV["PANEYARD_SANDBOX_REAL_HERDR"] = "1"
    expect { described_class.guard_git_remote!(nil) }.to raise_error(described_class::Violation)
  ensure
    ENV.delete("PANEYARD_SANDBOX_REAL_HERDR")
  end

  it "lets the process backend start only the fake agent, unless real herdr was opted in" do
    expect { described_class.guard_process_agent!(%w[claude -p], "claude") }.not_to raise_error
    sandbox_on!
    expect { described_class.guard_process_agent!(%w[claude -p], "claude") }.to raise_error(described_class::Violation, /real claude/)
    expect { described_class.guard_process_agent!([ "ruby", "/app/script/fake_agent", "exec" ], "codex") }.not_to raise_error
    ENV["PANEYARD_SANDBOX_REAL_HERDR"] = "1"
    expect { described_class.guard_process_agent!(%w[codex exec], "codex") }.not_to raise_error
  ensure
    ENV.delete("PANEYARD_SANDBOX_REAL_HERDR")
  end

  it "signals a command session's supervisor only when its session is under the root" do
    sandbox_on!
    spawn_supervisor = lambda do |dir|
      # A stand-in with the supervisor's command line: ruby, the script, the session directory.
      Process.spawn(RbConfig.ruby, "-e", "sleep 30", Rails.root.join("script", "command_session").to_s, dir, pgroup: true)
    end
    inside = spawn_supervisor.call(File.join(sandbox_root, "run_sessions", "command-sessions", "x-1"))
    outside = spawn_supervisor.call(File.join(Dir.tmpdir, "elsewhere", "command-sessions", "x-1"))
    sleep 0.2

    expect(described_class.allows_signal?(inside)).to be(true)
    expect(described_class.allows_signal?(outside)).to be(false)
  ensure
    [ inside, outside ].compact.each do |pid|
      Process.kill("KILL", -pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  it "lets Leftovers stop a process carrying a scratch folder under the root, whatever it runs, with real herdr too" do
    sandbox_on!
    ENV["PANEYARD_SANDBOX_REAL_HERDR"] = "1"
    pid = Process.spawn("sleep", "30", pgroup: true)

    expect(described_class.allows_leftover?(pid, File.join(sandbox_root, "run_sessions", "scratch", "r1"))).to be(true)
    expect(described_class.allows_leftover?(pid, File.join(Dir.tmpdir, "elsewhere", "scratch", "r1"))).to be(false)
    expect(described_class.allows_leftover?(pid, nil)).to be(false)
  ensure
    ENV.delete("PANEYARD_SANDBOX_REAL_HERDR")
    if pid
      Process.kill("KILL", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  it "refuses a network push destination before contacting it during finalization" do
    repository = create_source_checkout
    worktree = File.join(File.dirname(repository), "run")
    system("git", "-C", repository, "worktree", "add", "-q", "-b", "paneyard/sandbox-push", worktree, "main", exception: true)
    system("git", "-C", worktree, "commit", "--allow-empty", "-qm", "Unmerged work", exception: true)
    ENV["PANEYARD_SANDBOX_ROOT"] = File.dirname(repository)
    sandbox_on!
    expect(Orchestrator::Runner::Worktrees).not_to receive(:remote_refs)

    expect { Orchestrator::Runner.local.verify_job_finished!(repository_path: repository, path: worktree, branch: "paneyard/sandbox-push", base_branch: "main") }
      .to raise_error(Orchestrator::Runner::Error, /sandbox refuses to verify a remote/)
    expect(File.directory?(worktree)).to be(true)
  end

  it "does not signal a session pid that is not one of its fake agents" do
    pid = Process.spawn("sleep", "30", pgroup: true)
    _run, session = create_run_and_session(pid:)
    sandbox_on!

    Orchestrator::RunSessionRunner.kill_process(session)

    expect(Process.kill(0, pid)).to eq(1)
  ensure
    Process.kill("KILL", -pid) rescue nil
    Process.wait(pid) rescue nil
  end

  describe "with real herdr opted back in (bin/sandbox start --real-herdr)" do
    around do |example|
      example.run
    ensure
      ENV.delete("PANEYARD_SANDBOX_REAL_HERDR")
    end

    it "uses the herdr socket it was given, and labels what it shows there as the sandbox's" do
      original = ENV["HERDR_SOCKET_PATH"]
      ENV["HERDR_SOCKET_PATH"] = "/tmp/operator-herdr.sock"
      sandbox_on!
      ENV["PANEYARD_SANDBOX_REAL_HERDR"] = "1"
      allow(Orchestrator::Runner::Herdr).to receive(:request!).and_return("root_pane" => {})
      allow(Orchestrator::Runner::Herdr).to receive(:request).and_return({})

      Orchestrator::Runner::Herdr.worktree_create(cwd: sandbox_root, branch: "paneyard/fix-it-1234", base: "main", label: "fix-it-1234")
      Orchestrator::Runner::Herdr.notify(title: "Run r1 done")

      expect(Orchestrator::Runner::Herdr.socket_path).to eq("/tmp/operator-herdr.sock")
      expect(Orchestrator::Runner::Herdr).to have_received(:request!)
        .with("worktree.create", hash_including(label: "[sandbox] fix-it-1234"))
      expect(Orchestrator::Runner::Herdr).to have_received(:request)
        .with("notification.show", hash_including(title: "[sandbox] Run r1 done"))
    ensure
      ENV["HERDR_SOCKET_PATH"] = original
    end

    it "signals only pids its own sessions recorded" do
      pid = Process.spawn("sleep", "30", pgroup: true)
      _run, session = create_run_and_session(pid:)
      sandbox_on!
      ENV["PANEYARD_SANDBOX_REAL_HERDR"] = "1"

      expect(described_class.allows_signal?(Process.pid)).to be(false)
      Orchestrator::RunSessionRunner.kill_process(session)

      Process.wait(pid)
      expect { Process.kill(0, pid) }.to raise_error(Errno::ESRCH)
    ensure
      Process.kill("KILL", -pid) rescue nil
    end

    it "keeps worktrees confined either way" do
      sandbox_on!
      ENV["PANEYARD_SANDBOX_REAL_HERDR"] = "1"
      expect(described_class.allows_path?(Dir.mktmpdir("real-project"))).to be(false)
    end
  end

  describe "remote runners" do
    around do |example|
      example.run
    ensure
      ENV.delete("PANEYARD_SANDBOX_RUNNER_URLS")
    end

    it "calls only a loopback runner it started itself, never one a copied database registered" do
      ENV["PANEYARD_SANDBOX_RUNNER_URLS"] = "http://127.0.0.1:4100, http://mac.tailnet.ts.net:3100"
      real = RegisteredRunner.create!(name: "mac", kind: "remote", url: "http://mac.tailnet.ts.net:3100")
      own = RegisteredRunner.create!(name: "sandbox-remote", kind: "remote", url: "http://127.0.0.1:4100/")
      stray = RegisteredRunner.create!(name: "other", kind: "remote", url: "http://127.0.0.1:4200")
      sandbox_on!

      expect(described_class.allows_runner_url?(own.url)).to be(true)
      # Listed, but not loopback: a sandbox never leaves the machine.
      expect(described_class.allows_runner_url?(real.url)).to be(false)
      expect(described_class.allows_runner_url?(stray.url)).to be(false)
      expect { Orchestrator::Runner.for(real).checkout_branch(repository_path: "/home/me/app") }
        .to raise_error(Orchestrator::Runner::Error, /sandbox refuses to call the runner at http:\/\/mac/)
      expect { Orchestrator::Runner.for(stray).ping }.to raise_error(Orchestrator::Runner::Error, /sandbox refuses/)
    end

    it "refuses every runner when it started none" do
      sandbox_on!

      expect(described_class.allows_runner_url?("http://127.0.0.1:4100")).to be(false)
    end
  end

  it "changes nothing when it is off" do
    expect(described_class.allows_runner_url?("http://mac.tailnet.ts.net:3100")).to be(true)
    expect(described_class.allows_path?("/anywhere")).to be(true)
    expect(described_class.allows_signal?(1)).to be(true)
    expect(Orchestrator::Runner::Herdr.socket_path).to end_with("specs-have-no-herdr.sock")
  end
end

RSpec.describe "the spec suite's own herdr guard" do
  it "points Orchestrator::Runner::Herdr at a socket that does not exist, so an unstubbed call cannot reach herdr" do
    expect(Orchestrator::Runner::Herdr.socket_path).to end_with("paneyard-specs-have-no-herdr.sock")
    expect(File.exist?(Orchestrator::Runner::Herdr.socket_path)).to be(false)
    expect { Orchestrator::Runner::Herdr.request!("workspace.get", workspace_id: "w1") }
      .to raise_error(Orchestrator::Runner::Herdr::Unreachable)
  end
end
