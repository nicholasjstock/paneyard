class AddClientKeyToRuns < ActiveRecord::Migration[8.1]
  # queue_run's `clientKey`: a caller's own name for the job it is queuing, so
  # that asking twice (an answer lost on the way back, a caller restarted
  # between sending and recording) queues one run. Unique within a workspace;
  # NULL for every run queued without one.
  def change
    add_column :runs, :client_key, :string
    add_index :runs, %i[workspace_id client_key], unique: true, where: "client_key IS NOT NULL"
  end
end
