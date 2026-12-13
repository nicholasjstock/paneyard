require "rails_helper"
require "socket"

# Runner::Command with real processes and real git: a command session's
# checkout, its exit status, log and out files, $PORT, a timeout, and a stop
# that takes the whole process group down. The orchestrator's side is in
# spec/integration/command_session_lifecycle_spec.rb.
RSpec.describe Orchestrator::Runner::Command do
  let(:runtime_root) { Dir.mktmpdir("command-runtime") }
  let(:repository) { create_source_checkout(branches: [ "feature/x" ]) }

  before { allow(Orchestrator::Runner::ShellEnvironment).to receive(:for) { |env| env } }

  after do
    Dir.glob(File.join(runtime_root, "command-sessions", "*")).each do |dir|
      described_class.stop(runtime_root, "#{described_class::PREFIX}#{File.basename(dir)}")
    end
    FileUtils.rm_rf(runtime_root)
  end

  def start(command, ref: "main", **options)
    described_class.start({ run_id: "run-1", label: "run-1", repository_path: repository, ref:, command:, env: {}, **options }, runtime_root:)
  end

  def ended(id, timeout: 10)
    deadline = Time.current + timeout
    loop do
      state = described_class.state(runtime_root, id)
      return state unless state["running"]
      raise "still running" if Time.current > deadline

      sleep 0.05
    end
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  it "runs the command in its own detached checkout at the ref, and reports exit 0 with its log and out files" do
    started = start("echo hello; echo oops >&2; git rev-parse --abbrev-ref HEAD; printf '{\"status\":\"complete\"}' > \"$PANEYARD_OUT/summary.json\"; " \
                    "mkdir -p \"$PANEYARD_OUT/deep\" && echo x > \"$PANEYARD_OUT/deep/y.txt\"; echo \"$GREETING\"",
      env: { "GREETING" => "from env" }, ref: "feature/x")

    expect(started).to include("id" => start_with("command//run-1-"), "commit" => `git -C #{repository} rev-parse feature/x`.strip, "port" => nil)
    expect(Process.getpgid(started.fetch("pid"))).to eq(started.fetch("pid"))
    state = ended(started.fetch("id"))
    expect(state).to include("running" => false, "exit" => include("status" => 0, "reason" => "exited"),
      "out_files" => [ { "path" => "deep/y.txt", "bytes" => 2 }, { "path" => "summary.json", "bytes" => 21 } ])
    # stdout and stderr together; detached, so no branch name.
    expect(state["log_tail"]).to eq("hello\noops\nHEAD\nfrom env")
    expect(File.exist?(File.join(started.fetch("target_root"), "feature-x.txt"))).to be(true)
    expect(described_class.read_file(runtime_root, started.fetch("id"), path: "summary.json")).to include("content" => '{"status":"complete"}', "truncated" => false)
    expect { described_class.read_file(runtime_root, started.fetch("id"), path: "../launch.json") }.to raise_error(described_class::Error)
    expect(described_class.transcript(runtime_root, started.fetch("id"), from: -2)).to include("lines" => [ "HEAD", "from env" ], "exited" => true)

    # Nothing in the repository changed: no branch, no worktree.
    expect(`git -C #{repository} worktree list`.lines.size).to eq(1)
    expect(`git -C #{repository} branch --format='%(refname:short)'`.split).to contain_exactly("main", "feature/x")

    described_class.stop(runtime_root, started.fetch("id"))
    expect(File.exist?(started.fetch("target_root"))).to be(false)
    expect(described_class.state(runtime_root, started.fetch("id"))["log_tail"]).to include("from env")
  end

  it "reports a non-zero exit" do
    state = ended(start("echo failing; exit 3").fetch("id"))
    expect(state).to include("exit" => include("status" => 3, "reason" => "exited"), "log_tail" => "failing")
  end

  it "fetches a ref the repository does not have from its origin, such as a pull request head" do
    origin = create_source_checkout(name: "origin")
    system("git", "-C", origin, "update-ref", "refs/pull/7/head", "HEAD", exception: true)
    system("git", "-C", repository, "remote", "set-url", "origin", origin, exception: true)

    started = start("true", ref: "refs/pull/7/head")
    expect(started.fetch("commit")).to eq(`git -C #{origin} rev-parse HEAD`.strip)
    expect { start("true", ref: "refs/pull/8/head") }.to raise_error(described_class::Error, /could not be fetched/)
    expect { start("true", ref: "--upload-pack=x") }.to raise_error(described_class::Error, /not a git ref/)
  end

  it "gives a free port in $PORT that the command can bind" do
    started = start(%(exec ruby -rsocket -e 'server = TCPServer.new("127.0.0.1", Integer(ENV["PORT"])); puts "listening"; $stdout.flush; loop { client = server.accept; client.puts "up"; client.close }'), port: true)
    port = started.fetch("port")
    expect(port).to be_a(Integer)
    deadline = Time.current + 10
    sleep 0.05 until described_class.state(runtime_root, started.fetch("id"))["log_tail"].include?("listening") || Time.current > deadline
    expect(TCPSocket.new("127.0.0.1", port).gets).to eq("up\n")
    expect(described_class.state(runtime_root, started.fetch("id"))).to include("running" => true, "port" => port)
  end

  it "stops the whole process group, children included" do
    started = start("sleep 300 & echo $! > child.pid; trap '' TERM; sleep 300 & wait")
    id = started.fetch("id")
    child_file = File.join(started.fetch("target_root"), "child.pid")
    deadline = Time.current + 10
    sleep 0.05 until File.exist?(child_file) && File.read(child_file).strip != "" || Time.current > deadline
    child = File.read(child_file).to_i
    expect(alive?(child)).to be(true)

    stub_const("#{described_class}::STOP_WAIT_SECONDS", 2)
    described_class.stop(runtime_root, id)

    # Killed; reaped a moment later by whoever inherits them.
    group_gone = lambda do
      Process.kill(0, -started.fetch("pid"))
      false
    rescue Errno::ESRCH
      true
    end
    deadline = Time.current + 5
    sleep 0.05 until group_gone.call || Time.current > deadline
    expect(group_gone.call).to be(true)
    expect(alive?(child)).to be(false)
    expect(described_class.state(runtime_root, id)["running"]).to be(false)
  end

  it "gives the command its own scratch folder as TMPDIR, and on stop removes it and stops a server it left outside its group" do
    server = %(#{RbConfig.ruby} -e 'pid = Process.spawn("sleep 300", pgroup: true); Process.detach(pid); File.write("server.pid", pid.to_s)')
    started = start(%(echo "$TMPDIR"; echo "$PANEYARD_SCRATCH"; touch "$TMPDIR/scratch-file"; #{server}))
    id = started.fetch("id")
    scratch = File.realpath(File.join(runtime_root, "scratch", "run-1"))
    expect(ended(id)).to include("exit" => include("status" => 0), "log_tail" => "#{scratch}\n#{scratch}")
    expect(File.exist?(File.join(scratch, "scratch-file"))).to be(true)
    server_pid = File.read(File.join(started.fetch("target_root"), "server.pid")).to_i
    # The supervisor killed its own group; the server is in another one.
    expect(alive?(server_pid)).to be(true)

    stopped = described_class.stop(runtime_root, id)

    expect(stopped).to contain_exactly(include("pid" => server_pid, "command" => "sleep 300"))
    deadline = Time.current + 5
    sleep 0.05 while alive?(server_pid) && Time.current < deadline
    expect(alive?(server_pid)).to be(false)
    expect(File.exist?(scratch)).to be(false)
  end

  it "ends a command at its timeout" do
    started = start("echo started; sleep 300", timeout_seconds: 1)
    state = ended(started.fetch("id"))
    expect(state).to include("exit" => include("reason" => "timeout", "signal" => "TERM"), "log_tail" => "started")
  end
end
