class AddCommandSessionsToRunSessions < ActiveRecord::Migration[8.1]
  # A command session (queue_run's kind command, Orchestrator::CommandSession)
  # ends with its command's exit status, and may have been given a free port.
  def change
    add_column :run_sessions, :exit_status, :integer
    add_column :run_sessions, :port, :integer
  end
end
