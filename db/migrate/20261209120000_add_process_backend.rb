class AddProcessBackend < ActiveRecord::Migration[8.1]
  # The process backend (docs/process-backend.md): sessions run as detached
  # headless CLI processes instead of in herdr panes. A run's own choice is
  # in runs.job_config ("backend"); the instance default is a Setting.
  def change
    # A workspace's default backend for the runs queued in it; NULL: the
    # instance default.
    add_column :workspaces, :default_backend, :string

    change_table :run_sessions, bulk: true do |t|
      # Cost and token counts read from a process-backend session's stream
      # (herdr's interactive sessions have none).
      t.json :usage
      # When the operator took a process-backend session over in their own
      # terminal (`paneyard attach`): its process is stopped on purpose.
      t.datetime :taken_over_at
    end
  end
end
