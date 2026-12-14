class AddBriefFilesToRuns < ActiveRecord::Migration[8.1]
  def change
    add_column :runs, :brief_files, :json, default: {}, null: false
  end
end
