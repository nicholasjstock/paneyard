require "rails_helper"
require "open3"

# A minimal server or container has no /usr/share/zoneinfo, and the plugin's
# runtime has to start there with nothing but its own gems.
RSpec.describe "A machine with no system timezone data" do
  it "boots production and runs db:prepare on the bundled tzinfo-data" do
    Dir.mktmpdir do |storage|
      # An empty search path is what TZInfo finds on such a machine; it has to
      # be set before the app loads.
      script = <<~RUBY
        require "./config/boot"
        require "tzinfo"
        TZInfo::DataSources::ZoneinfoDataSource.search_path = []
        require "rake"
        require "./config/application"
        Rails.application.load_tasks
        Rake::Task["db:prepare"].invoke
        puts TZInfo::DataSource.get.class.name
      RUBY
      env = { "RAILS_ENV" => "production", "PANEYARD_STORAGE_DIR" => storage,
              "PANEYARD_SANDBOX" => "1", "SECRET_KEY_BASE" => "x" * 64, "DATABASE_URL" => nil }

      output, status = Open3.capture2e(env, RbConfig.ruby, "-e", script, chdir: Rails.root.to_s)

      expect(status).to be_success, output
      expect(output.lines.last.to_s.strip).to eq("TZInfo::DataSources::RubyDataSource")
      expect(Dir.children(storage)).to include("production.sqlite3")
    end
  end
end
