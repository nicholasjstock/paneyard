module PaneyardPlugin
  # Where the plugin keeps everything, from the directories herdr hands every
  # plugin command. HERDR_PLUGIN_ROOT is the managed source checkout, which a
  # reinstall replaces, so nothing durable goes there: state (databases,
  # logs, the generated secret, the port) lives in HERDR_PLUGIN_STATE_DIR and
  # the operator's settings in HERDR_PLUGIN_CONFIG_DIR/.env.
  #
  # Outside herdr (no HERDR_PLUGIN_* in the environment: `paneyard` run from
  # a shell, the service unit) Paneyard has XDG directories of its own,
  # ~/.local/state/paneyard and ~/.config/paneyard -- unless they hold no
  # instance yet and herdr's layout for the plugin does (a url file or a
  # database: an install that started as a herdr plugin), when those are
  # used, so `paneyard status` finds the daemon an action started and keeps
  # its data. bin/herdr-plugin works the config directory out the same way
  # (`bin/herdr-plugin config-dir`).
  class Paths
    attr_reader :plugin_id, :app_root, :state_dir, :config_dir

    def initialize(env: ENV, app_root: APP_ROOT)
      @plugin_id = present(env["HERDR_PLUGIN_ID"]) || DEFAULT_ID
      @app_root = File.expand_path(present(env["HERDR_PLUGIN_ROOT"]) || app_root)
      home = present(env["HOME"]) || Dir.home
      state_home = present(env["XDG_STATE_HOME"]) || File.join(home, ".local", "state")
      config_home = present(env["XDG_CONFIG_HOME"]) || File.join(home, ".config")
      herdr_state = File.join(state_home, "herdr", "plugins", plugin_id)
      herdr_config = File.join(config_home, "herdr", "plugins", "config", plugin_id)
      own_state = File.join(state_home, plugin_id)
      if herdr_plugin?(env) || (!self.class.holds_instance?(own_state) && self.class.holds_instance?(herdr_state))
        default_state, default_config = herdr_state, herdr_config
      else
        default_state, default_config = own_state, File.join(config_home, plugin_id)
      end
      @state_dir = File.expand_path(present(env["HERDR_PLUGIN_STATE_DIR"]) || default_state)
      @config_dir = File.expand_path(present(env["HERDR_PLUGIN_CONFIG_DIR"]) || default_config)
    end

    # Whether a state directory has been an instance's: it has the url file
    # a daemon writes when it starts, or a database.
    def self.holds_instance?(state_dir)
      File.file?(File.join(state_dir, "url")) || !Dir.glob(File.join(state_dir, "storage", "*.sqlite3")).empty?
    end

    def env_file = File.join(config_dir, ".env")
    def storage_dir = File.join(state_dir, "storage")
    def runtime_dir = File.join(state_dir, "run_sessions")
    def log_dir = File.join(state_dir, "log")
    def log_file = File.join(log_dir, "paneyard.log")
    def daemon_file = File.join(state_dir, "daemon.json")
    def lock_file = File.join(state_dir, "daemon.lock")
    def port_file = File.join(state_dir, "port")
    def url_file = File.join(state_dir, "url")
    def secret_file = File.join(state_dir, "secret_key_base")
    def puma_pid_file = File.join(state_dir, "puma.pid")
    def manifest_file = File.join(app_root, "herdr-plugin.toml")

    # The same directories, for the runner-only process (bin/runner) the
    # plugin runs in remote mode beside nothing else: its own pid, port, log
    # and state files, so it never mistakes the orchestrator daemon's for its
    # own (a machine switched from local to remote mode may still have both).
    def runner = RunnerPaths.new(self)

    private

    def herdr_plugin?(env)
      env.any? { |key, value| key.start_with?("HERDR_PLUGIN_") && present(value) }
    end

    def present(value)
      value.nil? || value.strip.empty? ? nil : value
    end
  end

  class RunnerPaths
    def initialize(paths)
      @paths = paths
    end

    def plugin_id = @paths.plugin_id
    def app_root = @paths.app_root
    def state_dir = @paths.state_dir
    def config_dir = @paths.config_dir
    def env_file = @paths.env_file
    def manifest_file = @paths.manifest_file
    def log_dir = @paths.log_dir
    def runtime_dir = @paths.runtime_dir
    def secret_file = @paths.secret_file

    # Where Rails' (unused) database configuration points: never the
    # orchestrator daemon's storage.
    def storage_dir = File.join(state_dir, "runner")
    def log_file = File.join(log_dir, "runner.log")
    def daemon_file = File.join(state_dir, "runner.json")
    def lock_file = File.join(state_dir, "runner.lock")
    def port_file = File.join(state_dir, "runner_port")
    def url_file = File.join(state_dir, "runner_url")
    def puma_pid_file = File.join(state_dir, "runner_puma.pid")
    # What was last registered with the orchestrator (Cli#register_runner!).
    def registration_file = File.join(state_dir, "runner_registration.json")
  end
end
