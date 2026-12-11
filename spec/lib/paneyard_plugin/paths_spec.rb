require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../../../lib/paneyard_plugin"

RSpec.describe PaneyardPlugin::Paths do
  it "keeps state and config where herdr says" do
    paths = described_class.new(env: {
      "HERDR_PLUGIN_ID" => "paneyard", "HERDR_PLUGIN_ROOT" => "/plugins/paneyard",
      "HERDR_PLUGIN_STATE_DIR" => "/state/paneyard", "HERDR_PLUGIN_CONFIG_DIR" => "/config/paneyard"
    })

    expect(paths).to have_attributes(
      app_root: "/plugins/paneyard", state_dir: "/state/paneyard", config_dir: "/config/paneyard",
      env_file: "/config/paneyard/.env", storage_dir: "/state/paneyard/storage",
      runtime_dir: "/state/paneyard/run_sessions", log_file: "/state/paneyard/log/paneyard.log",
      secret_file: "/state/paneyard/secret_key_base", puma_pid_file: "/state/paneyard/puma.pid",
      manifest_file: "/plugins/paneyard/herdr-plugin.toml"
    )
  end

  it "has XDG directories of its own outside herdr, on a fresh machine" do
    paths = described_class.new(env: { "HOME" => "/home/op" }, app_root: "/src/paneyard")

    expect(paths).to have_attributes(
      plugin_id: "paneyard", app_root: "/src/paneyard",
      state_dir: "/home/op/.local/state/paneyard", config_dir: "/home/op/.config/paneyard"
    )
  end

  it "follows XDG overrides, in herdr's layout under any HERDR_PLUGIN_* variable" do
    paths = described_class.new(env: { "HOME" => "/home/op", "XDG_STATE_HOME" => "/xs", "XDG_CONFIG_HOME" => "/xc", "HERDR_PLUGIN_ID" => "py" })
    expect(paths).to have_attributes(state_dir: "/xs/herdr/plugins/py", config_dir: "/xc/herdr/plugins/config/py")

    paths = described_class.new(env: { "HOME" => "/home/op", "XDG_STATE_HOME" => "/xs", "XDG_CONFIG_HOME" => "/xc" })
    expect(paths).to have_attributes(state_dir: "/xs/paneyard", config_dir: "/xc/paneyard")
  end

  describe "an install that started as a herdr plugin" do
    let(:home) { Dir.mktmpdir("paths-home") }
    let(:herdr_state) { File.join(home, ".local/state/herdr/plugins/paneyard") }
    let(:own_state) { File.join(home, ".local/state/paneyard") }

    after { FileUtils.remove_entry(home) }

    def paths = described_class.new(env: { "HOME" => home, "PATH" => ENV["PATH"] }, app_root: "/src/paneyard")

    def config_dir_from_shell
      env = ENV.to_h.reject { |key, _| key.start_with?("HERDR_PLUGIN_", "XDG_") }.merge("HOME" => home)
      output, status = Open3.capture2(env, File.expand_path("../../../bin/herdr-plugin", __dir__), "config-dir", unsetenv_others: true)
      expect(status).to be_success
      output.strip
    end

    it "keeps using herdr's directories while they hold its instance, and bin/herdr-plugin agrees" do
      expect(paths.state_dir).to eq(own_state)
      expect(config_dir_from_shell).to eq(paths.config_dir)

      FileUtils.mkdir_p(File.join(herdr_state, "storage"))
      File.write(File.join(herdr_state, "storage", "production.sqlite3"), "")
      expect(paths).to have_attributes(state_dir: herdr_state, config_dir: File.join(home, ".config/herdr/plugins/config/paneyard"))
      expect(config_dir_from_shell).to eq(paths.config_dir)

      FileUtils.rm_rf(File.join(herdr_state, "storage"))
      File.write(File.join(herdr_state, "url"), "http://127.0.0.1:1")
      expect(paths.state_dir).to eq(herdr_state)
      expect(config_dir_from_shell).to eq(paths.config_dir)
    end

    it "prefers its own directories once they hold an instance" do
      File.write(File.join(FileUtils.mkdir_p(herdr_state).first, "url"), "http://127.0.0.1:1")
      File.write(File.join(FileUtils.mkdir_p(own_state).first, "url"), "http://127.0.0.1:2")

      expect(paths).to have_attributes(state_dir: own_state, config_dir: File.join(home, ".config/paneyard"))
      expect(config_dir_from_shell).to eq(paths.config_dir)
    end
  end
end
