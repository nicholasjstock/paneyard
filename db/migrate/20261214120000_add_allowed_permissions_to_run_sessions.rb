class AddAllowedPermissionsToRunSessions < ActiveRecord::Migration[8.1]
  def change
    add_column :run_sessions, :allowed_permissions, :json, default: [], null: false
  end
end
