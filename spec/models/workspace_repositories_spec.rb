require "rails_helper"

# A workspace's repositories (docs/multi-repository.md): the primary one is
# the workspace's own columns, the others extra_repositories, and a job's
# worktrees follow from them (Run#worktrees).
RSpec.describe "Workspace repositories" do
  let(:workspace) { create_workspace(repository_path: create_source_checkout(name: "app")) }

  it "is one repository, named from its checkout's directory, when nothing was added" do
    expect(workspace).not_to be_multi_repository
    expect(workspace.repository_list).to eq([
      { "name" => "app", "primary" => true, "default_base_branch" => "main", "origin_url" => nil }
    ])
    expect(workspace.repository_name).to be_nil
    expect(Workspace.repository_name_from("/x/My Project!")).to eq("My-Project-")
  end

  it "adds another, fixing the primary's name, and finds each one's checkout per runner" do
    remote = RegisteredRunner.create!(name: "mac", kind: "remote", url: "http://mac.tailnet.test:3100")
    workspace.add_extra_repository(name: "lib", default_base_branch: "develop", origin_url: "git@example.test:lib.git",
      runner: RegisteredRunner.local, path: "/src/lib")
    workspace.record_extra_checkout("lib", remote, "/Users/me/lib")
    workspace.save!

    expect(workspace.reload).to be_multi_repository
    expect(workspace.repository_name).to eq("app")
    expect(workspace.repository_names).to eq(%w[app lib])
    expect(workspace.repository_checkout_path("lib")).to eq("/src/lib")
    expect(workspace.repository_checkout_path("lib", remote)).to eq("/Users/me/lib")
    expect(workspace.repository_checkout_path("app")).to eq(workspace.repository_path)
  end

  it "refuses a name that repeats or is not one directory, and a base branch that is not one" do
    workspace.extra_repositories = [ { "name" => "app", "default_base_branch" => "main" } ]
    expect(workspace).not_to be_valid
    expect(workspace.errors[:extra_repositories].join).to include("\"app\" more than once")

    workspace.extra_repositories = [ { "name" => "../up", "default_base_branch" => "main" } ]
    expect(workspace).not_to be_valid
    workspace.extra_repositories = [ { "name" => "lib", "default_base_branch" => "bad..branch" } ]
    expect(workspace).not_to be_valid
  end

  describe Run do
    it "has the one worktree it always had in a one-repository workspace" do
      run = create_run(workspace:, worktree_name: "w", branch_name: "paneyard/w", target_root: "/wt/w", base_sha: "abc1234")
      expect(run).not_to be_multi_repository
      expect(run.job_root).to eq("/wt/w")
      expect(run.worktrees).to eq([
        { "name" => "app", "primary" => true, "repository_path" => workspace.repository_path, "path" => "/wt/w",
          "branch" => "paneyard/w", "base_branch" => "main", "base_sha" => "abc1234" }
      ])
    end

    it "has a worktree of each repository in its job directory in a multi-repository one" do
      workspace.add_extra_repository(name: "lib", default_base_branch: "main", origin_url: nil, runner: RegisteredRunner.local, path: "/src/lib")
      workspace.save!
      run = create_run(workspace:, worktree_name: "w", branch_name: "paneyard/w", target_root: "/jobs/w/app",
        repositories: [ { "name" => "lib", "base_branch" => "develop", "branch" => "paneyard/w", "base_sha" => "def5678" } ])

      expect(run.job_root).to eq("/jobs/w")
      expect(run.repository_names).to eq(%w[app lib])
      expect(run.extra_worktrees).to eq([
        { "name" => "lib", "primary" => false, "repository_path" => "/src/lib", "path" => "/jobs/w/lib",
          "branch" => "paneyard/w", "base_branch" => "develop", "base_sha" => "def5678" }
      ])
      expect(workspace.runs_using_repository("lib")).to eq([ run ])
    end

    it "refuses repositories that are not a list of names and base branches" do
      expect { create_run(workspace:, repositories: [ { "name" => "lib" } ]) }.to raise_error(ActiveRecord::RecordInvalid, /Repositories/)
    end
  end
end
