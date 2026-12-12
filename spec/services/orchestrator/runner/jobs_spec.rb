require "rails_helper"
require "open3"

# A multi-repository job's directory, against real git: a worktree of each
# repository side by side, reused when it is still there, undone when a
# launch fails part way, and the directory gone with its last worktree.
RSpec.describe Orchestrator::Runner::Jobs do
  let(:app) { create_source_checkout(name: "app") }
  let(:lib) { create_source_checkout(name: "lib", branches: [ "develop" ]) }
  let(:repositories) do
    [ { "name" => "app", "repository_path" => app, "branch" => "paneyard/job-1", "base_branch" => "main" },
      { "name" => "lib", "repository_path" => lib, "branch" => "paneyard/job-1", "base_branch" => "develop" } ]
  end

  def git(dir, *args)
    output, status = Open3.capture2e("git", "-C", dir, *args)
    raise output unless status.success?

    output.strip
  end

  it "makes a worktree of each repository in one directory beside the primary, each from its own base" do
    job = described_class.provision!(repositories:)

    root = job.fetch("job_root")
    expect(root).to eq(File.join(File.dirname(File.realpath(app)), ".paneyard-jobs", "app", "paneyard-job-1"))
    made = job.fetch("repositories")
    expect(made.map { |repository| repository.values_at("name", "target_root", "reused") }).to eq([
      [ "app", File.join(root, "app"), false ], [ "lib", File.join(root, "lib"), false ]
    ])
    expect(made.last["base_sha"]).to eq(git(lib, "rev-parse", "develop"))
    expect(File.exist?(File.join(root, "lib", "develop.txt"))).to be(true)
    expect(Orchestrator::Runner::Process.worktree?(Pathname(File.join(root, "lib")))).to be(true)

    again = described_class.provision!(repositories:, current_job_root: root)
    expect(again.fetch("repositories").map { |repository| repository["reused"] }).to eq([ true, true ])
  end

  it "undoes what it made when a later repository cannot start" do
    broken = repositories.dup
    broken[1] = broken[1].merge("base_branch" => "nope")

    expect { described_class.provision!(repositories: broken) }.to raise_error(Orchestrator::Runner::Error, /lib: base branch `nope`/)
    expect(git(app, "worktree", "list").lines.size).to eq(1)
    expect(File.exist?(described_class.root_for(app, "paneyard/job-1"))).to be(false)
  end

  it "removes the directory with its last worktree, never before" do
    root = described_class.provision!(repositories:).fetch("job_root")

    Orchestrator::Runner::Worktrees.remove(repository_path: app, path: File.join(root, "app"))
    expect(File.directory?(root)).to be(true)
    Orchestrator::Runner::Worktrees.remove(repository_path: lib, path: File.join(root, "lib"))
    expect(File.exist?(root)).to be(false)
    expect(git(lib, "rev-parse", "--verify", "paneyard/job-1")).to be_present
  end
end
