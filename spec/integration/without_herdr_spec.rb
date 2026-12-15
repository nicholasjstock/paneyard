require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/paneyard_sandbox/mcp_client"

# Paneyard on a machine with no herdr, from outside, as a person installing
# it would use it: `bin/paneyard start` (the daemon, detached) with herdr
# absent from PATH and a throwaway HOME, so its state goes to Paneyard's own
# ~/.local/state/paneyard; `bin/paneyard setup --yes` against stub claude
# and codex CLIs that only record what they were asked; a workspace
# registered over /mcp/admin; a job that names no backend, which becomes a
# process-backend job, run by the fake agent (PANEYARD_PROCESS_AGENT; no
# model) and reporting over /mcp/run; and `bin/paneyard stop`.
#
# Nothing here reaches the operator's herdr, ~/.claude.json or ~/.codex:
# HOME, CLAUDE_CONFIG_DIR and CODEX_HOME are scratch, HERDR_SOCKET_PATH is
# unset (so the default socket is under the scratch HOME), and herdr is not
# on PATH.
RSpec.describe "Paneyard without herdr" do
  let(:root) { File.realpath(Dir.mktmpdir("paneyard-no-herdr")) }
  let(:home) { File.join(root, "home") }
  let(:stubs) { File.join(root, "stubs") }
  let(:calls) { File.join(root, "cli-calls.log") }
  let(:paneyard) { File.expand_path("../../bin/paneyard", __dir__) }
  let(:fake_agent) { File.expand_path("../../script/fake_agent", __dir__) }

  # PATH without any directory that has a herdr in it, after the stub CLIs and
  # this Ruby (a version manager's shims would look for their data under HOME).
  def path
    dirs = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).reject { |dir| File.executable?(File.join(dir, "herdr")) }
    [ stubs, File.dirname(RbConfig.ruby), *dirs ].join(File::PATH_SEPARATOR)
  end

  def env
    scrub = ENV.keys.select do |key|
      key.start_with?("HERDR_", "BUNDLE_", "BUNDLER_", "PANEYARD_", "PUMA_INHERIT_", "XDG_") ||
        %w[RUBYOPT RUBYLIB RAILS_ENV RACK_ENV PORT PIDFILE SECRET_KEY_BASE BINDING LISTEN_FDS LISTEN_PID].include?(key)
    end
    scrub.to_h { |key| [ key, nil ] }.merge(
      "HOME" => home, "PATH" => path, "PANEYARD_RUBY" => RbConfig.ruby,
      "CLAUDE_CONFIG_DIR" => File.join(home, ".claude"), "CODEX_HOME" => File.join(home, ".codex"),
      "PANEYARD_PROCESS_AGENT" => fake_agent, "FAKE_AGENT_WORK_SECONDS" => "0.1",
      "PANEYARD_PROJECTS_DIR" => File.join(root, "projects")
    )
  end

  def paneyard!(*args)
    output, status = Open3.capture2e(env, paneyard, *args, chdir: root)
    [ output, status.exitstatus ]
  end

  def stub_cli(name)
    File.write(File.join(stubs, name), <<~SH)
      #!/bin/sh
      echo "#{name} $*" >> "#{calls}"
      if [ "$1 $2" = "mcp get" ]; then echo "No MCP server named paneyard" >&2; exit 1; fi
      exit 0
    SH
    File.chmod(0o755, File.join(stubs, name))
  end

  def git(dir, *args)
    output, status = Open3.capture2e("git", "-C", dir, *args)
    raise "git #{args.join(' ')}: #{output}" unless status.success?
  end

  def repository
    origin = File.join(root, "origin.git")
    checkout = File.join(root, "projects", "demo")
    FileUtils.mkdir_p(checkout)
    git(root, "init", "-q", "--bare", "-b", "main", origin)
    git(checkout, "init", "-q", "-b", "main")
    git(checkout, "config", "user.email", "spec@example.test")
    git(checkout, "config", "user.name", "Spec")
    File.write(File.join(checkout, "README.md"), "demo\n")
    git(checkout, "add", "README.md")
    git(checkout, "commit", "-q", "-m", "Initial commit")
    git(checkout, "remote", "add", "origin", origin)
    git(checkout, "push", "-q", "-u", "origin", "main")
    checkout
  end

  def wait_for(what, timeout: 90)
    deadline = Time.now + timeout
    loop do
      value = yield
      return value if value
      raise "timed out waiting for #{what}" if Time.now > deadline

      sleep 0.5
    end
  end

  before do
    FileUtils.mkdir_p([ home, stubs ])
    %w[claude codex].each { |name| stub_cli(name) }
  end

  after do
    paneyard!("stop")
    # The process-backend session and the fake agent: their own process groups.
    Dir.glob(File.join(home, ".local/state/paneyard/run_sessions/process-sessions/*/pid")).each do |pid_file|
      Process.kill("KILL", -Integer(File.read(pid_file).strip, 10))
    rescue ArgumentError, Errno::ESRCH, Errno::EPERM
      nil
    end
    FileUtils.rm_rf(root)
  end

  it "starts, connects Claude Code and Codex, and runs a job on the process backend" do
    expect(Open3.capture2e(env, "sh", "-c", "command -v herdr").last.success?).to be(false)

    output, status = paneyard!("start")
    expect(status).to eq(0), output
    state = File.join(home, ".local/state/paneyard")
    url = File.read(File.join(state, "url")).strip
    expect(output).to include("Paneyard started", url, state)
    expect(File.exist?(File.join(home, ".local/state/herdr"))).to be(false)

    output, status = paneyard!("status")
    expect(status).to eq(0), output
    expect(output).to include("#{url}/mcp/admin", File.join(home, ".config/paneyard/.env"))

    output, status = paneyard!("setup", "--yes")
    expect(status).to eq(0), output
    expect(File.readlines(calls, chomp: true)).to eq([
      "claude mcp get paneyard", "codex mcp get paneyard --json",
      "claude mcp add --transport http -s user paneyard #{url}/mcp/admin",
      "codex mcp add paneyard --url #{url}/mcp/admin"
    ])

    admin = PaneyardSandbox::McpClient.new("#{url}/mcp/admin")
    settings = admin.call_tool("get_settings")
    expect(settings).to include("effectiveDefaultBackend" => "process", "defaultBackendSource" => "machine")
    expect(settings["defaultBackendReason"]).to include("herdr is not installed")

    admin.call_tool("register_workspace", path: repository, name: "demo")
    run_id = admin.call_tool("queue_run", workspace: "demo", task: "Without herdr [fake-agent: done]").fetch("runId")

    run = wait_for("the job's report") do
      detail = admin.call_tool("get_run", workspace: "demo", runId: run_id)
      # The status, not the first checkpoint: get_run reads the run before its
      # checkpoints, so it can show a report committed between the two beside
      # the status from before it.
      detail if %w[awaiting_review failed].include?(detail["status"])
    end
    expect(run).to include("status" => "awaiting_review", "backend" => "process")
    expect(run.dig("session", "pane")).to start_with("process//")
    expect(run["checkpoints"].last["outcome"]).to eq("done")

    output, status = paneyard!("stop")
    expect(status).to eq(0), output
    expect(output).to include("Paneyard stopped.")
  end
end
