require "rails_helper"
require "open3"

RSpec.describe Orchestrator::Runner::Handoff do
  let(:repository) { create_source_checkout }
  let(:runtime_root) { Dir.mktmpdir("handoff-runtime") }
  let(:worktree) do
    path = File.join(Dir.mktmpdir("handoff-wt"), "wt")
    git(repository, "worktree", "add", "-q", "-b", "paneyard/job", path, "main")
    path
  end

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, *args)
    raise out unless status.success?

    out.strip
  end

  def commit(file, content)
    File.write(File.join(worktree, file), content)
    git(worktree, "add", file)
    git(worktree, "-c", "user.name=A", "-c", "user.email=a@example.test", "commit", "-qm", file)
    git(worktree, "rev-parse", "HEAD")
  end

  def prepare(artifacts: [])
    described_class.prepare(runtime_root:, run_id: "run-x", repository_path: repository, path: worktree,
      branch: "paneyard/job", base_branch: "main", artifacts:)
  end

  it "records the candidate commit and saves artifacts, ignored by git or not" do
    tip = commit(".gitignore", "out/\n")
    FileUtils.mkdir_p(File.join(worktree, "out", "deep"))
    File.write(File.join(worktree, "out", "deep", "r.json"), "{}")
    File.write(File.join(worktree, "notes.md"), "n")

    handoff = prepare(artifacts: [ "out", "notes.md" ])
    expect(handoff).to include("commit" => tip, "commits_ahead" => 1)
    expect(handoff["artifacts"].map { |artifact| artifact["path"] }).to contain_exactly("out/deep/r.json", "notes.md")
    expect(File.read(File.join(runtime_root, "run-x", "artifacts", "out", "deep", "r.json"))).to eq("{}")
    saved = handoff["artifacts"].to_h { |artifact| [ artifact["path"], artifact["sha256"] ] }
    expect(described_class.only_saved_artifacts?(worktree, [ "out", "notes.md" ], saved)).to be(true)
    File.write(File.join(worktree, "notes.md"), "changed after saving")
    expect(described_class.only_saved_artifacts?(worktree, [ "out", "notes.md" ], saved)).to be(false)
  end

  it "refuses uncommitted work outside the artifacts, a HEAD off the branch tip, and an artifact that is missing" do
    commit("a.txt", "a")
    File.write(File.join(worktree, "a.txt"), "edited")
    expect { prepare }.to raise_error(described_class::Error, /Uncommitted changes would be left behind: a\.txt/)
    git(worktree, "checkout", "-q", "--", "a.txt")

    expect { prepare(artifacts: [ "results/*.json" ]) }.to raise_error(described_class::Error, /matches nothing/)

    git(worktree, "checkout", "-q", "--detach", "HEAD~1")
    expect { prepare }.to raise_error(described_class::Error, /not the tip of paneyard\/job/)
  end

  it "refuses an artifact that resolves outside the worktree" do
    commit("a.txt", "a")
    File.symlink("/etc/hostname", File.join(worktree, "link"))
    expect { prepare(artifacts: [ "link" ]) }.to raise_error(described_class::Error, /outside the worktree/)
  end

  # macOS has no /etc/hostname, so the link above dangles there; this is that
  # case on any machine. The control is a link that stays inside.
  it "refuses a link out of the worktree as outside it even when its target does not exist" do
    commit("a.txt", "a")
    File.symlink("a.txt", File.join(worktree, "inside"))
    git(worktree, "add", "inside")
    git(worktree, "-c", "user.name=A", "-c", "user.email=a@example.test", "commit", "-qm", "inside")
    expect(prepare(artifacts: [ "inside" ])["artifacts"].map { |artifact| artifact["path"] }).to eq([ "inside" ])

    File.symlink(File.join(Dir.mktmpdir("handoff-outside"), "absent"), File.join(worktree, "outside"))
    expect { prepare(artifacts: [ "outside" ]) }.to raise_error(described_class::Error, /outside the worktree/)
  end
end
