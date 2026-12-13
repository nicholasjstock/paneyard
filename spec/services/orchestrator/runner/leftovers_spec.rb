require "rails_helper"

# Runner::Leftovers against real processes: which of this user's processes
# are a job's (its scratch folder in their environment or cwd, or no terminal
# and a cwd in its worktree), stopped once the job has ended; nothing else.
RSpec.describe Orchestrator::Runner::Leftovers do
  let(:root) { File.realpath(Dir.mktmpdir("leftovers")) }
  let(:scratch) { File.join(root, "scratch", "run-a").tap { FileUtils.mkdir_p(it) } }
  let(:other_scratch) { File.join(root, "scratch", "run-b").tap { FileUtils.mkdir_p(it) } }
  let(:worktree) { File.join(root, "worktree").tap { FileUtils.mkdir_p(it) } }
  let(:elsewhere) { File.join(root, "elsewhere").tap { FileUtils.mkdir_p(it) } }
  let(:spawned) { [] }

  after do
    spawned.each { |pid| Process.kill("KILL", pid) rescue nil }
    FileUtils.rm_rf(root)
  end

  # A detached "server" in a process group of its own, as an agent's shell
  # leaves one.
  def server(cwd:, env: {})
    pid = Process.spawn(env, RbConfig.ruby, "-e", "sleep", "leftover-spec", chdir: cwd, pgroup: true,
      in: File::NULL, out: File::NULL, err: File::NULL)
    Process.detach(pid)
    spawned << pid
    pid
  end

  def alive?(pid) = described_class.alive?(pid)

  it "stops the job's processes, by its scratch folder or its worktree, and leaves other jobs' and the operator's alone" do
    by_env = server(cwd: elsewhere, env: { "PANEYARD_SCRATCH" => scratch })
    in_scratch = server(cwd: scratch)
    in_worktree = server(cwd: worktree)
    other_job = server(cwd: elsewhere, env: { "PANEYARD_SCRATCH" => other_scratch })
    operators = server(cwd: elsewhere)
    sleep 0.2

    stopped = described_class.stop!(scratch:, paths: [ worktree ])

    expect(stopped.map { it["pid"] }).to contain_exactly(by_env, in_scratch, in_worktree)
    expect(stopped.first["command"]).to include("leftover-spec")
    expect([ by_env, in_scratch, in_worktree ].map { alive?(it) }).to all(be(false))
    expect([ other_job, operators ].map { alive?(it) }).to all(be(true))
    expect(described_class.stop!(scratch:, paths: [ worktree ])).to eq([])
  end

  it "spares a process with a terminal in the worktree, which is the operator's, unless it carries the job's folder" do
    expect(described_class.job_process?({ cwd: worktree, tty: true }, scratch:, roots: [ scratch, worktree ])).to be(false)
    expect(described_class.job_process?({ cwd: worktree, tty: false }, scratch:, roots: [ scratch, worktree ])).to be(true)
    expect(described_class.job_process?({ cwd: elsewhere, tty: true, scratch: }, scratch:, roots: [ scratch ])).to be(true)
    expect(described_class.job_process?({ cwd: "#{worktree}-other", tty: false }, scratch:, roots: [ worktree ])).to be(false)
  end

  it "never takes / or the home directory as a job's folder, and never stops this process" do
    expect(described_class.stop!(scratch: nil, paths: [ "/", Dir.home ])).to eq([])
    here = described_class.processes.find { it[:pid] == Process.pid }
    expect(here).to include(cwd: File.realpath(Dir.pwd))
    expect(described_class.ancestors_of_self(described_class.processes).map { it[:pid] }).to include(Process.pid)
  end
end
