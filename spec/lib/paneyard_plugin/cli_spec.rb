require "spec_helper"
require "stringio"
require "tmpdir"
require_relative "../../../lib/paneyard_plugin/cli"

# The popups' conversations, against a stand-in daemon and client: what the
# operator types in, what gets queued, registered or closed. Booting the real
# app behind them is bin/herdr-plugin's job, covered by the daemon spec and by
# trying the plugin in herdr.
RSpec.describe PaneyardPlugin::Cli do
  let(:state) { Dir.mktmpdir("paneyard-plugin-cli") }
  let(:daemon) do
    instance_double(PaneyardPlugin::Daemon, status: nil,
      ensure_running: PaneyardPlugin::Daemon::Result.new(outcome: :running, pid: 1, port: 7999, url: "http://127.0.0.1:7999"))
  end
  let(:client) { instance_double(PaneyardPlugin::Client) }
  let(:out) { StringIO.new }
  let(:herdr_calls) { [] }

  def run_cli(command, input: "", context: {})
    env = {
      "HERDR_PLUGIN_STATE_DIR" => state, "HERDR_PLUGIN_CONFIG_DIR" => state, "PATH" => ENV["PATH"],
      "HERDR_PLUGIN_CONTEXT_JSON" => JSON.generate(context)
    }
    cli = described_class.new(env:, out:, input: StringIO.new(input))
    allow(cli).to receive(:herdr) { |*args| herdr_calls << args }
    allow(cli).to receive(:herdr_json).and_return(nil)
    yield cli if block_given?
    cli.call([ command ])
  end

  before do
    allow(PaneyardPlugin::Daemon).to receive(:new).and_return(daemon)
    allow(PaneyardPlugin::Client).to receive(:new).with("http://127.0.0.1:7999").and_return(client)
  end

  after { FileUtils.rm_rf(state) }

  describe "attach and takeover" do
    let(:worktree) { Dir.mktmpdir("attach-worktree") }
    let(:execs) { [] }

    def cli_command(*argv, input: "")
      env = { "HERDR_PLUGIN_STATE_DIR" => state, "HERDR_PLUGIN_CONFIG_DIR" => state, "PATH" => ENV["PATH"] }
      input = StringIO.new(input) if input.is_a?(String)
      described_class.new(env:, out:, input:, poll_seconds: 0.01,
        exec: ->(cwd, command, args) { execs << [ cwd, command, args ] }).call(argv)
    end

    let(:taken) do
      { "cwd" => worktree, "command" => "claude", "args" => %w[--resume abc --permission-mode bypassPermissions], "cliSessionId" => "abc" }
    end

    before do
      allow(client).to receive(:runs).and_return([
        [ { "name" => "other" }, { "runs" => [ { "runId" => "run-1" } ] } ],
        [ { "name" => "paneyard" }, { "runs" => [ { "runId" => "run-2" } ] } ]
      ])
    end

    after { FileUtils.rm_rf(worktree) }

    it "takeover takes a process-backend job over and resumes its conversation in its worktree, in this terminal" do
      expect(client).to receive(:take_over).with("run-2", workspace: "paneyard").and_return(taken)

      expect(cli_command("takeover", "run-2")).to eq(0)
      expect(execs).to eq([ [ worktree, "claude", %w[--resume abc --permission-mode bypassPermissions] ] ])
      expect(out.string).to include("Took run-2 over", "abc")
    end

    it "attach follows a process-backend job's transcript, status and reports, sends what is typed, and detaches" do
      polls = [
        { "transcript" => { "lines" => [ "> # Task", "working on it" ], "next" => 2, "agentStatus" => "working" },
          "checkpoints" => [ { "outcome" => "done", "at" => "t0", "summary" => "old" } ] },
        { "transcript" => { "lines" => [ "> #{PaneyardPlugin::AttachView::OPERATOR_MESSAGE}", "", "look at parser.rb" ], "next" => 5,
                            "agentStatus" => "idle" },
          "checkpoints" => [ { "outcome" => "done", "at" => "t0", "summary" => "old" },
                             { "outcome" => "blocked", "at" => "t1", "summary" => "Which parser?" } ] }
      ]
      positions = []
      # The terminal: one line typed, then ctrl+d once the view has polled
      # four times.
      typed, typing = IO.pipe
      typing.puts("look at parser.rb")
      allow(client).to receive(:run) do |_run_id, workspace:, transcript_from: nil|
        positions << transcript_from
        typing.close if positions.size == 4
        { "backend" => "process", "status" => "running", "session" => { "live" => true } }
          .merge(transcript_from.nil? ? {} : polls[positions.size - 2] || polls.last.merge("transcript" => { "lines" => [], "next" => 5, "agentStatus" => "idle" }))
      end
      expect(client).to receive(:send_message).with("run-2", workspace: "paneyard", message: "look at parser.rb")
        .and_return("submitted" => true, "agentStatus" => "working")
      expect(client).not_to receive(:take_over)

      expect(cli_command("attach", "run-2", input: typed)).to eq(0)

      # (A poll may slip in before ctrl+d is read; it reads on from 5.)
      expect(positions.first(4)).to eq([ nil, -PaneyardPlugin::AttachView::INITIAL_LINES, 2, 5 ])
      expect(positions.drop(4) - [ 5 ]).to be_empty
      expect(out.string).to include("> # Task", "run-2: working", "1 earlier report(s)", "(queued: the agent is mid-turn",
        "(the agent picked up your message: look at parser.rb)", "report: blocked (t1)", "Which parser?", "run-2: idle",
        "Detached from run-2; it keeps running.")
      expect(out.string).not_to include("\nold\n")
      expect(execs).to be_empty
    end

    it "/takeover typed in the view does what takeover does" do
      allow(client).to receive(:run).and_return("backend" => "process", "status" => "running", "session" => { "live" => true },
        "transcript" => { "lines" => [], "next" => 0, "agentStatus" => "idle" })
      expect(client).to receive(:take_over).with("run-2", workspace: "paneyard").and_return(taken)

      expect(cli_command("attach", "run-2", input: "/takeover\n")).to eq(0)
      expect(execs).to eq([ [ worktree, "claude", %w[--resume abc --permission-mode bypassPermissions] ] ])
    end

    it "stops following once the job's session is over" do
      allow(client).to receive(:run).and_return("backend" => "process", "status" => "completed", "session" => { "live" => false })

      expect(cli_command("attach", "run-2")).to eq(0)
      expect(out.string).to include("run-2 is finished (completed)")
    end

    it "attach on a herdr-backend job does what it did before: take_over_session, which says to use herdr" do
      allow(client).to receive(:run).and_return("backend" => "herdr", "status" => "running")
      expect(client).to receive(:take_over).and_raise(PaneyardPlugin::Client::Error, "a herdr session is attached with herdr")

      expect(cli_command("attach", "run-2")).to eq(1)
    end

    it "says how when no run is given, or the job is not live" do
      expect(cli_command("attach")).to eq(1)
      expect(cli_command("takeover")).to eq(1)
      allow(client).to receive(:runs).and_return([ [ { "name" => "paneyard" }, { "runs" => [] } ] ])
      expect(cli_command("attach", "run-9")).to eq(1)
      expect(cli_command("takeover", "run-9")).to eq(1)
      expect(execs).to be_empty
    end
  end

  describe "menu-ui" do
    it "routes one menu choice without requiring separate global key bindings" do
      run_cli("menu-ui", input: "l\n") do |cli|
        expect(cli).to receive(:layout_ui)
      end

      expect(out.string).to include("Hand off a task", "Jobs and reports", "Open a lobby", "New workspace", "Job layout for this repository")
    end

    it "offers the new workspace screen" do
      run_cli("menu-ui", input: "n\n") do |cli|
        expect(cli).to receive(:project_ui)
      end
    end

    it "closes without doing anything when no choice is made" do
      run_cli("menu-ui") do |cli|
        expect(cli).not_to receive(:queue_ui)
        expect(cli).not_to receive(:runs_ui)
      end

      expect(out.string).to include("Cancelled.")
    end
  end

  describe "queue-ui" do
    let(:workspace) { { "id" => 3, "name" => "app", "repositoryPath" => "/code/app", "defaultBaseBranch" => "main" } }

    before do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ nil, nil ])
      allow(client).to receive(:models).and_return({})
    end

    it "queues a multi-line task in the workspace the pane is in, from its default base branch off any branch" do
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:queue).and_return("runId" => "run-1", "baseBranch" => "main", "queuedBehind" => 0,
        "capacity" => { "inFlight" => 1, "limit" => 4 })

      status = run_cli("queue-ui", input: "Fix the flaky spec.\nRun it ten times.\n\n\ncodex\n\n\n",
        context: { "focused_pane_cwd" => "/code/app/spec" })

      expect(status).to eq(0)
      expect(client).to have_received(:queue)
        .with(task: "Fix the flaky spec.\nRun it ten times.", workspace: "app", base_branch: "main", driver: "codex", model: nil)
      expect(out.string).to include("PANEYARD  /  NEW RUN", "Base branch (Enter for main)", "Queued run-1 from main.")
    end

    it "starts from the branch the pane is on when Enter is pressed" do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/app", "feature/payments" ])
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:queue).and_return("runId" => "run-3", "baseBranch" => "feature/payments", "capacity" => {})

      # A pane in a herdr worktree of the repository, wherever herdr put it.
      run_cli("queue-ui", input: "Task\n\n\n\n\n", context: { "focused_pane_cwd" => "/Users/me/.herdr/worktrees/app/x" })

      expect(out.string).to include("Base branch (Enter for feature/payments; workspace default: main)")
      expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "feature/payments", driver: nil, model: nil)
    end

    describe "with more than one runner" do
      let(:workspace) do
        { "id" => 3, "name" => "app", "repositoryPath" => "/code/app", "defaultBaseBranch" => "main",
          "runners" => [ { "name" => "local", "kind" => "local", "repositoryPath" => "/code/app" },
            { "name" => "laptop", "kind" => "remote", "repositoryPath" => "/Users/me/app" } ] }
      end

      before do
        allow(client).to receive(:workspaces).and_return([ workspace ])
        allow(client).to receive(:queue) { |**args| { "runId" => "run-7", "runner" => args[:runner], "baseBranch" => "main", "capacity" => {} } }
      end

      it "offers the runners, and Enter picks this machine's" do
        run_cli("queue-ui", input: "Task\n\n\n\n\n\n", context: { "focused_pane_cwd" => "/code/app" })

        expect(out.string).to include("local  (this machine)", "laptop", "Runner (Enter for local", "Queued run-7 on local from main.")
        expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: nil, model: nil, runner: "local")
      end

      it "queues on the runner picked by number or name" do
        run_cli("queue-ui", input: "Task\n\n\nmars\n2\n\n\n", context: { "focused_pane_cwd" => "/code/app" })

        expect(out.string).to include("No runner mars.", "Runs on laptop, from its own copy of the branch")
        expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: nil, model: nil, runner: "laptop")
      end
    end

    it "asks nothing about runners when the workspace is on one" do
      allow(client).to receive(:workspaces).and_return([ workspace.merge("runners" => [ { "name" => "local", "kind" => "local" } ]) ])
      allow(client).to receive(:queue).and_return("runId" => "run-8", "baseBranch" => "main", "capacity" => {})

      run_cli("queue-ui", input: "Task\n\n\n\n\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(out.string).not_to include("Runner")
      expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: nil, model: nil)
    end

    it "queues from the branch the operator types instead" do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/app", "feature/payments" ])
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:queue).and_return("runId" => "run-5", "baseBranch" => "main", "capacity" => {})

      run_cli("queue-ui", input: "Task\n\nmain\n\n\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: nil, model: nil)
    end

    it "registers the pane's repository first when it is not a workspace yet" do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/other", "main" ])
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:register).and_return("name" => "other", "repositoryPath" => "/code/other", "defaultBaseBranch" => "main")
      allow(client).to receive(:queue).and_return("runId" => "run-2", "queuedBehind" => 2, "capacity" => {})

      run_cli("queue-ui", input: "Task\n\n\n\n\n", context: { "focused_pane_cwd" => "/code/other/lib" })

      expect(client).to have_received(:register).with(path: "/code/other")
      expect(client).to have_received(:queue).with(task: "Task", workspace: "other", base_branch: "main", driver: nil, model: nil)
    end

    context "from a pane running an agent" do
      let(:pane_context) do
        { "focused_pane_cwd" => "/code/app", "focused_pane_id" => "w1:p1", "focused_pane_agent" => "codex" }
      end
      let(:process_info) do
        { "result" => { "process_info" => { "foreground_processes" => [
          { "argv" => [ "caffeinate", "-i" ] },
          { "argv" => [ "node", "/opt/bin/codex", "-c", 'model="gpt-5.5"', "--search" ] }
        ] } } }
      end

      before do
        allow(client).to receive(:workspaces).and_return([ workspace ])
        allow(client).to receive(:queue).and_return("runId" => "run-6", "baseBranch" => "main", "driver" => "codex",
          "model" => "gpt-5.5", "capacity" => {})
        allow(client).to receive(:models).with("codex", workspace: "app")
          .and_return("defaultModel" => nil, "models" => [ { "id" => "gpt-5.5", "label" => "GPT-5.5" }, { "id" => "gpt-5.4-mini" } ])
        allow(client).to receive(:models).with("claude", workspace: "app")
          .and_return("defaultModel" => "opus", "models" => [ { "id" => "sonnet", "label" => "Sonnet" } ])
      end

      it "defaults to that pane's agent and the model on its command line" do
        run_cli("queue-ui", input: "Task\n\n\n\n\n\n", context: pane_context) do |cli|
          allow(cli).to receive(:herdr_json).with("pane", "process-info", "--pane", "w1:p1").and_return(process_info)
        end

        expect(out.string).to include("Agent: claude, codex (Enter for codex, this pane's)",
          "Model (Enter for gpt-5.5, this pane's; or a number; or a model id)", "Queued run-6 from main (codex, gpt-5.5).")
        expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: "codex", model: "gpt-5.5")
      end

      it "prefers the model the session log says it is on now, resolving a /model switch's display name" do
        allow(PaneyardPlugin::SessionModel).to receive(:for).and_return(
          PaneyardPlugin::SessionModel::Result.new(id: "gpt-5.5", switched_to: "GPT-5.4 Mini"))
        allow(client).to receive(:models).with("codex", workspace: "app")
          .and_return("models" => [ { "id" => "gpt-5.5", "label" => "GPT-5.5" }, { "id" => "gpt-5.4-mini", "label" => "GPT-5.4 Mini — gpt-5.4-mini" } ])

        run_cli("queue-ui", input: "Task\n\n\n\n\n\n", context: pane_context) do |cli|
          allow(cli).to receive(:herdr_json).with("agent", "get", "w1:p1")
            .and_return("result" => { "agent" => { "agent_session" => { "agent" => "codex", "kind" => "id", "value" => "019f-abc" } } })
        end

        expect(PaneyardPlugin::SessionModel).to have_received(:for).with("codex", "019f-abc", env: anything)
        expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: "codex", model: "gpt-5.4-mini")
      end

      it "takes another agent, and a model picked by number from that agent's list" do
        run_cli("queue-ui", input: "Task\n\n\nclaude\n1\n\n", context: pane_context) do |cli|
          allow(cli).to receive(:herdr_json).and_return(process_info)
        end

        expect(out.string).to include("Model (Enter for opus, the default; or a number; or a model id)")
        expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: "claude", model: "sonnet")
      end

      it "takes a model id typed in, and leaves the model to the server when the pane's command line names none" do
        run_cli("queue-ui", input: "Task\n\n\n\ngpt-5.4-mini\n\n", context: pane_context)
        run_cli("queue-ui", input: "Task\n\n\n\n\n\n", context: pane_context)

        expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: "codex", model: "gpt-5.4-mini")
        expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: "codex", model: nil)
        expect(out.string).to include("Model (Enter for codex's own default; or a number; or a model id)")
      end
    end

    it "asks for the base branch again, keeping the task, when the one typed does not exist" do
      allow(client).to receive(:workspaces).and_return([ workspace ])
      calls = 0
      allow(client).to receive(:queue) do |**args|
        calls += 1
        if calls == 1
          raise PaneyardSandbox::McpClient::ToolError.new("queue_run failed",
            "error" => "base_branch_invalid", "message" => "Base branch `nope`: there is no local branch `nope`.")
        end
        { "runId" => "run-4", "baseBranch" => args[:base_branch], "capacity" => {} }
      end

      run_cli("queue-ui", input: "Task\n\nnope\n\n\nmain\n\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "nope", driver: nil, model: nil)
      expect(client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: nil, model: nil)
      expect(out.string).to include("no local branch `nope`", "Queued run-4 from main.")
    end

    it "says it registered the repository on the task screen, which clears what came before" do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/other", "main" ])
      allow(client).to receive(:workspaces).and_return([])
      allow(client).to receive(:register).and_return("name" => "other", "repositoryPath" => "/code/other", "defaultBaseBranch" => "main")

      run_cli("queue-ui", input: "", context: { "focused_pane_cwd" => "/code/other" })

      expect(out.string.split("PANEYARD  /  NEW RUN").last).to include("Registered as a new workspace")
    end

    it "shows what to fix, and queues nothing, when the directory cannot be a workspace" do
      allow(client).to receive(:workspaces).and_return([])
      allow(client).to receive(:register).and_raise(PaneyardSandbox::McpClient::ToolError.new("register_workspace failed",
        "message" => "Nothing was registered.", "problems" => [ { "code" => "not_git", "message" => "Clone the repository first." } ]))
      allow(client).to receive(:queue)

      run_cli("queue-ui", input: "\n", context: { "focused_pane_cwd" => "/code/plain" })

      expect(out.string).to include("Nothing was changed", "1. Clone the repository first.")
      expect(client).not_to have_received(:queue)
    end

    it "queues nothing when the task is left empty" do
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:queue)

      run_cli("queue-ui", input: "", context: { "focused_pane_cwd" => "/code/app/main" })

      expect(out.string).to include("Nothing queued.")
      expect(client).not_to have_received(:queue)
    end

    it "keeps an error on screen until a key is pressed, since the popup closes when it exits" do
      allow(daemon).to receive(:ensure_running).and_raise(PaneyardPlugin::Error, "Paneyard exited while starting.")

      status = run_cli("queue-ui", context: { "focused_pane_cwd" => "/code/app/main" })

      expect(status).to eq(1)
      expect(out.string).to include("Paneyard: Paneyard exited while starting.", "Press Enter to close.")
    end

    it "submits on Enter and inserts a line on Shift-Enter in a terminal" do
      input = StringIO.new("First line\nSecond line\r")
      input.define_singleton_method(:tty?) { true }
      input.define_singleton_method(:raw) { |&block| block.call }
      input.define_singleton_method(:getch) { getc }
      terminal = StringIO.new
      terminal.define_singleton_method(:tty?) { true }
      cli = described_class.new(env: {}, out: terminal, input:)

      expect(cli.send(:read_task)).to eq("First line\nSecond line")
      expect(terminal.string).to include("First line", "Second line")
      # Still in raw mode: Enter's newline needs its own carriage return.
      expect(terminal.string).to end_with("\r\n")
    end

    it "repaints while backspacing across a line boundary" do
      input = StringIO.new("First\nxy\u007f\u007f\u007f line\r")
      input.define_singleton_method(:tty?) { true }
      input.define_singleton_method(:raw) { |&block| block.call }
      input.define_singleton_method(:getch) { getc }
      terminal = StringIO.new
      terminal.define_singleton_method(:tty?) { true }
      cli = described_class.new(env: {}, out: terminal, input:)

      expect(cli.send(:read_task)).to eq("First line")
      expect(terminal.string.scan("\e[u\e[J").length).to be > 3
    end
  end

  describe "close-ui" do
    let(:workspace) { { "id" => 3, "name" => "app", "repositoryPath" => "/code/app", "defaultBaseBranch" => "main" } }
    let(:run) { { "runId" => "run-9", "status" => "running", "session" => { "live" => true, "herdrWorkspace" => "w5" } } }

    before do
      allow(client).to receive(:runs).and_return([ [ workspace, { "runs" => [ run ] } ] ])
      allow(client).to receive(:run).with("run-9", workspace: "app").and_return(run)
    end

    it "closes the session of the run whose herdr workspace it was invoked in, once confirmed" do
      allow(client).to receive(:close).and_return("status" => "completed", "worktree" => "kept", "worktreeName" => "fix-9")

      run_cli("close-ui", input: "y\n\n", context: { "workspace_id" => "w5" })

      expect(client).to have_received(:close).with("run-9", workspace: "app")
      expect(out.string).to include("Closed. Run completed.", "Kept its worktree fix-9")
    end

    it "closes nothing without a yes" do
      allow(client).to receive(:close)

      run_cli("close-ui", input: "\n\n", context: { "workspace_id" => "w5" })

      expect(client).not_to have_received(:close)
      expect(out.string).to include("Left it running.")
    end

    it "says so outside a run's herdr workspace" do
      allow(client).to receive(:close)

      run_cli("close-ui", input: "\n", context: { "workspace_id" => "w1" })

      expect(out.string).to include("not a Paneyard job's")
      expect(client).not_to have_received(:close)
    end
  end

  describe "runs-ui" do
    let(:workspace) { { "id" => 3, "name" => "app", "repositoryPath" => "/code/app", "defaultBaseBranch" => "main" } }
    let(:parent) do
      { "runId" => "run-20261002-0900-7efb", "status" => "completed", "driver" => "claude", "task" => "The original",
        "branch" => "paneyard/original-7efb", "baseBranch" => "main", "followUpRunIds" => [ "run-20261002-1000-22da" ],
        "reopenable" => true, "session" => { "live" => false } }
    end
    let(:child) do
      { "runId" => "run-20261002-1000-22da", "status" => "queued", "driver" => "claude", "task" => "A follow-up",
        "branch" => "paneyard/follow-up-22da", "baseBranch" => "paneyard/original-7efb", "parentRunId" => parent["runId"] }
    end

    before do
      allow(client).to receive(:runs).and_return([ [ workspace, { "runs" => [ child, parent ] } ] ])
      allow(client).to receive(:run).with(parent["runId"], workspace: "app").and_return(parent)
    end

    it "marks a follow-up with its parent's short id" do
      run_cli("runs-ui", input: "q\n")

      lines = out.string.lines
      expect(lines.find { |line| line.include?("A follow-up") }).to match(/22da ↳7efb\s+queued/)
      expect(lines.find { |line| line.include?("The original") }).to match(/7efb\s+completed/)
    end

    it "shows a run waiting on another run's work as waiting or blocked, and why" do
      blocked = child.merge("after" => [ parent["runId"] ], "dependencies" => {
        "state" => "blocked", "reason" => "Blocked: #{parent['runId']} failed, and its work is not in `main`."
      })
      allow(client).to receive(:runs).and_return([ [ workspace, { "runs" => [ blocked, parent ] } ] ])
      allow(client).to receive(:run).with(child["runId"], workspace: "app").and_return(blocked)

      run_cli("runs-ui", input: "1\nq\n")

      expect(out.string.lines.find { |line| line.include?("A follow-up") }).to match(/queued\/blocked/)
      expect(out.string).to include("After: #{parent['runId']}", "Blocked: #{parent['runId']} failed", "s to start it without waiting")
    end

    it "releases a waiting run once confirmed" do
      waiting = child.merge("after" => [ parent["runId"] ], "dependencies" => { "state" => "waiting", "reason" => "Waiting." })
      allow(client).to receive(:runs).and_return([ [ workspace, { "runs" => [ waiting, parent ] } ] ])
      allow(client).to receive(:run).with(child["runId"], workspace: "app").and_return(waiting)
      allow(client).to receive(:release).and_return("status" => "queued", "after" => [])

      run_cli("runs-ui", input: "1\ns\ny\n\n")

      expect(client).to have_received(:release).with(child["runId"], workspace: "app")
      expect(out.string).to include("Released.")
    end

    it "shows a headless job's attach command instead of going to a herdr workspace" do
      headless = child.merge("status" => "running", "mode" => "headless", "session" => {
        "live" => true, "herdrWorkspace" => "pyd-1//w1",
        "attach" => { "command" => "herdr session attach pyd-1", "runner" => "local" }
      })
      allow(client).to receive(:run).with(child["runId"], workspace: "app").and_return(headless)

      run_cli("runs-ui", input: "1\nq\n")

      expect(out.string).to include("attach from a terminal outside herdr with `herdr session attach pyd-1`", "ctrl+b q detaches")
      expect(out.string).not_to include("f to go to its herdr workspace")
    end

    it "offers to cancel a queued run, and cancels it once confirmed" do
      allow(client).to receive(:run).with(child["runId"], workspace: "app").and_return(child)
      allow(client).to receive(:cancel).and_return("runId" => child["runId"], "status" => "stopped")

      run_cli("runs-ui", input: "1\nx\ny\n\n")

      expect(out.string).to include("x to cancel it", "never starts", "Cancelled. Run stopped.")
      expect(client).to have_received(:cancel).with(child["runId"], workspace: "app")
    end

    it "cancels nothing without a yes" do
      allow(client).to receive(:run).with(child["runId"], workspace: "app").and_return(child)
      allow(client).to receive(:cancel)

      run_cli("runs-ui", input: "1\nx\n\n\n")

      expect(client).not_to have_received(:cancel)
      expect(out.string).to include("Left it queued.")
    end

    it "shows why the server refused to cancel it" do
      allow(client).to receive(:run).with(child["runId"], workspace: "app").and_return(child)
      allow(client).to receive(:cancel).and_raise(
        PaneyardSandbox::McpClient::ToolError.new("refused", { "error" => "not_cancellable", "message" => "Run is launching, not queued." })
      )

      run_cli("runs-ui", input: "1\nx\ny\n\n")

      expect(out.string).to include("Run is launching, not queued.")
    end

    it "offers no cancel for a run that is not queued" do
      allow(client).to receive(:cancel)

      run_cli("runs-ui", input: "2\nx\nq\n")

      expect(out.string).not_to include("x to cancel")
      expect(client).not_to have_received(:cancel)
    end

    it "offers to reopen a closed run's session, and reopens it once confirmed" do
      allow(client).to receive(:reopen).and_return(
        "status" => "queued", "worktree" => "recreated", "queuedBehind" => 0, "capacity" => { "inFlight" => 4, "limit" => 4 }
      )

      run_cli("runs-ui", input: "2\no\ny\n\n")

      expect(out.string).to include("Follow-ups: run-20261002-1000-22da", "o to reopen its session")
      expect(client).to have_received(:reopen).with(parent["runId"], workspace: "app")
      expect(out.string).to include("Reopened. Run queued, in a worktree made again from its branch.", "4 of 4 sessions in use")
    end

    it "reopens nothing without a yes" do
      allow(client).to receive(:reopen)

      run_cli("runs-ui", input: "2\no\n\n\n")

      expect(client).not_to have_received(:reopen)
      expect(out.string).to include("Left it closed.")
    end

    it "shows why the server refused to reopen it" do
      allow(client).to receive(:reopen).and_raise(
        PaneyardSandbox::McpClient::ToolError.new("refused", { "error" => "not_reopenable", "message" => "Its branch no longer exists." })
      )

      run_cli("runs-ui", input: "2\no\ny\n\n")

      expect(out.string).to include("Its branch no longer exists.")
    end

    describe "moving a run to another runner" do
      let(:idle) do
        parent.merge("status" => "awaiting_review", "runner" => "local", "reopenable" => false, "moveTo" => [ "mac" ],
          "session" => { "live" => true, "status" => "done" })
      end

      before { allow(client).to receive(:run).with(parent["runId"], workspace: "app").and_return(idle) }

      it "offers its one other runner and moves it there once confirmed" do
        allow(client).to receive(:move).and_return(
          "runner" => "mac", "from" => "local", "worktree" => "/there/app-7efb", "reopened" => "kept",
          "sourceWorktree" => { "path" => "/code/.herdr/app-7efb", "state" => "kept" }
        )

        run_cli("runs-ui", input: "2\nm\ny\n\n")

        expect(out.string).to include("m to move it to mac", "Resuming its conversation on another machine is not verified")
        expect(client).to have_received(:move).with(parent["runId"], workspace: "app", to_runner: "mac", force: false)
        expect(out.string).to include("Moved to mac: /there/app-7efb.", "Kept its worktree on local, /code/.herdr/app-7efb",
          "Reopened: it starts when a slot frees.")
      end

      it "asks which runner when there are several, forces a session still working, and moves nothing without a yes" do
        working = idle.merge("moveTo" => %w[mac spare], "session" => { "live" => true, "status" => "running" })
        allow(client).to receive(:run).with(parent["runId"], workspace: "app").and_return(working)
        allow(client).to receive(:move).and_return("runner" => "spare", "from" => "local", "reopened" => "kept", "sourceWorktree" => {})

        run_cli("runs-ui", input: "2\nm\n2\nn\n\n")
        expect(client).not_to have_received(:move)
        expect(out.string).to include("m to move it to another runner", "stops it mid-turn", "Left it where it is.")

        run_cli("runs-ui", input: "2\nm\nspare\ny\n\n")
        expect(client).to have_received(:move).with(parent["runId"], workspace: "app", to_runner: "spare", force: true)
      end

      it "shows why the server refused to move it" do
        allow(client).to receive(:move).and_raise(
          PaneyardSandbox::McpClient::ToolError.new("refused", { "error" => "not_movable", "message" => "Branch has diverged there." })
        )

        run_cli("runs-ui", input: "2\nm\ny\n\n")

        expect(out.string).to include("Branch has diverged there.")
      end
    end

    it "does not offer to reopen a run that cannot be" do
      allow(client).to receive(:run).with(parent["runId"], workspace: "app").and_return(parent.merge("reopenable" => false))
      allow(client).to receive(:reopen)

      run_cli("runs-ui", input: "2\no\nq\n")

      expect(out.string).not_to include("o to reopen")
      expect(client).not_to have_received(:reopen)
    end
  end

  describe "project-ui" do
    let(:created) do
      { "name" => "lists", "repositoryPath" => "/home/me/Source/lists", "defaultBaseBranch" => "main",
        "githubUrl" => "https://github.com/Gembani/lists", "steps" => %w[create_directory git_init first_commit create_github_repository push_branch],
        "notes" => [] }
    end
    let(:set) { { "projectsDir" => "/home/me/Source", "defaultGithubOwner" => "Gembani" } }

    def invalid(*messages)
      PaneyardSandbox::McpClient::ToolError.new("create_workspace failed",
        { "error" => "workspace_invalid", "problems" => messages.map { |message| { "code" => "x", "message" => message } } })
    end

    it "asks for the projects directory first when none is set, saves it, then starts the project by name" do
      allow(client).to receive(:settings).and_return({ "projectsDir" => nil, "defaultGithubOwner" => nil },
        { "projectsDir" => File.expand_path("~/Source"), "defaultGithubOwner" => nil })
      allow(client).to receive(:create_workspace).and_return(created)

      run_cli("project-ui", input: "~/Source\nlists\n\n\n\n")

      # Here it is the plugin's own PANEYARD_PROJECTS_DIR, which the restart
      # (the next ensure_running, the .env having changed) applies.
      expect(File.read(File.join(state, ".env"))).to include("PANEYARD_PROJECTS_DIR=#{File.expand_path('~/Source')}\n")
      expect(daemon).to have_received(:ensure_running).twice
      expect(client).to have_received(:create_workspace).with(name: "lists", path: nil, owner: nil, visibility: nil)
      expect(out.string).to include("PANEYARD  /  NEW WORKSPACE", "No projects directory is set yet",
        "Saved: new projects go in #{File.expand_path('~/Source')}.", "GitHub owner (Enter for your gh account",
        "lists is ready", "https://github.com/Gembani/lists", "Done: create directory, git init")
    end

    it "cancels with q, saving nothing" do
      allow(client).to receive(:settings).and_return("projectsDir" => nil)

      run_cli("project-ui", input: "q\n")

      expect(out.string).to include("Cancelled.")
      expect(File.exist?(File.join(state, ".env"))).to be(false)
      expect(client).not_to receive(:create_workspace)
    end

    it "adds an existing directory by path, taking owner/name, visibility, and the pane's directory for ./" do
      allow(client).to receive(:settings).and_return(set)
      allow(client).to receive(:create_workspace).and_return(created.merge("steps" => %w[create_github_repository push_branch],
        "notes" => [ "1 file(s) already in /code/notes are left untracked: commit what belongs in the repository." ]))

      run_cli("project-ui", input: "./notes\n\npublic\n\n", context: { "focused_pane_cwd" => "/code" })
      expect(client).to have_received(:create_workspace).with(name: nil, path: "/code/notes", owner: nil, visibility: "public")
      expect(out.string).to include("GitHub owner (Enter for Gembani", "left untracked", "Done: create github repository, push branch")

      run_cli("project-ui", input: "someone/archive\n\n\n")
      expect(client).to have_received(:create_workspace).with(name: "archive", path: nil, owner: "someone", visibility: nil)
    end

    it "lists every problem and lets the operator try another name" do
      allow(client).to receive(:settings).and_return(set)
      calls = 0
      allow(client).to receive(:create_workspace) do
        calls += 1
        raise invalid("GitHub already has Gembani/lists, and ... Choose another name") if calls == 1

        created
      end

      run_cli("project-ui", input: "lists\n\n\nlists2\n\n\n\n")

      expect(calls).to eq(2)
      expect(out.string).to include("Nothing was done. To fix it:", "1. GitHub already has Gembani/lists", "lists is ready")
    end

    it "says what exists when a step failed part way, and stops" do
      allow(client).to receive(:settings).and_return(set)
      allow(client).to receive(:create_workspace).and_raise(PaneyardSandbox::McpClient::ToolError.new("create_workspace failed",
        { "error" => "workspace_not_created", "message" => "push refused. Nothing was removed. Call create_workspace again." }))

      run_cli("project-ui", input: "lists\n\n\n\n")

      expect(out.string).to include("push refused. Nothing was removed.")
    end

    it "changes the projects directory with d" do
      allow(client).to receive(:settings).and_return(set, set.merge("projectsDir" => "/srv/projects"))

      run_cli("project-ui", input: "d\n/srv/projects\nq\n")

      expect(File.read(File.join(state, ".env"))).to include("PANEYARD_PROJECTS_DIR=/srv/projects\n")
      expect(out.string).to include("Saved: new projects go in /srv/projects.", "Projects directory: /srv/projects")
    end

    it "hands off the first task to the new workspace, from its default branch whatever the pane is on" do
      allow(client).to receive(:settings).and_return(set)
      allow(client).to receive(:create_workspace).and_return(created)
      allow(client).to receive(:models).and_return({})
      allow(client).to receive(:queue).and_return("runId" => "run-9", "baseBranch" => "main", "queuedBehind" => 0,
        "capacity" => { "inFlight" => 1, "limit" => 4 })

      run_cli("project-ui", input: "lists\n\n\nq\nBuild the subscribe page.\n\n\n\n\n\n",
        context: { "focused_pane_cwd" => "/code/zendin-back" })

      expect(client).to have_received(:queue).with(task: "Build the subscribe page.", workspace: "lists", base_branch: "main",
        driver: nil, model: nil)
      expect(out.string).to include("Queued run-9 from main.")
    end

    it "opens the new workspace's lobby" do
      allow(client).to receive(:settings).and_return(set)
      allow(client).to receive(:create_workspace).and_return(created)
      allow(client).to receive(:models).and_return({})
      allow(client).to receive(:open_lobby).and_return("herdrWorkspace" => "w9")

      run_cli("project-ui", input: "lists\n\n\no\n\n\n")

      expect(client).to have_received(:open_lobby).with(workspace: "lists", branch: nil, driver: nil, model: nil)
      expect(herdr_calls).to eq([ %w[workspace focus w9] ])
    end
  end

  describe "lobby-ui" do
    let(:workspace) { { "id" => 3, "name" => "app", "repositoryPath" => "/code/app", "defaultBaseBranch" => "main", "lobby" => nil } }

    before do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/app", "main" ])
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:models).and_return({})
      allow(client).to receive(:open_lobby).and_return("state" => "opened", "branch" => "main", "herdrWorkspace" => "w7")
    end

    it "opens the repository's lobby on the branch its checkout is on, and goes to it" do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/app", "feature/x" ])

      run_cli("lobby-ui", input: "\n\n\n\n", context: { "focused_pane_cwd" => "/code/app/lib" })

      expect(PaneyardPlugin::WorkspaceMatch).to have_received(:repository_of).with("/code/app").at_least(:once)
      expect(client).to have_received(:open_lobby).with(workspace: "app", branch: nil, driver: nil, model: nil)
      expect(herdr_calls).to eq([ %w[workspace focus w7] ])
      expect(out.string).to include("PANEYARD  /  LOBBY", "Branch, or #number for a pull request (Enter to stay on feature/x; q cancels)")
    end

    it "spins with the seconds elapsed while the lobby opens, on a terminal" do
      allow(out).to receive(:tty?).and_return(true)
      allow(client).to receive(:open_lobby) do
        sleep 0.3
        { "state" => "opened", "branch" => "main", "herdrWorkspace" => "w7" }
      end

      run_cli("lobby-ui", input: "\n\n\n\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(out.string).to match(/\r\e\[K\e\[36m⠋\e\[0m Opening the lobby… \e\[2m0s/)
      expect(out.string).to include("\r\e[KOpening the lobby…\n")
      expect(herdr_calls).to eq([ %w[workspace focus w7] ])
    end

    it "opens it on a pull request's head branch, which gh looks up in the repository" do
      run_cli("lobby-ui", input: "\n#79\ncodex\n\n", context: { "focused_pane_cwd" => "/code/app" }) do |cli|
        allow(cli).to receive(:run_command)
          .with("gh", "pr", "view", "79", "--json", "headRefName,isCrossRepository", chdir: "/code/app")
          .and_return(success: true, output: %({"headRefName":"fix/flaky","isCrossRepository":false}), error: "")
      end

      expect(out.string).to include("Pull request #79 is fix/flaky.")
      expect(client).to have_received(:open_lobby).with(workspace: "app", branch: "fix/flaky", driver: "codex", model: nil)
    end

    it "asks again when gh cannot say, or the pull request is from a fork" do
      run_cli("lobby-ui", input: "\n#5\n#6\nq\n", context: { "focused_pane_cwd" => "/code/app" }) do |cli|
        allow(cli).to receive(:run_command).with("gh", "pr", "view", "5", any_args)
          .and_return(success: false, output: "", error: "no pull requests found\n")
        allow(cli).to receive(:run_command).with("gh", "pr", "view", "6", any_args)
          .and_return(success: true, output: %({"headRefName":"main","isCrossRepository":true}), error: "")
      end

      expect(out.string).to include("Could not look up pull request #5 with gh: no pull requests found",
        "Pull request #6 is from a fork", "Cancelled.")
      expect(client).not_to have_received(:open_lobby)
    end

    it "goes to the lobby already open instead of asking for a branch" do
      workspace["lobby"] = { "branch" => "release", "herdrWorkspace" => "w4", "driver" => "claude", "model" => "opus", "live" => true }

      run_cli("lobby-ui", input: "\n\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(out.string).to include("lobby open on release (claude)", "Its lobby is open on release (claude, opus).")
      expect(herdr_calls).to eq([ %w[workspace focus w4] ])
      expect(client).not_to have_received(:open_lobby)
    end

    it "lists every workspace, and opens the one picked by number from a pane in none of them" do
      other = { "id" => 4, "name" => "site", "repositoryPath" => "/code/site", "defaultBaseBranch" => "main", "lobby" => nil }
      allow(client).to receive(:workspaces).and_return([ workspace, other ])
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).with("/tmp/elsewhere").and_return([ nil, nil ])

      run_cli("lobby-ui", input: "\n2\n\n\n\n", context: { "focused_pane_cwd" => "/tmp/elsewhere" })

      expect(out.string).to match(/1  app\s+on main/)
      expect(out.string).to match(/2  site\s+on main/)
      expect(out.string).to include("Workspace number, q cancels")
      expect(client).to have_received(:open_lobby).with(workspace: "site", branch: nil, driver: nil, model: nil)
    end

    it "shows why the server would not open it, and waits for a key" do
      allow(client).to receive(:open_lobby).and_raise(
        PaneyardSandbox::McpClient::ToolError.new("open_lobby failed", { "error" => "lobby_failed", "message" => "/code/app has uncommitted changes" })
      )

      run_cli("lobby-ui", input: "\nrelease\n\n\n\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(out.string).to include("/code/app has uncommitted changes")
      expect(herdr_calls).to be_empty
    end
  end

  describe "runs-ui with a lobby open" do
    let(:workspace) do
      { "id" => 3, "name" => "app", "repositoryPath" => "/code/app", "defaultBaseBranch" => "main",
        "lobby" => { "branch" => "release", "herdrWorkspace" => "w4", "driver" => "claude", "live" => true } }
    end

    it "lists it above the jobs, by letter, and goes to it" do
      allow(client).to receive(:runs).and_return([ [ workspace, { "runs" => [] } ] ])

      run_cli("runs-ui", input: "a\n")

      expect(out.string).to match(/a  lobby  app\s+claude\s+release/)
      expect(herdr_calls).to eq([ %w[workspace focus w4] ])
    end
  end

  describe "setup-ui" do
    let(:url) { "http://127.0.0.1:7999/mcp/admin" }

    it "asks before configuring every detected client" do
      commands = []
      run_cli("setup-ui", input: "\ny\n\n") do |cli|
        allow(cli).to receive(:executable?).with("claude").and_return(true)
        allow(cli).to receive(:executable?).with("codex").and_return(true)
        allow(cli).to receive(:run_command) do |*argv|
          commands << argv
          if argv.take(4) == [ "codex", "mcp", "get", "paneyard" ]
            { success: false, output: "", error: "not found" }
          elsif argv.take(4) == [ "claude", "mcp", "get", "paneyard" ]
            { success: false, output: "", error: "not found" }
          else
            { success: true, output: "", error: "" }
          end
        end
      end

      expect(commands).to include(
        [ "claude", "mcp", "add", "--transport", "http", "-s", "user", "paneyard", url ],
        [ "codex", "mcp", "add", "paneyard", "--url", url ]
      )
      expect(out.string).to include("✓ Claude Code detected", "✓ Codex detected",
        "✓ Paneyard MCP configured for Claude Code", "✓ Paneyard MCP configured for Codex")
    end

    it "asks for the projects directory first, saving one the operator types to the plugin's .env" do
      run_cli("setup-ui", input: "/srv/src\nn\n\n") do |cli|
        allow(cli).to receive(:executable?).and_return(true)
      end

      expect(out.string).to include("Projects directory (Enter for ~/Source)", "Saved /srv/src")
      expect(PaneyardPlugin::EnvFile.load(File.join(state, ".env")).first).to include("PANEYARD_PROJECTS_DIR" => "/srv/src")

      run_cli("setup-ui", input: "\nn\n\n") do |cli|
        allow(cli).to receive(:executable?).and_return(true)
      end
      expect(out.string).to include("Projects directory (Enter for /srv/src)", "Kept /srv/src.")
    end

    it "shows what it would change, and changes nothing when the operator declines" do
      commands = []
      run_cli("setup-ui", input: "\nn\n\n") do |cli|
        allow(cli).to receive(:executable?).and_return(true)
        allow(cli).to receive(:run_command) do |*argv|
          commands << argv
          { success: false, output: "", error: "not found" }
        end
      end

      expect(commands.map { |argv| argv[1, 2] }.uniq).to eq([ %w[mcp get] ])
      expect(out.string).to include("Claude Code detected: will add \"paneyard\" (user scope) → #{url}")
      expect(out.string).to include("No configuration changed.", "Manual setup:", "claude mcp add", "codex mcp add",
        "skills/paneyard ~/.claude/skills/paneyard")
    end

    it "recognizes current entries and does not add duplicates" do
      run_cli("setup-ui", input: "\n\n\n") do |cli|
        allow(cli).to receive(:executable?).and_return(true)
        allow(cli).to receive(:run_command) do |*argv|
          case argv.first
          when "claude"
            { success: true, output: "Scope: User config\nType: http\nURL: #{url}\n", error: "" }
          when "codex"
            { success: true, output: JSON.generate("transport" => { "url" => url }), error: "" }
          end
        end
      end

      expect(out.string).to include("already configured for Claude Code", "already configured for Codex")
      expect(out.string).not_to include("MCP configured for")
    end

    it "continues when one client fails" do
      run_cli("setup-ui", input: "\n\n\n") do |cli|
        allow(cli).to receive(:executable?).and_return(true)
        allow(cli).to receive(:run_command) do |*argv|
          if argv[1..3] == [ "mcp", "get", "paneyard" ]
            { success: false, output: "", error: "not found" }
          elsif argv.first == "claude"
            { success: false, output: "", error: "permission denied\n" }
          else
            { success: true, output: "", error: "" }
          end
        end
      end

      expect(out.string).to include("Could not configure Claude Code: permission denied",
        "Paneyard MCP configured for Codex")
    end

    it "updates a stale entry and restores it if adding the new URL fails" do
      old_url = "http://127.0.0.1:7001/mcp/admin"
      commands = []
      run_cli("setup-ui", input: "\n\n\n") do |cli|
        allow(cli).to receive(:executable?).with("claude").and_return(true)
        allow(cli).to receive(:executable?).with("codex").and_return(false)
        allow(cli).to receive(:run_command) do |*argv|
          commands << argv
          case argv
          when [ "claude", "mcp", "get", "paneyard" ]
            { success: true, output: "Scope: User config\nURL: #{old_url}\n", error: "" }
          when [ "claude", "mcp", "add", "--transport", "http", "-s", "user", "paneyard", url ]
            { success: false, output: "", error: "write failed" }
          else
            { success: true, output: "", error: "" }
          end
        end
      end

      expect(commands).to include(
        [ "claude", "mcp", "remove", "-s", "user", "paneyard" ],
        [ "claude", "mcp", "add", "--transport", "http", "-s", "user", "paneyard", old_url ]
      )
      expect(out.string).to include("Could not configure Claude Code: write failed (restored its previous entry).")
    end

    it "reports no clients without treating that as an error" do
      status = run_cli("setup-ui", input: "\n\n") do |cli|
        allow(cli).to receive(:executable?).and_return(false)
      end

      expect(status).to eq(0)
      expect(out.string).to include("No supported agent CLIs", "Manual setup:")
    end
  end

  # `paneyard setup`: the same as the popup, from a shell with no herdr.
  # The claude and codex CLIs are stubbed (run_command): never the real ones.
  describe "setup" do
    let(:url) { "http://127.0.0.1:7999/mcp/admin" }
    let(:commands) { [] }

    def setup(*args, entries: {}, input: "", fail_add: [])
      run_cli_argv([ "setup", *args ], input:) do |cli|
        allow(cli).to receive(:executable?).and_return(true)
        allow(cli).to receive(:run_command) do |*argv|
          commands << argv
          existing = entries[argv.first]
          if argv[1, 2] == %w[mcp get]
            next { success: false, output: "", error: "No MCP server named paneyard" } unless existing
            next { success: true, output: JSON.generate("transport" => { "url" => existing }), error: "" } if argv.first == "codex"

            { success: true, output: "paneyard:\n  Scope: User config (available in all your projects)\n  Type: http\n  URL: #{existing}\n", error: "" }
          elsif argv[1, 2] == %w[mcp add] && fail_add.include?(argv.first)
            { success: false, output: "", error: "write failed" }
          else
            { success: true, output: "", error: "" }
          end
        end
      end
    end

    def run_cli_argv(argv, input: "")
      env = { "HERDR_PLUGIN_STATE_DIR" => state, "HERDR_PLUGIN_CONFIG_DIR" => state, "PATH" => ENV["PATH"] }
      cli = described_class.new(env:, out:, input: StringIO.new(input))
      allow(cli).to receive(:herdr)
      yield cli
      cli.call(argv)
    end

    def changes = commands.reject { |argv| argv[1, 2] == %w[mcp get] }

    it "with --yes, registers /mcp/admin at user scope with both CLIs without asking" do
      expect(setup("--yes")).to eq(0)

      expect(changes).to eq([
        [ "claude", "mcp", "add", "--transport", "http", "-s", "user", "paneyard", url ],
        [ "codex", "mcp", "add", "paneyard", "--url", url ]
      ])
      expect(out.string).not_to include("[Y/n]", "Projects directory")
      expect(out.string).to include("will add \"paneyard\"", "Paneyard MCP configured for Claude Code", "Paneyard MCP configured for Codex")
    end

    it "recognises up-to-date entries and changes nothing" do
      expect(setup("--yes", entries: { "claude" => url, "codex" => url })).to eq(0)

      expect(changes).to be_empty
      expect(out.string).to include("already configured for Claude Code", "already configured for Codex", "Nothing to change.")
    end

    it "updates a stale URL, saying from what to what" do
      old = "http://127.0.0.1:7001/mcp/admin"
      expect(setup("--yes", entries: { "claude" => old, "codex" => old })).to eq(0)

      expect(changes).to eq([
        %w[claude mcp remove -s user paneyard], [ "claude", "mcp", "add", "--transport", "http", "-s", "user", "paneyard", url ],
        %w[codex mcp remove paneyard], [ "codex", "mcp", "add", "paneyard", "--url", url ]
      ])
      expect(out.string).to include("will update \"paneyard\" from #{old} → #{url}")
    end

    it "asks without --yes, and a refusal changes nothing" do
      expect(setup(input: "\nn\n")).to eq(0)

      expect(changes).to be_empty
      expect(out.string).to include("Projects directory", "Configure Paneyard MCP integrations? [Y/n]", "No configuration changed.")
    end

    it "exits non-zero when a client could not be configured" do
      expect(setup("--yes", fail_add: [ "codex" ])).to eq(1)
      expect(out.string).to include("Paneyard MCP configured for Claude Code", "Could not configure Codex: write failed")
    end

    it "refuses an unknown option" do
      expect(setup("--force")).to eq(1)
      expect(commands).to be_empty
    end
  end

  # `paneyard service install|uninstall`, with a throwaway HOME: systemctl and
  # launchctl are stubbed (run_command), so nothing is installed or enabled.
  describe "service" do
    let(:home) { Dir.mktmpdir("paneyard-service-home") }
    let(:commands) { [] }

    after { FileUtils.rm_rf(home) }

    def service(action, platform:, succeed: true)
      env = { "HERDR_PLUGIN_STATE_DIR" => state, "HERDR_PLUGIN_CONFIG_DIR" => state, "HOME" => home, "PATH" => "/opt/tools/bin:/usr/bin" }
      cli = described_class.new(env:, out:)
      allow(cli).to receive(:herdr)
      allow(PaneyardPlugin::ServiceUnit).to receive(:new).and_wrap_original { |original, **options| original.call(**options, platform:) }
      allow(cli).to receive(:run_command) do |*argv|
        commands << argv
        { success: succeed, output: "", error: succeed ? "" : "Failed to connect to bus" }
      end
      allow(daemon).to receive(:stop).and_return(true)
      cli.call([ "service", action ])
    end

    it "writes and enables a systemd user unit that runs `paneyard start`, and removes it again" do
      unit = File.join(home, ".config/systemd/user/paneyard.service")
      expect(service("install", platform: "x86_64-linux")).to eq(0)

      content = File.read(unit)
      paneyard = File.join(PaneyardPlugin::APP_ROOT, "bin", "paneyard")
      expect(content).to include("ExecStart=\"#{paneyard}\" start", "ExecStop=\"#{paneyard}\" stop", "Type=oneshot",
        "RemainAfterExit=yes", "KillMode=process", "Environment=\"PATH=/opt/tools/bin:/usr/bin\"", "WantedBy=default.target")
      expect(commands).to eq([ %w[systemctl --user daemon-reload], %w[systemctl --user enable --now paneyard.service] ])

      commands.clear
      expect(service("uninstall", platform: "x86_64-linux")).to eq(0)
      expect(File.exist?(unit)).to be(false)
      expect(commands).to eq([ %w[systemctl --user disable --now paneyard.service], %w[systemctl --user daemon-reload] ])
      expect(daemon).to have_received(:stop)
    end

    it "writes and bootstraps a launchd agent on macOS" do
      plist = File.join(home, "Library/LaunchAgents/dev.paneyard.plist")
      expect(service("install", platform: "arm64-darwin24")).to eq(0)

      content = File.read(plist)
      expect(content).to include("<string>#{File.join(PaneyardPlugin::APP_ROOT, 'bin', 'paneyard')}</string>", "<string>start</string>",
        "<key>RunAtLoad</key><true/>", "<key>AbandonProcessGroup</key><true/>", "<key>PATH</key><string>/opt/tools/bin:/usr/bin</string>")
      expect(commands).to eq([ [ "launchctl", "bootstrap", "gui/#{Process.uid}", plist ] ])
      if system("plutil", "-help", out: File::NULL, err: File::NULL)
        expect(system("plutil", "-lint", plist, out: File::NULL)).to be(true)
      end
    end

    it "fails, saying why, when the unit cannot be enabled" do
      expect(service("install", platform: "x86_64-linux", succeed: false)).to eq(1)
    end

    it "says so when there is nothing to uninstall" do
      expect(service("uninstall", platform: "x86_64-linux")).to eq(0)
      expect(out.string).to include("No login service is installed")
      expect(commands).to be_empty
    end
  end

  it "shows the MCP URL as a notification, for an action whose output nobody sees" do
    run_cli("mcp-url")

    expect(out.string).to eq("http://127.0.0.1:7999/mcp/admin\n")
    expect(herdr_calls).to eq([ [ "notification", "show", "Paneyard MCP", "--body", "http://127.0.0.1:7999/mcp/admin" ] ])
  end

  describe "layout-ui" do
    let(:default_layout) { "tabs:\n  - panes:\n      - agent\n" }
    let(:workspace) do
      {
        "id" => 3, "name" => "app", "repositoryPath" => "/code/app", "defaultBaseBranch" => "main",
        "layoutYaml" => nil, "defaultLayoutYaml" => default_layout
      }
    end

    it "builds, previews and saves the matching workspace's layout from one of its worktrees" do
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:update_layout).and_return("usingDefault" => false)
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of)
        .with("/herdr/worktrees/app/fix").and_return([ "/code/app", "paneyard/fix" ])

      run_cli("layout-ui", input: "a\nshell\n\n1\nright\n\ns\n\n",
        context: { "focused_pane_cwd" => "/herdr/worktrees/app/fix" })

      expect(client).to have_received(:update_layout).with(workspace: "app", layout: include("name: shell"))
      expect(out.string).to include("app layout", "1.1 └─ agent [root]", "1.2 └─ shell [right of agent]", "Saved the layout.")
    end

    it "resets to the default when the edited file matches the default" do
      allow(client).to receive(:workspaces).and_return([ workspace.merge("layoutYaml" => "tabs:\n  - panes: [agent]\n") ])
      allow(client).to receive(:update_layout).with(workspace: "app", layout: "").and_return("usingDefault" => true)
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/app", "main" ])

      run_cli("layout-ui", input: "r\ns\n\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(out.string).to include("Reset to the default layout.")
    end

    it "refuses `agent` or a taken name for another pane as soon as it is typed" do
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:update_layout).and_return("usingDefault" => false)
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/app", "main" ])

      run_cli("layout-ui", input: "t\nhook\nagent\nt\nhook\ndiff\nhunk diff --watch\na\n2\ndiff\ns\n\n",
        context: { "focused_pane_cwd" => "/code/app" })

      expect(out.string).to include("`agent` is the agent's own pane", "There is already a pane named diff.")
      expect(client).to have_received(:update_layout).with(workspace: "app", layout: include("name: diff", "command: hunk diff --watch"))
    end

    it "rejects edited YAML whose tabs or panes the builder could not work on" do
      allow(client).to receive(:workspaces).and_return([ workspace ])
      allow(client).to receive(:update_layout)
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/app", "main" ])
      editor = File.join(state, "editor")
      File.write(editor, "#!/bin/sh\nprintf 'tabs:\\n- just-a-string\\n' > \"$1\"\n")
      File.chmod(0o755, editor)

      status = run_cli("layout-ui", input: "y\na\nshell\n\n1\n\n\nq\n", context: { "focused_pane_cwd" => "/code/app" }) do |cli|
        cli.instance_variable_get(:@env)["VISUAL"] = editor
      end

      expect(status).to eq(0)
      expect(out.string).to include("YAML was not applied: tab 1 must be a mapping", "1.2 └─ shell [right of agent]")
    end

    it "keeps an unexpected error on screen instead of vanishing" do
      allow(client).to receive(:workspaces).and_raise(NoMethodError, "undefined method 'fetch'")

      status = run_cli("layout-ui", input: "\n", context: { "focused_pane_cwd" => "/code/app" })

      expect(status).to eq(1)
      expect(out.string).to include("unexpected error: NoMethodError", "Press Enter to close.")
    end

    it "explains when the pane is not registered" do
      allow(client).to receive(:workspaces).and_return([])
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/code/other", "main" ])

      run_cli("layout-ui", input: "\n", context: { "focused_pane_cwd" => "/code/other" })

      expect(out.string).to include("not inside a registered Paneyard workspace")
    end
  end

  it "tells the operator when Paneyard had to move to another port" do
    allow(daemon).to receive(:ensure_running).and_return(PaneyardPlugin::Daemon::Result.new(
      outcome: :started, pid: 1, port: 7999, url: "http://127.0.0.1:7999", previous_port: 7001
    ))

    run_cli("start")

    expect(herdr_calls.first).to include("Paneyard moved to port 7999")
  end
  describe "with PANEYARD_REMOTE_URL" do
    let(:remote_client) { instance_double(PaneyardPlugin::Client) }
    let(:workspace) do
      { "id" => 3, "name" => "app", "repositoryPath" => "/Users/me/app", "defaultBaseBranch" => "main",
        "lobby" => { "branch" => "main", "herdrWorkspace" => "w4", "driver" => "claude", "live" => true } }
    end

    before do
      File.write(File.join(state, ".env"), "PANEYARD_REMOTE_URL=http://server.example:7263\nPANEYARD_REMOTE_PATHS=/Users/me=/home/me\n")
      allow_any_instance_of(PaneyardPlugin::Remote).to receive(:up?).and_return(true)
      allow(PaneyardPlugin::Client).to receive(:new)
        .with("http://server.example:7263", paths: an_instance_of(PaneyardPlugin::Remote)).and_return(remote_client)
    end

    it "starts no daemon of its own" do
      expect(daemon).not_to receive(:ensure_running)

      expect(run_cli("startup")).to eq(0)
      expect(out.string).to include("Paneyard runs on server.example")
    end

    it "refuses to restart, which has to happen on the server" do
      expect(daemon).not_to receive(:restart)

      expect { expect(run_cli("restart")).to eq(1) }.to output(/restart it there/).to_stderr
    end

    it "prints the remote URL" do
      run_cli("mcp-url")

      expect(out.string).to include("http://server.example:7263/mcp/admin")
    end

    it "defaults to this machine's runner, the one named after its host" do
      allow(Socket).to receive(:gethostname).and_return("laptop.local")
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/Users/me/app", "main" ])
      runners = [ { "name" => "local", "kind" => "local" }, { "name" => "desktop", "kind" => "remote" }, { "name" => "laptop", "kind" => "remote" } ]
      allow(remote_client).to receive_messages(workspaces: [ workspace.merge("runners" => runners) ], models: {})
      allow(remote_client).to receive(:queue).and_return("runId" => "run-1", "runner" => "laptop", "baseBranch" => "main", "capacity" => {})

      run_cli("queue-ui", input: "Task\n\n\n\n\n\n", context: { "focused_pane_cwd" => "/Users/me/app" })

      expect(out.string).to include("laptop  (this machine)", "Runner (Enter for laptop")
      expect(out.string).not_to include("push your commits there first")
      expect(remote_client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: nil, model: nil, runner: "laptop")
    end

    it "queues through the remote Paneyard, saying the branch has to be there" do
      allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/Users/me/app", "main" ])
      allow(remote_client).to receive_messages(workspaces: [ workspace ], models: {})
      allow(remote_client).to receive(:queue).and_return("runId" => "run-1", "baseBranch" => "main", "capacity" => {})

      run_cli("queue-ui", input: "Task\n\n\n\n\n", context: { "focused_pane_cwd" => "/Users/me/app" })

      expect(remote_client).to have_received(:queue).with(task: "Task", workspace: "app", base_branch: "main", driver: nil, model: nil)
      expect(out.string).to include("Runs on server.example, from its own copy of the branch")
    end

    it "closes with a notification naming the server's herdr workspace instead of focusing one here" do
      allow(remote_client).to receive(:runs).and_return([ [ workspace, { "runs" => [] } ] ])

      run_cli("runs-ui", input: "a\n")

      expect(herdr_calls.map(&:first)).to eq([ "notification" ])
      expect(herdr_calls.first).to include("The app lobby is open on server.example")
      expect(herdr_calls.first.last).to include("workspace w4")
    end

    it "does not match this herdr's workspace against the server's jobs" do
      allow(remote_client).to receive(:runs).and_return([ [ workspace, { "runs" => [ { "runId" => "run-9", "session" => { "herdrWorkspace" => "w5" } } ] } ] ])
      allow(remote_client).to receive(:close)

      run_cli("close-ui", input: "q\n", context: { "workspace_id" => "w5" })

      expect(remote_client).not_to have_received(:close)
      expect(out.string).to include("can't be told from here")
    end

    it "says so when the server does not answer" do
      allow_any_instance_of(PaneyardPlugin::Remote).to receive(:up?).and_return(false)

      run_cli("runs-ui", input: "\n")

      expect(out.string).to include("Paneyard on server.example is not answering")
    end

    it "starts no runner either unless PANEYARD_RUNNER_URL says this machine hosts jobs" do
      allow(remote_client).to receive(:runs).and_return([ [ workspace, { "runs" => [] } ] ])
      expect(PaneyardPlugin::Daemon).not_to receive(:new).with(hash_including(role: "runner"))

      run_cli("runs-ui", input: "\n")
    end

    describe "and PANEYARD_RUNNER_URL" do
      let(:runner_daemon) do
        instance_double(PaneyardPlugin::Daemon, status: nil, stop: false,
          ensure_running: PaneyardPlugin::Daemon::Result.new(outcome: :started, pid: 42, port: 7264, url: "http://127.0.0.1:7264"))
      end
      let(:checkout) { File.join(state, "checkout").tap { |path| FileUtils.mkdir_p(File.join(path, ".git")) } }

      before do
        File.write(File.join(state, ".env"), "PANEYARD_REMOTE_URL=http://server.example:7263\n" \
          "PANEYARD_RUNNER_URL=https://laptop.example.ts.net:7264/\nPANEYARD_RUNNER_NAME=laptop\n")
        allow(PaneyardPlugin::Daemon).to receive(:new).with(hash_including(role: "runner")).and_return(runner_daemon)
        allow(remote_client).to receive(:workspaces).and_return([
          workspace.merge("repositoryPath" => checkout), workspace.merge("name" => "elsewhere", "repositoryPath" => "/nowhere/here")
        ])
        allow(remote_client).to receive(:register_runner).and_return("problems" => [])
        allow(remote_client).to receive(:runs).and_return([ [ workspace, { "runs" => [] } ] ])
      end

      it "starts this machine's runner and registers it with its checkouts here, once per runner start" do
        run_cli("startup")

        expect(runner_daemon).to have_received(:ensure_running)
        expect(remote_client).to have_received(:register_runner).with(name: "laptop", url: "https://laptop.example.ts.net:7264",
          orchestrator_url: "http://server.example:7263", projects_dir: File.expand_path("~/Source"),
          checkouts: [ { "workspace" => "app", "path" => checkout } ])
        expect(out.string).to include("this machine's runner laptop is up at https://laptop.example.ts.net:7264")

        allow(runner_daemon).to receive_messages(ensure_running: PaneyardPlugin::Daemon::Result.new(outcome: :running, pid: 42,
          port: 7264, url: "http://127.0.0.1:7264"))
        run_cli("runs-ui", input: "\n")
        expect(remote_client).to have_received(:register_runner).once
      end

      it "registers a repository only this machine has on its own runner, with its path here" do
        allow(PaneyardPlugin::WorkspaceMatch).to receive(:repository_of).and_return([ "/opt/only-here", "main" ])
        allow(remote_client).to receive(:register).and_return("name" => "only-here", "repositoryPath" => nil, "defaultBaseBranch" => "main")
        allow(remote_client).to receive(:models).and_return({})
        allow(remote_client).to receive(:queue).and_return("runId" => "run-3", "queuedBehind" => 0, "capacity" => {})

        run_cli("queue-ui", input: "Task\n\n\n\n\n", context: { "focused_pane_cwd" => "/opt/only-here" })

        expect(remote_client).to have_received(:register).with(path: "/opt/only-here", runner: "laptop")
        expect(out.string).to include("Registered only-here (/opt/only-here)")
      end

      it "goes on with the action, warning, when the runner cannot start" do
        allow(runner_daemon).to receive(:ensure_running).and_raise(PaneyardPlugin::Error, "port 7264 is in use")

        expect { run_cli("runs-ui", input: "\n") }.to output(/this machine's runner: port 7264 is in use/).to_stderr
        expect(remote_client).to have_received(:runs).at_least(:once)
      end

      it "restarts the runner here, and re-registers it, rather than refusing" do
        allow(runner_daemon).to receive(:restart).and_return(PaneyardPlugin::Daemon::Result.new(outcome: :restarted, pid: 43,
          port: 7264, url: "http://127.0.0.1:7264"))

        expect(run_cli("restart")).to eq(0)
        expect(out.string).to include("This machine's runner restarted", "restart that there")
        expect(remote_client).to have_received(:register_runner)
      end
    end
  end
end
