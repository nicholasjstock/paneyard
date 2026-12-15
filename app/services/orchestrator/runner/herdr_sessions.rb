require "fileutils"
require "json"
require "open3"

module Orchestrator
  module Runner
    # Named herdr sessions: how a headless run's session lives without a pane
    # in the operator's own herdr, yet stays attachable. Each headless session
    # gets a herdr server of its own, `herdr --session <name> server`, with its
    # own API socket, in which Paneyard does exactly what it does in the
    # operator's herdr for an interactive run -- worktree.create, the layout,
    # agent.start, agent.prompt, agent.get -- so it is the same one agent
    # process, worktree and transcript either way. The operator observes or
    # takes over with `herdr session attach <name>` and leaves it running
    # with herdr's detach (prefix+q, ctrl+b q by default).
    #
    # Confirmed live on herdr 0.9.3, with an isolated XDG_CONFIG_HOME: `herdr
    # --session <name> server` starts a headless server that `herdr session
    # list --json` reports with its socket_path; workspace.create,
    # worktree.create and agent.start answer on that socket as on the default
    # one (claude was detected in an unattached session); `herdr session
    # attach <name>` (under a pty) showed its workspace, prefix+q detached
    # with the client exiting 0, and the pane's process -- same pid -- kept
    # running through two attach/detach cycles; `herdr session stop <name>`
    # took its processes down and `herdr session delete <name>` removed it.
    # The client refuses to attach from inside another herdr pane ("nested
    # herdr is disabled by default") unless HERDR_* is cleared or nesting is
    # enabled in herdr's config. A Unix socket path is limited to ~108 bytes,
    # and herdr puts a session's at <config>/herdr/sessions/<name>/
    # herdr-client.sock, so names are kept short (Orchestrator::RunSessionRunner
    # .herdr_session_name).
    #
    # Ids herdr hands out (workspace "w1", pane "w1:p1") are only unique
    # within one server, so the ones a named session hands out are returned
    # qualified with its name ("<name>//w1:p1"); the orchestrator stores them
    # as the opaque strings they always were, and Runner::Local routes each
    # call by that prefix (#within).
    #
    # A run's worktree remembers the session it was made in (a marker in its
    # git admin directory), so removing it later goes through that session
    # while it runs, and straight through git once it has been stopped, never
    # through the operator's herdr.
    #
    # A session is a run's own (pyd-<run>, RUN_PREFIX), stopped when the run
    # ends, or shared by several headless runs (a name the caller chose,
    # queue_run's herdrSession), in which each run is a workspace of its own
    # -- worktree.create groups them under the repository's primary
    # workspace -- and ending a run closes only that workspace: Paneyard
    # never stops a shared session. Confirmed live on herdr 0.9.3 that
    # closing one run's workspace leaves the others' running.
    #
    # Specs and fake-herdr sandboxes never start real herdr: `fake` stands a
    # FakeHerdr::Server in for each named session (Sandbox: script/fake_herdr
    # subprocesses under the sandbox root).
    module HerdrSessions
      class Error < Runner::Error; end

      module_function

      SEPARATOR = "//".freeze
      NAME = /\A[a-z][a-z0-9-]{0,39}\z/
      RUN_PREFIX = "pyd-".freeze
      START_POLL_ATTEMPTS = 60
      START_POLL_INTERVAL_SECONDS = 0.25
      MARKER = "paneyard-herdr-session".freeze
      # Variables a herdr pane sets that make herdr think it is nested.
      HERDR_ENV = %w[HERDR_BIN_PATH HERDR_ENV HERDR_PANE_ID HERDR_SESSION HERDR_SOCKET_PATH HERDR_TAB_ID HERDR_WORKSPACE_ID].freeze
      # What Paneyard's own process was started with for itself, never a
      # session's: its Rails environment and server settings (bin/production,
      # the plugin daemon's daemon_env), its secrets, and the plugin .env's
      # PANEYARD_* settings. PANEYARD_RUNTIME_DIR, say, would have a job's
      # bin/sandbox write into the operator's plugin state directory.
      PANEYARD_OWN_ENV = %w[RAILS_ENV RACK_ENV PORT BINDING PIDFILE SECRET_KEY_BASE RAILS_MASTER_KEY].freeze
      PANEYARD_OWN_ENV_PREFIXES = [
        "PANEYARD_",
        # herdr's plugin-command environment, left over from the action
        # (`herdr plugin action invoke restart`) that started the daemon; its
        # HERDR_PLUGIN_CONTEXT_JSON names the operator's own pane.
        "HERDR_PLUGIN_",
        # Bundler's own bookkeeping (BUNDLER_VERSION from `bundle exec`,
        # BUNDLER_ORIG_*), which the daemon never passes on from its caller.
        "BUNDLER_",
        # The listeners a Puma restart hands its new process (PUMA_INHERIT_n):
        # a job's own Puma would take them, and log them, as its own.
        "PUMA_"
      ].freeze

      class << self
        # An object answering start(name, socket_path) and stop(name,
        # socket_path), standing in for real named sessions (spec support).
        attr_accessor :fake
      end

      def valid_name?(name)
        name.to_s.match?(NAME)
      end

      # Whether `name` is a session other runs may share, which Paneyard never
      # stops, rather than one run's own.
      def shared_name?(name)
        valid_name?(name) && name != "default" && !name.start_with?(RUN_PREFIX)
      end

      def qualify(name, id)
        return id if name.blank? || id.blank?

        "#{name}#{SEPARATOR}#{id}"
      end

      # [session name or nil, the id herdr itself knows].
      def split(id)
        name, raw = id.to_s.split(SEPARATOR, 2)
        raw ? [ name, raw ] : [ nil, id ]
      end

      # Runs the block with Runner::Herdr talking to the named session. A
      # session herdr does not know is an error, never a quiet fall back to
      # the operator's own herdr.
      def within(name)
        path = socket_path(name) || raise(Error, "herdr has no session named #{name}")
        previous = Thread.current[:paneyard_herdr_socket]
        Thread.current[:paneyard_herdr_socket] = path
        yield
      ensure
        Thread.current[:paneyard_herdr_socket] = previous
      end

      def current_socket
        Thread.current[:paneyard_herdr_socket]
      end

      # Starts the named session's server unless it already answers. `log_dir`
      # is where its stdout goes (the session's runtime directory). An
      # exclusive lock there spans the check and the start, so two runs
      # launching into one shared session at once start one server.
      def ensure!(name, log_dir:)
        raise Error, "invalid herdr session name #{name.inspect}" unless valid_name?(name)

        FileUtils.mkdir_p(log_dir)
        File.open(File.join(log_dir, "ensure.lock"), File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          return socket_path(name) if running?(name)

          log = File.join(log_dir, "herdr-session.log")
          if fake_mode?
            fake_backend.start(name, socket_path(name), log:)
          else
            start_real(name, log)
          end
          START_POLL_ATTEMPTS.times do
            return socket_path(name) if running?(name)

            sleep START_POLL_INTERVAL_SECONDS
          end
          raise Error, "herdr session #{name} did not start; see #{log}"
        end
      end

      # Whether its server answers. A session that was stopped, crashed, or
      # went with a reboot does not, and then its panes are gone.
      def running?(name)
        path = socket_path(name, refresh: true)
        return false unless path && File.socket?(path)

        within(name) { Herdr.ping }
        true
      rescue Herdr::TimedOut => error
        # A busy server is not a gone one: say nothing about its panes.
        raise Unreachable, "herdr session #{name} did not answer: #{error.message}"
      rescue Herdr::Error, Error
        false
      end

      # Stops the session (taking every process in it down) and forgets it.
      # Quietly does nothing for one that is not there.
      def stop!(name)
        return unless valid_name?(name)

        if fake_mode?
          fake_backend.stop(name, socket_path(name))
        else
          herdr_cli("session", "stop", name, "--json", allow_failure: true)
          herdr_cli("session", "delete", name, "--json", allow_failure: true)
        end
        sockets.delete(name)
        nil
      end

      def socket_path(name, refresh: false)
        return fake_socket_path(name) if fake_mode?

        sockets.delete(name) if refresh && !File.socket?(sockets[name].to_s)
        sockets[name] ||= begin
          listed = JSON.parse(herdr_cli("session", "list", "--json")).fetch("sessions", [])
          listed.find { |session| session["name"] == name }&.fetch("socket_path", nil)
        rescue JSON::ParserError, Error
          nil
        end
      end

      def sockets
        @sockets ||= {}
      end

      # The worktree's git admin directory keeps which session made it.
      def mark_worktree!(path, name)
        File.write(File.join(git_dir!(path), MARKER), "#{name}\n")
      end

      def worktree_session(path)
        marker = File.join(git_dir!(path), MARKER)
        File.exist?(marker) ? File.read(marker).strip.presence : nil
      rescue Error, SystemCallError
        nil
      end

      def git_dir!(path)
        output, error, status = Open3.capture3("git", "-C", path.to_s, "rev-parse", "--absolute-git-dir")
        raise Error, "not a git worktree: #{path}: #{error.strip}" unless status.success?

        output.strip
      end

      # --- real herdr -------------------------------------------------------

      # PANEYARD_HERDR_BIN, else the HERDR_BIN_PATH herdr gives its plugins
      # (and the plugin's .env may set), as lib/paneyard_plugin/cli.rb uses,
      # else "herdr" on PATH.
      def herdr_bin
        ENV["PANEYARD_HERDR_BIN"].presence || ENV["HERDR_BIN_PATH"].presence || "herdr"
      end

      # In its own process group, so stopping Paneyard (bin/service, the
      # plugin daemon) does not take its sessions down with it. Its panes
      # inherit its environment, so it gets session_env, not Paneyard's own, with
      # a UTF-8 locale when that names none (Locale).
      def start_real(name, log)
        Sandbox.guard_real_herdr_session!
        pid = ::Process.spawn(Locale.for(session_env), herdr_bin, "--session", name, "server",
          in: File::NULL, out: [ log, "a" ], err: [ :child, :out ], pgroup: true, unsetenv_others: true)
        ::Process.detach(pid)
      rescue Sandbox::Violation => error
        raise Error, error.message
      rescue SystemCallError => error
        raise Error, "could not start herdr session #{name}: #{error.message}"
      end

      def herdr_cli(*args, allow_failure: false)
        Sandbox.guard_real_herdr_session!
        output, error, status = Open3.capture3(clean_env, herdr_bin, *args)
        return output if status.success? || allow_failure

        raise Error, "herdr #{args.join(' ')} failed: #{error.presence || output}"
      rescue Sandbox::Violation => violation
        raise Error, violation.message
      rescue SystemCallError => failure
        raise Error, "herdr #{args.first} failed: #{failure.message}"
      end

      def clean_env
        HERDR_ENV.to_h { |key| [ key, nil ] }
      end

      # The whole environment a named session's server (and so every pane in
      # it) starts with: what this process was started with, less Paneyard's
      # own Ruby and the rest of its own environment (PANEYARD_OWN_ENV and
      # its prefixes), leaving the operator's environment for herdr to add
      # the session's and pane's own HERDR_* to. An interactive run's panes
      # come from the operator's herdr server and never see this process;
      # a headless run's would otherwise
      # inherit its Bundler activation (RUBYOPT=-rbundler/setup, RUBYLIB,
      # GEM_HOME, BUNDLE_GEMFILE pointing at Paneyard's bundle) and break
      # any Ruby project the session works on. Bundler.original_env undoes
      # exactly what Bundler changed, keeping the operator's own PATH,
      # RUBYLIB and BUNDLE_* settings; config/boot.rb sets BUNDLE_GEMFILE
      # before Bundler loads, RAILS_ENV/RACK_ENV are Paneyard's own, and the
      # plugin daemon puts its bundled Ruby (.paneyard/runtime/bin, inside
      # the app) first on PATH.
      def session_env
        env = defined?(Bundler) ? Bundler.original_env : ENV.to_h
        env = env.reject { |key, _| key.start_with?(*PANEYARD_OWN_ENV_PREFIXES) }.except(*PANEYARD_OWN_ENV)
        env.delete("BUNDLE_GEMFILE") if own_gemfile?(env["BUNDLE_GEMFILE"])
        env["PATH"] = without_own_entries(env["PATH"]) if env["PATH"]
        env.except(*HERDR_ENV)
      end

      def without_own_entries(path)
        roots = [ Rails.root.to_s, (File.realpath(Rails.root) rescue nil) ].compact.uniq.map { |root| File.join(root, "") }
        path.split(File::PATH_SEPARATOR).reject { |entry| roots.any? { |root| File.join(File.expand_path(entry), "").start_with?(root) } }
          .join(File::PATH_SEPARATOR)
      end

      def own_gemfile?(path)
        return false if path.blank?

        File.expand_path(path) == File.expand_path("Gemfile", Rails.root) ||
          (File.exist?(path) && File.realpath(path) == File.realpath(File.expand_path("Gemfile", Rails.root)))
      end

      # --- fakes ------------------------------------------------------------

      def fake_mode?
        !fake.nil? || (Sandbox.enabled? && !Sandbox.real_herdr?)
      end

      def fake_backend
        fake || SandboxFake
      end

      def fake_socket_path(name)
        fake.respond_to?(:socket_path) ? fake.socket_path(name) : SandboxFake.socket_path(name)
      end

      # A fake-herdr sandbox's named sessions: script/fake_herdr processes on
      # sockets under the sandbox root.
      module SandboxFake
        module_function

        def dir
          File.join(Sandbox.root, "hs")
        end

        def socket_path(name)
          File.join(dir, "#{name}.sock")
        end

        def start(name, socket_path, log:)
          FileUtils.mkdir_p(dir)
          pid = ::Process.spawn(RbConfig.ruby, Rails.root.join("script/fake_herdr").to_s, socket_path,
            in: File::NULL, out: [ log, "a" ], err: [ :child, :out ], pgroup: true)
          ::Process.detach(pid)
          File.write(File.join(dir, "#{name}.pid"), pid.to_s)
        end

        def stop(name, socket_path)
          pid_file = File.join(dir, "#{name}.pid")
          pid = File.read(pid_file).to_i if File.exist?(pid_file)
          ::Process.kill("TERM", pid) if pid&.positive?
        rescue Errno::ESRCH, Errno::EPERM
          nil
        ensure
          FileUtils.rm_f([ pid_file, socket_path ].compact)
        end
      end
    end
  end
end
