class AddJobConfigurationToRuns < ActiveRecord::Migration[8.1]
  # Opt-in per-run configuration (Orchestrator::JobConfig): caller
  # instructions, a finish policy, and headless execution in a dedicated named
  # herdr session. Every existing run keeps the defaults it had: interactive,
  # operator review, no extra instructions.
  def change
    change_table :runs, bulk: true do |t|
      t.string :execution_mode, null: false, default: "interactive"
      t.string :finish_policy, null: false, default: "operator_review"
      t.json :job_config, null: false, default: {}
      # A local-handoff successor: the run and the candidate commit it starts
      # from, and the key that makes its creation idempotent.
      t.string :handoff_from_run_id
      t.string :expected_base_sha
      t.string :handoff_key
    end
    add_index :runs, :handoff_key, unique: true

    change_table :run_sessions, bulk: true do |t|
      # The named herdr session a headless run's session lives in.
      t.string :herdr_session
      # What job_finished recorded for a local handoff.
      t.json :handoff
    end
  end
end
