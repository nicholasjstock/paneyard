require "json"
require "net/http"
require "open3"
require_relative "instance"
require_relative "mcp_client"

module PaneyardSandbox
  # `bin/sandbox verify`: a run's whole lifecycle against a running sandbox
  # instance, from outside it, the way the operator and a session reach the
  # real one -- /mcp/admin to queue and inspect, the fake agent reporting
  # through /mcp/run, /mcp/admin closing the session, and Solid Queue's real recurring
  # schedule to notice a crash. Each scenario is one fake-agent directive.
  class Verify
    class Failure < StandardError; end

    Scenario = Struct.new(:name, :directive, :run_id, keyword_init: true)

    ADMIN_TOOLS = %w[queue_run list_runs get_run list_workspaces close_session cancel_run register_runner register_workspace move_run
                     take_over_session send_session_message update_workspace].freeze

    # remote_runner: the name of a runner-only process the instance started
    # and registered (Instance#register_remote_runner!), to run a session on
    # as well.
    def initialize(instance, workspace:, workspace_id:, out: $stdout, timeout: 90, remote_runner: nil)
      @instance = instance
      @remote_runner = remote_runner
      @workspace = workspace
      @workspace_id = workspace_id
      @out = out
      @timeout = timeout
      @admin = McpClient.new("#{instance.url}/mcp/admin")
      @failures = []
    end

    def call
      step("the health endpoint answers") { expect(get("/up").code == "200", "GET /up returned #{get('/up').code}") }
      step("/mcp/admin lists its tools") do
        missing = ADMIN_TOOLS - @admin.tool_names
        expect(missing.empty?, "missing #{missing.join(', ')}")
      end

      done = queue("done: report, close, worktree reclaimed", "done")
      dirty = queue("dirty: close keeps a worktree with uncommitted work", "dirty")
      crash = queue("crash: reconcile fails a run whose CLI died", "crash")

      step(done.name) { verify_done(done) }
      step(dirty.name) { verify_dirty(dirty) }
      step(crash.name) { verify_crash(crash) }
      finalized = queue("job_finished: metadata-bearing merge-and-end, acknowledgment, deferred close", "done")
      step(finalized.name) { verify_finalization(finalized) }
      pushed = queue("job_finished: explicit push-and-end without a merge", "done")
      step(pushed.name) { verify_finalization(pushed, pushed: true) }
      step("process backend: no herdr, reports, cost, permission prompt, survives a restart, taken over, closed") do
        verify_process_backend
      end
      step("two repositories: one job, a worktree of each in its job directory, reports from there, closed and reclaimed") do
        verify_two_repositories
      end
      %w[cancel_run close_session].each do |tool|
        step("command session: #{tool} on a running command kills its whole process group") { verify_command_stop(tool) }
      end
      if @remote_runner
        step("remote runner: launched there, reports here over HTTP, closed, worktree reclaimed there") { verify_remote }
        moving = queue("move_run: a dirty run moved to the remote runner, reopened there, both worktrees kept", "dirty")
        step(moving.name) { verify_move(moving) }
        step("checkout on demand: a workspace registered on the remote runner only, cloned here when a run launches") do
          verify_checkout_on_demand
        end
      end

      @out.puts(@failures.empty? ? "sandbox verify: all green" : "sandbox verify: #{@failures.size} failed")
      @failures.empty?
    end

    private

    def queue(name, directive)
      result = @admin.call_tool(
        "queue_run", task: "Sandbox verify (#{name}) [fake-agent: #{directive}]", workspace: @workspace
      )
      Scenario.new(name:, directive:, run_id: result.fetch("runId"))
    end

    def verify_done(scenario)
      run = wait_for_run(scenario) { |detail| detail["checkpoints"]&.any? }
      expect(run["status"] == "awaiting_review", "status #{run['status']} after reporting")
      expect(run["checkpoints"].last["outcome"] == "done", "checkpoint #{run['checkpoints'].last}")
      expect(File.directory?(run["worktree"]), "worktree #{run['worktree']} missing while live")

      close(scenario)
      run = wait_for_run(scenario) { |detail| detail["status"] == "completed" }
      expect(run.dig("session", "live") == false, "session still live after Close session")
      expect(!File.directory?(run["worktree"]), "clean worktree #{run['worktree']} was not reclaimed")
    end

    # A run on the remote runner (bin/runner with its own fake herdr): it is
    # launched over the runner's HTTP endpoint, its fake agent reports to this
    # instance's /mcp/run over real HTTP with the URL the runner registered,
    # and Close session has the janitor remove the worktree over there.
    def verify_remote
      output, ok = @instance.run("bin/rails", "sandbox:queue_on_runner", "WORKSPACE=#{@workspace}", "RUNNER=#{@remote_runner}",
        "TASK=Sandbox verify (remote runner) [fake-agent: done]")
      expect(ok, "could not queue on #{@remote_runner}: #{output.lines.last(5).join}")
      scenario = Scenario.new(name: "remote", directive: "done", run_id: output.lines.last.strip)

      run = wait_for_run(scenario) { |detail| detail["checkpoints"]&.any? }
      remote_root = File.realpath(@instance.remote_root)
      expect(run["status"] == "awaiting_review", "status #{run['status']} after reporting")
      expect(run["checkpoints"].last["summary"].to_s.include?(remote_root), "reported from #{run['checkpoints'].last['summary']}")
      expect(File.realpath(run["worktree"]).start_with?("#{remote_root}/"), "worktree #{run['worktree']} is not the remote runner's")

      close(scenario)
      run = wait_for_run(scenario) { |detail| detail["status"] == "completed" }
      expect(run.dig("session", "live") == false, "session still live after Close session")
      expect(!File.directory?(run["worktree"]), "clean worktree #{run['worktree']} was not reclaimed on the remote runner")
    end

    # A run with uncommitted work, launched here and moved to the remote
    # runner: its session is closed, the work carried over through this
    # instance, and the run reopened over there, where its fresh session
    # reports again. The worktree it left here is kept (it is dirty), and so
    # is the new one once closed.
    def verify_move(scenario)
      here = wait_for_run(scenario) { |detail| detail["checkpoints"]&.any? }.fetch("worktree")
      moved = @admin.call_tool("move_run", runId: scenario.run_id, workspace: @workspace, toRunner: @remote_runner)
      @out.puts("    move_run: #{moved['from']} -> #{moved['runner']}; left #{moved.dig('sourceWorktree', 'state')}; reopened #{moved['reopened'].inspect}")
      remote_root = File.realpath(@instance.remote_root)
      expect(moved["runner"] == @remote_runner && moved["reopened"] == "kept", "move_run answered #{JSON.generate(moved)[0, 400]}")
      expect(File.realpath(moved["worktree"]).start_with?("#{remote_root}/"), "moved worktree #{moved['worktree']} is not the remote runner's")
      expect(File.exist?(File.join(moved["worktree"], "FAKE_AGENT_CHANGES.md")), "the uncommitted file did not move")
      expect(moved.dig("sourceWorktree", "state") == "kept" && File.exist?(File.join(here, "FAKE_AGENT_CHANGES.md")),
        "the dirty worktree here was not kept: #{moved['sourceWorktree']}")

      run = wait_for_run(scenario, timeout: @timeout + 30) { |detail| detail["checkpoints"].to_a.size >= 2 }
      expect(run["runner"] == @remote_runner, "runner #{run['runner']} after the move")
      expect(run["checkpoints"].last["summary"].to_s.include?(remote_root), "reported from #{run['checkpoints'].last['summary']}")
      expect(Array(run["moves"]).size == 1, "moves #{run['moves']}")

      close(scenario)
      run = wait_for_run(scenario) { |detail| detail["status"] == "completed" }
      expect(File.exist?(File.join(run["worktree"], "FAKE_AGENT_CHANGES.md")), "dirty moved worktree #{run['worktree']} was removed")
    end

    def verify_finalization(scenario, pushed: false)
      run = wait_for_run(scenario) { |detail| detail["checkpoints"]&.any? }
      output, ok = @instance.run("bin/rails", "runner",
        "run = Run.find_by!(run_id: #{scenario.run_id.inspect}); puts JSON.generate(repository: run.source_root, config: run.live_session.mcp_config_path)")
      expect(ok, "could not inspect sandbox session")
      paths = JSON.parse(output.lines.last)
      repository = paths.fetch("repository")
      worktree = run.fetch("worktree")
      # These are the sandbox's own disposable repositories, never operator paths.
      [ repository, worktree ].each do |path|
        expect(File.realpath(path).start_with?(File.realpath(@instance.root) + "/"), "path outside sandbox: #{path}")
      end
      file = pushed ? "pushed-finalized.txt" : "finalized.txt"
      File.write(File.join(worktree, file), "sandbox explicit finalization verification\n")
      git(worktree, "add", file)
      git(worktree, "-c", "user.name=Sandbox", "-c", "user.email=sandbox@example.test", "commit", "-qm", "Sandbox finalization")
      if pushed
        git(worktree, "push", "-u", "origin", run.fetch("branch"))
      else
        git(repository, "merge", "--ff-only", run.fetch("branch"))
      end
      token = JSON.parse(File.read(paths.fetch("config"))).dig("mcpServers", "paneyard", "headers", "Authorization").delete_prefix("Bearer ")
      client = McpClient.new("#{@instance.url}/mcp/run", token:)
      result = client.call_tool("job_finished", meta: pushed ? nil : { progressToken: "sandbox-finalization" },
        summary: "Sandbox requested work succeeded; explicit end requested")
      expect(result["finalization"] == "accepted", "no successful acknowledgment")
      expect(File.directory?(worktree), "worktree removed before acknowledgment was consumed")
      run = wait_for_run(scenario) { |detail| detail.dig("session", "finalizationCompletedAt") }
      expect(run["status"] == "completed", "finalized run status #{run['status']}")
      expect(run.dig("session", "live") == false, "finalized session still live")
      expect(!File.directory?(worktree), "finalized worktree not reclaimed")
      expect(run["checkpoints"].size == 2, "finalization did not preserve report history")
      if pushed
        expect(!File.exist?(File.join(repository, file)), "push finalization changed the base checkout")
        expect(!git(repository, "ls-remote", "origin", "refs/heads/#{run.fetch('branch')}").empty?, "pushed branch missing")
      else
        expect(File.exist?(File.join(repository, file)), "merged operator checkout file missing")
      end
    end

    # A run on the process backend (docs/process-backend.md): the fake agent
    # as a headless `claude -p` speaking stream-json, in a detached process
    # with no herdr pane. It reports over real HTTP; its cost comes from its
    # stream; a permission it asks for through claude's
    # --permission-prompt-tool reaches /mcp/run's permission_prompt and
    # becomes a blocked report; this instance's bin/production is restarted
    # under it and the session goes on; the operator takes it over
    # (`paneyard takeover`) and closes it.
    def verify_process_backend
      result = @admin.call_tool("queue_run", task: "Sandbox verify (process backend) [fake-agent: done]", workspace: @workspace,
        backend: "process")
      scenario = Scenario.new(name: "process", directive: "done", run_id: result.fetch("runId"))
      run = wait_for_run(scenario) { |detail| detail["checkpoints"]&.any? || detail["status"] == "failed" }
      expect(run["status"] == "awaiting_review", "status #{run['status']}: #{run['launchError']}")
      expect(run["backend"] == "process" && run.dig("session", "pane").to_s.start_with?("process//"), "session #{run['session']}")
      expect(run["worktree"].to_s.include?("/.paneyard-worktrees/"), "worktree #{run['worktree']} is not a plain git one")
      expect(run["transcriptTail"].to_s.include?("report_idle done"), "transcript tail #{run['transcriptTail'].inspect}")

      # Recorded by the recurring reconcile (every 30 seconds).
      run = wait_for_run(scenario, timeout: @timeout + 45) { |detail| detail.dig("session", "usage", "costUsd") }
      @out.puts("    usage: #{JSON.generate(run.dig('session', 'usage'))}")

      message(scenario, "[fake-agent: approval] Delete the build directory")
      run = wait_for_run(scenario) { |detail| detail["checkpoints"].to_a.size >= 2 }
      expect(run["checkpoints"].last["outcome"] == "blocked" && run["checkpoints"].last["summary"].to_s.include?("Permission needed"),
        "permission prompt report #{run['checkpoints'].last}")

      pid = session_pid(scenario)
      @instance.restart_app!
      expect(Process.getpgid(pid) == pid, "session process #{pid} did not survive the restart")
      message(scenario, "[fake-agent: done] Carry on after the restart")
      run = wait_for_run(scenario) { |detail| detail["checkpoints"].to_a.size >= 3 }
      expect(run["checkpoints"].last["outcome"] == "done", "after the restart: #{run['checkpoints'].last}")

      taken = @admin.call_tool("take_over_session", runId: scenario.run_id, workspace: @workspace)
      expect(taken["command"] == "claude" && taken["args"].include?("--resume") && taken["args"].include?(taken["cliSessionId"]),
        "take_over_session answered #{JSON.generate(taken)[0, 400]}")
      expect(!alive?(pid), "session process #{pid} still running after the take-over")
      run = wait_for_run(scenario) { |detail| detail.dig("session", "takenOverAt") }
      expect(run.dig("session", "live"), "a taken-over session was ended")
    ensure
      if scenario
        close(scenario)
        run = wait_for_run(scenario) { |detail| detail["status"] == "completed" }
        expect(!File.directory?(run["worktree"]), "clean worktree #{run['worktree']} was not reclaimed")
      end
    end

    # A command session (queue_run kind command) runs detached in a process
    # group of its own, so stopping it is a signal to that group, which the
    # sandbox allows only for a supervisor whose session is inside its root.
    def verify_command_stop(tool)
      result = @admin.call_tool("queue_run", workspace: @workspace, kind: "command", ref: "main",
        command: "echo command-up; sleep 600 & wait")
      scenario = Scenario.new(name: "command #{tool}", directive: nil, run_id: result.fetch("runId"))
      wait_for_run(scenario) do |detail|
        detail.dig("command", "state") == "up" && detail.dig("command", "logTail").to_s.include?("command-up")
      end
      pid = session_pid(scenario)
      expect(group_alive?(pid), "command's process group #{pid} is not running")

      @admin.call_tool(tool, runId: scenario.run_id, workspace: @workspace)
      run = wait_for_run(scenario) { |detail| detail.dig("command", "state") == "ended" }
      expect(run["status"] == "stopped", "status #{run['status']} after #{tool}")
      deadline = Time.now + 20
      sleep 0.2 while group_alive?(pid) && Time.now < deadline
      expect(!group_alive?(pid), "#{tool} recorded the command as ended, but its process group #{pid} is still running")
    ensure
      Process.kill("KILL", -pid) if pid && group_alive?(pid)
    end

    def group_alive?(pgid)
      Process.kill(0, -pgid)
      true
    rescue Errno::ESRCH
      false
    end

    def message(scenario, text)
      sent = @admin.call_tool("send_session_message", runId: scenario.run_id, workspace: @workspace, message: text)
      expect(sent["submitted"], "send_session_message answered #{JSON.generate(sent)[0, 400]}")
    end

    def session_pid(scenario)
      output, ok = @instance.run("bin/rails", "runner", "puts Run.find_by!(run_id: #{scenario.run_id.inspect}).live_session.pid")
      expect(ok, "could not read the session's pid: #{output.lines.last(3).join}")
      Integer(output.lines.last.strip)
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    end

    def git(path, *arguments)
      output, status = Open3.capture2e("git", "-C", path, *arguments)
      expect(status.success?, "sandbox Git failed: #{output}")
      output.strip
    end

    def verify_dirty(scenario)
      run = wait_for_run(scenario) { |detail| detail["checkpoints"]&.any? }
      close(scenario)
      run = wait_for_run(scenario) { |detail| detail["status"] == "completed" }
      expect(File.exist?(File.join(run["worktree"], "FAKE_AGENT_CHANGES.md")), "dirty worktree #{run['worktree']} was removed")
    end

    # A repository only the remote runner's machine has, registered there
    # (register_workspace's runner), so only that checkout is recorded; then
    # a run queued on this machine's runner, which has no checkout of it and
    # clones it into its projects directory when the run launches
    # (Orchestrator::WorkspaceCheckout), then provisions and reports as usual.
    def verify_checkout_on_demand
      checkout = @instance.seed_remote_only_repository!("remote-only")
      registered = @admin.call_tool("register_workspace", path: checkout, name: "remote-only", runner: @remote_runner)
      expect(registered["repositoryPath"].nil?, "registered with a local checkout: #{registered['repositoryPath']}")
      expect(Array(registered["runners"]).any? { |runner| runner["name"] == @remote_runner && runner["checkedOut"] },
        "runners #{registered['runners']}")

      queued = @admin.call_tool("queue_run", task: "Sandbox verify (checkout on demand) [fake-agent: done]",
        workspace: "remote-only", runner: "local")
      expect(queued["clonesAtLaunch"] == true, "queue_run answered #{JSON.generate(queued)[0, 400]}")
      scenario = Scenario.new(name: "checkout on demand", directive: "done", run_id: queued.fetch("runId"))

      run = wait_for_run_in(scenario, "remote-only") { |detail| detail["checkpoints"]&.any? || detail["status"] == "failed" }
      clone = File.join(File.realpath(@instance.projects_dir), "remote-only")
      expect(run["status"] == "awaiting_review", "status #{run['status']}: #{run['launchError']}")
      expect(File.directory?(File.join(clone, ".git")), "no clone at #{clone}")
      listed = @admin.call_tool("list_workspaces").fetch("workspaces").find { |workspace| workspace["name"] == "remote-only" }
      expect(listed["repositoryPath"] == clone, "local checkout #{listed['repositoryPath'].inspect}, not #{clone}")

      @admin.call_tool("close_session", runId: scenario.run_id, workspace: "remote-only")
      run = wait_for_run_in(scenario, "remote-only") { |detail| detail["status"] == "completed" }
      expect(!File.directory?(run["worktree"]), "clean worktree #{run['worktree']} was not reclaimed")
      expect(File.directory?(File.join(clone, ".git")), "the clone itself was removed")
    end

    # A workspace of two repositories (docs/multi-repository.md), registered
    # and extended over /mcp/admin: one job gets a worktree of each in one
    # job directory, its agent starts and reports from that directory, and
    # Close session removes both worktrees and the directory.
    def verify_two_repositories
      app = @instance.seed_local_repository!("app")
      lib = @instance.seed_local_repository!("lib")
      @admin.call_tool("register_workspace", path: app, name: "two-repos")
      listed = @admin.call_tool("update_workspace", workspace: "two-repos", addRepository: { path: lib })
      names = Array(listed["repositories"]).map { |repository| repository["name"] }
      expect(names == %w[app lib], "repositories #{names}")

      queued = @admin.call_tool("queue_run", task: "Sandbox verify (two repositories) [fake-agent: done]", workspace: "two-repos")
      expect(Array(queued["repositories"]).map { |repository| repository["name"] } == %w[app lib], "queue_run answered #{JSON.generate(queued)[0, 400]}")
      scenario = Scenario.new(name: "two repositories", directive: "done", run_id: queued.fetch("runId"))
      run = wait_for_run_in(scenario, "two-repos") { |detail| detail["checkpoints"]&.any? || detail["status"] == "failed" }
      expect(run["status"] == "awaiting_review", "status #{run['status']}: #{run['launchError']}")
      worktrees = Array(run["repositories"]).map { |repository| repository["worktree"] }
      root = File.dirname(worktrees.first.to_s)
      expect(worktrees.size == 2 && worktrees.all? { |path| File.dirname(path) == root && File.directory?(path) }, "worktrees #{worktrees}")
      expect(run["checkpoints"].last["summary"].to_s.include?(File.realpath(root)), "reported from #{run['checkpoints'].last['summary']}")
      @out.puts("    job directory #{root}: #{worktrees.map { |path| File.basename(path) }.join(', ')}")

      @admin.call_tool("close_session", runId: scenario.run_id, workspace: "two-repos")
      run = wait_for_run_in(scenario, "two-repos") { |detail| detail["status"] == "completed" }
      expect(worktrees.none? { |path| File.exist?(path) } && !File.exist?(root), "job directory #{root} was not reclaimed")
    end

    def wait_for_run_in(scenario, workspace, timeout: @timeout, &)
      original = @workspace
      @workspace = workspace
      wait_for_run(scenario, timeout:, &)
    ensure
      @workspace = original
    end

    # RunSessionReconcileJob runs every 30 seconds, so this waits on the real
    # recurring schedule rather than calling the job.
    def verify_crash(scenario)
      run = wait_for_run(scenario, timeout: @timeout + 45) { |detail| detail["status"] == "failed" }
      expect(run.dig("session", "outcome") == "failed", "session #{run['session']}")
      expect(run.dig("session", "live") == false, "crashed session still holds its slot")
    end

    def wait_for_run(scenario, timeout: @timeout)
      deadline = Time.now + timeout
      loop do
        detail = @admin.call_tool("get_run", runId: scenario.run_id, workspace: @workspace)
        return detail if yield(detail)
        raise Failure, "timed out after #{timeout}s; last state: #{JSON.generate(detail)[0, 800]}" if Time.now > deadline

        sleep 0.5
      end
    end

    def close(scenario)
      result = @admin.call_tool("close_session", runId: scenario.run_id, workspace: @workspace)
      @out.puts("    close_session: #{result.fetch('status')}; worktree #{result.fetch('worktree')}")
    end

    def get(path)
      request(Net::HTTP::Get.new(path))
    end

    def request(http_request)
      uri = URI(@instance.url)
      Net::HTTP.start(uri.host, uri.port, read_timeout: 30) { |http| http.request(http_request) }
    end

    def step(name)
      started = Time.now
      yield
      @out.puts("  ok   #{name} (#{(Time.now - started).round(1)}s)")
    rescue Failure, McpClient::Error, KeyError, SystemCallError => error
      @failures << name
      @out.puts("  FAIL #{name}: #{error.message}")
    end

    def expect(condition, message)
      raise Failure, message unless condition
    end
  end
end
