class AddRepositoriesToWorkspacesAndRuns < ActiveRecord::Migration[8.1]
  # A workspace may hold several repositories (docs/multi-repository.md).
  # The existing columns stay the first, primary one -- its checkouts are
  # workspace_checkouts, its origin origin_url, its base default_base_branch
  # -- so every existing row is a one-repository workspace with nothing to
  # backfill:
  #
  #   workspaces.repository_name     the primary's short name; nil means one
  #                                  from its checkout's directory
  #                                  (Workspace#primary_repository_name),
  #                                  fixed here once a second one is added
  #   workspaces.extra_repositories  the others, in order: [{ "name",
  #                                  "default_base_branch", "origin_url",
  #                                  "checkouts" => { runner id => path } }]
  #   runs.repositories              a job's own worktrees of those others,
  #                                  fixed when it is queued: [{ "name",
  #                                  "base_branch", "branch", "base_sha" }];
  #                                  empty for a one-repository job, whose
  #                                  worktree is runs.target_root as before
  def change
    add_column :workspaces, :repository_name, :string
    add_column :workspaces, :extra_repositories, :json, default: [], null: false
    add_column :runs, :repositories, :json, default: [], null: false
  end
end
