require "rails_helper"

# Adding and removing a workspace's repositories, as register_workspace's
# addTo and update_workspace do (Orchestrator::WorkspaceRegistration).
RSpec.describe "Orchestrator::WorkspaceRegistration repositories" do
  let(:workspace) { create_workspace(repository_path: create_source_checkout(name: "app")) }
  let(:lib) { create_source_checkout(name: "lib") }

  it "adds a checkout under its directory's name" do
    added, result = Orchestrator::WorkspaceRegistration.add_repository(workspace, path: lib)

    expect(result["problems"]).to eq([])
    expect(added.reload.extra_repositories).to eq([
      { "name" => "lib", "default_base_branch" => "main", "origin_url" => "https://example.test/paneyard.git",
        "checkouts" => { RegisteredRunner.local.id.to_s => File.realpath(lib) } }
    ])
  end

  it "refuses a taken name, the primary's own checkout, and another workspace's" do
    other = create_workspace(repository_path: create_source_checkout(name: "other"))

    _none, named = Orchestrator::WorkspaceRegistration.add_repository(workspace, path: lib, name: "app")
    expect(named["problems"].map { |problem| problem["code"] }).to include("repository_name_taken")
    _none, primary = Orchestrator::WorkspaceRegistration.add_repository(workspace, path: workspace.repository_path, name: "again")
    expect(primary["problems"].map { |problem| problem["code"] }).to include("repository_taken")
    _none, taken = Orchestrator::WorkspaceRegistration.add_repository(workspace, path: other.repository_path)
    expect(taken["problems"].map { |problem| problem["message"] }.join).to include(other.name)
    expect(workspace.reload).not_to be_multi_repository
  end

  # A repository is recorded as git names it, symlinks resolved -- the
  # primary's as the added ones' -- and one named through a symlink is still
  # the repository it is (macOS's temporary directories are such a link).
  def through_symlink(checkout)
    link = File.join(Dir.mktmpdir("paneyard-linked"), "via")
    File.symlink(File.dirname(checkout), link)
    File.join(link, File.basename(checkout))
  end

  def codes(result) = result["problems"].map { |problem| problem["code"] }

  it "recognises an added repository named through a symlinked directory" do
    added, result = Orchestrator::WorkspaceRegistration.add_repository(workspace, path: through_symlink(lib))
    expect(result["problems"]).to eq([])
    expect(result["repository_path"]).to eq(File.realpath(lib))
    expect(added.reload.extra_repository("lib")["checkouts"]).to eq(RegisteredRunner.local.id.to_s => File.realpath(lib))

    other = create_workspace(repository_path: create_source_checkout(name: "other"))
    [ lib, through_symlink(lib) ].each do |path|
      expect(codes(Orchestrator::WorkspaceRegistration.add_repository(other, path:, name: "again").last)).to eq([ "repository_taken" ])
    end
  end

  it "recognises a primary recorded through a symlinked directory, given by its real path" do
    real = create_source_checkout(name: "primary")
    linked = create_workspace(repository_path: through_symlink(real))

    _none, own = Orchestrator::WorkspaceRegistration.add_repository(linked, path: real, name: "again")
    expect(own["problems"].map { |problem| problem["message"] }.join).to include("primary repository")
    _none, added = Orchestrator::WorkspaceRegistration.add_repository(workspace, path: real, name: "again")
    expect(added["problems"].map { |problem| problem["message"] }.join).to include(linked.name)
    expect(codes(Orchestrator::WorkspaceRegistration.register(path: real, name: "again").last)).to eq([ "repository_taken" ])
  end

  it "removes one no active job uses, never the primary" do
    Orchestrator::WorkspaceRegistration.add_repository(workspace, path: lib)
    run = create_run(workspace:, status: "queued", repositories: [ { "name" => "lib", "base_branch" => "main" } ])

    expect { Orchestrator::WorkspaceRegistration.remove_repository(workspace, "app") }.to raise_error(ArgumentError, /primary/)
    expect { Orchestrator::WorkspaceRegistration.remove_repository(workspace, "lib") }.to raise_error(ArgumentError, /#{run.run_id}/)

    run.update!(status: "completed")
    Orchestrator::WorkspaceRegistration.remove_repository(workspace, "lib")
    expect(workspace.reload).not_to be_multi_repository
  end
end
