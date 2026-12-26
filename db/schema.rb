# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_20_120000) do
  create_table "lobbies", force: :cascade do |t|
    t.integer "workspace_id", null: false
    t.string "branch", null: false
    t.string "driver", null: false
    t.string "model"
    t.string "herdr_workspace_id"
    t.string "herdr_pane_id"
    t.integer "pid"
    t.datetime "closed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["workspace_id"], name: "index_lobbies_on_one_open_per_workspace", unique: true, where: "closed_at IS NULL"
    t.index ["workspace_id"], name: "index_lobbies_on_workspace_id"
  end

  create_table "run_checkpoints", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "outcome", null: false
    t.integer "run_id", null: false
    t.integer "run_session_id", null: false
    t.text "summary"
    t.index ["run_id"], name: "index_run_checkpoints_on_run_id"
    t.index ["run_session_id"], name: "index_run_checkpoints_on_run_session_id"
  end

  create_table "run_moves", force: :cascade do |t|
    t.integer "run_id", null: false
    t.integer "from_runner_id", null: false
    t.integer "to_runner_id", null: false
    t.string "source_repository_path", null: false
    t.string "source_target_root"
    t.string "source_worktree", default: "none", null: false
    t.text "source_worktree_error"
    t.string "target_root", null: false
    t.json "transferred", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["from_runner_id"], name: "index_run_moves_on_from_runner_id"
    t.index ["run_id"], name: "index_run_moves_on_run_id"
    t.index ["to_runner_id"], name: "index_run_moves_on_to_runner_id"
  end

  create_table "run_sessions", force: :cascade do |t|
    t.string "agent_status"
    t.string "capability_token_digest"
    t.string "cli_session_id"
    t.datetime "created_at", null: false
    t.string "driver", null: false
    t.datetime "ended_at"
    t.string "herdr_pane_id"
    t.string "herdr_tab_id"
    t.string "herdr_workspace_id"
    t.datetime "last_seen_at"
    t.string "mcp_config_path"
    t.string "model"
    t.string "outcome"
    t.integer "pid"
    t.string "prompt_path"
    t.text "result"
    t.integer "run_id", null: false
    t.datetime "started_at"
    t.string "status", default: "starting", null: false
    t.datetime "updated_at", null: false
    t.text "last_screen"
    t.json "transcript_paths", default: [], null: false
    t.json "lost_prompts", default: [], null: false
    t.datetime "finalization_requested_at"
    t.datetime "finalization_ready_at"
    t.datetime "finalization_completed_at"
    t.text "finalization_error"
    t.string "herdr_session"
    t.json "handoff"
    t.json "usage"
    t.datetime "taken_over_at"
    t.integer "exit_status"
    t.integer "port"
    t.json "allowed_permissions", default: [], null: false
    t.json "denied_permissions", default: [], null: false
    t.index ["capability_token_digest"], name: "index_run_sessions_on_capability_token_digest", unique: true
    t.index ["run_id"], name: "index_run_sessions_on_one_live_session_per_run", unique: true, where: "ended_at IS NULL"
    t.index ["run_id"], name: "index_run_sessions_on_run_id"
    t.index ["status"], name: "index_run_sessions_on_status"
  end

  create_table "runners", force: :cascade do |t|
    t.string "name", null: false
    t.string "kind", null: false
    t.string "url"
    t.integer "max_concurrent_runs"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "orchestrator_url"
    t.string "projects_dir"
    t.index ["kind"], name: "index_runners_on_one_local", unique: true, where: "kind = 'local'"
    t.index ["name"], name: "index_runners_on_name", unique: true
  end

  create_table "runs", force: :cascade do |t|
    t.string "base_sha"
    t.string "branch_name"
    t.datetime "created_at", null: false
    t.json "launch_artifacts", default: [], null: false
    t.text "launch_error"
    t.string "launched_by"
    t.string "launcher_variant", default: "claude", null: false
    t.string "model"
    t.string "run_id", null: false
    t.string "source_root"
    t.datetime "started_at"
    t.string "status", default: "queued", null: false
    t.datetime "stopped_at"
    t.string "target_root", null: false
    t.text "task", null: false
    t.datetime "updated_at", null: false
    t.integer "workspace_id", null: false
    t.string "worktree_name"
    t.string "base_branch", null: false
    t.json "dependency_run_ids", default: [], null: false
    t.integer "runner_id", null: false
    t.text "stop_reason"
    t.string "execution_mode", default: "interactive", null: false
    t.string "finish_policy", default: "operator_review", null: false
    t.json "job_config", default: {}, null: false
    t.string "handoff_from_run_id"
    t.string "expected_base_sha"
    t.string "handoff_key"
    t.string "client_key"
    t.json "repositories", default: [], null: false
    t.json "brief_files", default: {}, null: false
    t.index ["handoff_key"], name: "index_runs_on_handoff_key", unique: true
    t.index ["run_id"], name: "index_runs_on_run_id", unique: true
    t.index ["runner_id"], name: "index_runs_on_runner_id"
    t.index ["status"], name: "index_runs_on_status"
    t.index ["workspace_id", "client_key"], name: "index_runs_on_workspace_id_and_client_key", unique: true, where: "client_key IS NOT NULL"
    t.index ["workspace_id"], name: "index_runs_on_workspace_id"
    t.index ["worktree_name"], name: "index_runs_on_worktree_name"
  end

  create_table "settings", force: :cascade do |t|
    t.string "key", null: false
    t.string "value"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_settings_on_key", unique: true
  end

  create_table "workspace_checkouts", force: :cascade do |t|
    t.integer "workspace_id", null: false
    t.integer "runner_id", null: false
    t.string "repository_path", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runner_id", "repository_path"], name: "index_workspace_checkouts_on_runner_id_and_repository_path", unique: true
    t.index ["workspace_id", "runner_id"], name: "index_workspace_checkouts_on_workspace_id_and_runner_id", unique: true
  end

  create_table "workspaces", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "layout"
    t.string "name", null: false
    t.datetime "updated_at", null: false
    t.string "default_base_branch", default: "main", null: false
    t.string "origin_url"
    t.string "default_backend"
    t.string "repository_name"
    t.json "extra_repositories", default: [], null: false
    t.index ["name"], name: "index_workspaces_on_name", unique: true
  end

  add_foreign_key "lobbies", "workspaces"
  add_foreign_key "run_checkpoints", "run_sessions"
  add_foreign_key "run_checkpoints", "runs"
  add_foreign_key "run_moves", "runners", column: "from_runner_id"
  add_foreign_key "run_moves", "runners", column: "to_runner_id"
  add_foreign_key "run_moves", "runs"
  add_foreign_key "run_sessions", "runs"
  add_foreign_key "runs", "runners"
  add_foreign_key "runs", "workspaces"
  add_foreign_key "workspace_checkouts", "runners"
  add_foreign_key "workspace_checkouts", "workspaces"
end
