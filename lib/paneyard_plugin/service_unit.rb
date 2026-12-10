require "cgi"

module PaneyardPlugin
  # `paneyard service install|uninstall`: a per-user login service that runs
  # `paneyard start` -- the same detached daemon (Daemon) the herdr plugin's
  # actions start, in the same state directory, writing the same url file --
  # so /mcp/admin is up after every login with no herdr and no terminal.
  #
  #   Linux  a systemd user unit, ~/.config/systemd/user/paneyard.service
  #   macOS  a launchd agent, ~/Library/LaunchAgents/dev.paneyard.plist
  #
  # The unit only starts and stops the daemon: `paneyard start` returns once
  # /up answers, and the daemon keeps running detached in its own process
  # group. Neither manager may kill what is left when it returns, since
  # process-backend sessions are detached children of it that a restart of
  # Paneyard must not touch (docs/process-backend.md): systemd's
  # KillMode=process, launchd's AbandonProcessGroup.
  #
  # The unit records the PATH it was installed from, so the daemon and its
  # sessions find ruby, git, claude and codex as they do from a shell (a
  # login manager's own PATH is minimal), and any XDG_STATE_HOME and
  # XDG_CONFIG_HOME, so it resolves the same directories (Paths) as
  # `paneyard` does in that shell. Reinstall after either changes.
  class ServiceUnit
    LABEL = "dev.paneyard".freeze
    SYSTEMD_NAME = "paneyard.service".freeze

    attr_reader :platform

    def initialize(paths:, env: ENV, platform: RUBY_PLATFORM)
      @paths = paths
      @env = env
      @platform = platform.include?("darwin") ? :launchd : :systemd
    end

    def path
      if platform == :launchd
        File.join(home, "Library", "LaunchAgents", "#{LABEL}.plist")
      else
        config_home = present(@env["XDG_CONFIG_HOME"]) || File.join(home, ".config")
        File.join(config_home, "systemd", "user", SYSTEMD_NAME)
      end
    end

    def paneyard = File.join(@paths.app_root, "bin", "paneyard")

    def content
      platform == :launchd ? launchd : systemd
    end

    # The commands that load and start it, then stop and unload it.
    def enable_commands
      if platform == :launchd
        [ [ "launchctl", "bootstrap", "gui/#{Process.uid}", path ] ]
      else
        [ %w[systemctl --user daemon-reload], [ "systemctl", "--user", "enable", "--now", SYSTEMD_NAME ] ]
      end
    end

    def disable_commands
      if platform == :launchd
        [ [ "launchctl", "bootout", "gui/#{Process.uid}/#{LABEL}" ] ]
      else
        [ [ "systemctl", "--user", "disable", "--now", SYSTEMD_NAME ], %w[systemctl --user daemon-reload] ]
      end
    end

    private

    def systemd
      <<~UNIT
        # Written by `paneyard service install`; `paneyard service uninstall` removes it.
        [Unit]
        Description=Paneyard (MCP job queue for coding agents)
        After=network.target

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        #{environment.map { |key, value| "Environment=#{systemd_quote("#{key}=#{value}")}" }.join("\n")}
        ExecStart=#{systemd_quote(paneyard)} start
        ExecStop=#{systemd_quote(paneyard)} stop
        ExecReload=#{systemd_quote(paneyard)} restart
        KillMode=process
        TimeoutStartSec=180

        [Install]
        WantedBy=default.target
      UNIT
    end

    def launchd
      <<~PLIST
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <!-- Written by `paneyard service install`; `paneyard service uninstall` removes it. -->
        <plist version="1.0">
        <dict>
          <key>Label</key><string>#{LABEL}</string>
          <key>ProgramArguments</key>
          <array>
            <string>#{xml(paneyard)}</string>
            <string>start</string>
          </array>
          <key>EnvironmentVariables</key>
          <dict>
        #{environment.map { |key, value| "    <key>#{key}</key><string>#{xml(value)}</string>" }.join("\n")}
          </dict>
          <key>RunAtLoad</key><true/>
          <key>AbandonProcessGroup</key><true/>
          <key>StandardOutPath</key><string>#{xml(File.join(@paths.log_dir, 'service.log'))}</string>
          <key>StandardErrorPath</key><string>#{xml(File.join(@paths.log_dir, 'service.log'))}</string>
        </dict>
        </plist>
      PLIST
    end

    def environment
      { "PATH" => @env["PATH"].to_s }.merge(@env.to_h.slice("XDG_STATE_HOME", "XDG_CONFIG_HOME").reject { |_, value| present(value).nil? })
    end

    def systemd_quote(value)
      %("#{value.to_s.gsub('\\', '\\\\\\\\').gsub('"', '\\"').gsub('%', '%%')}")
    end

    def xml(value) = CGI.escapeHTML(value.to_s)

    def home = present(@env["HOME"]) || Dir.home

    def present(value)
      value.nil? || value.strip.empty? ? nil : value
    end
  end
end
