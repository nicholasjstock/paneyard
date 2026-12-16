require "fileutils"
require "json"
require "open3"
require "securerandom"
require "socket"

module Orchestrator
  module Runner
    # A command session (docs/operating.md, "Command sessions"): any command
    # run in a checkout of the workspace at a commit, with no agent and no
    # herdr, under the process backend's machinery -- detached, in a process
    # group of its own, outliving a restart of this process.
    #
    #   checkout   `git clone --shared` of the repository, detached at the
    #              commit `ref` names there, else at what `git fetch origin
    #              <ref>` brings (a pull request's refs/pull/N/head). It is
    #              the session's own, inside its directory: nothing in the
    #              repository changes, there is no branch, and nothing merges
    #              back. It is removed when the session ends.
    #   process    script/command_session runs `sh -c <command>` there, stdout
    #              and stderr into output.log, ends it at its timeout and
    #              writes exit.json; SIGTERM to its group stops it (stop).
    #   out        out/, given to the command as $PANEYARD_OUT, for result
    #              files; with a port, $PORT is a free one.
    #   scratch    the job's scratch folder (Scratch), its TMPDIR and
    #              $PANEYARD_SCRATCH, removed with the checkout; stopping it
    #              also stops what it left running outside its group
    #              (Leftovers).
    #
    # Everything is in <runtime_root>/command-sessions/<key>, kept after the
    # session ends: its log and out files stay readable. Its herdr-shaped ids
    # are all "command//<key>", which Runner::Local routes by.
    module Command
      class Error < Runner::Error; end

      module_function

      PREFIX = "command//".freeze
      SESSIONS_DIR = "command-sessions".freeze
      KEY = /\A[A-Za-z0-9._-]+\z/
      OUT_ENV = "PANEYARD_OUT".freeze
      LOG = "output.log".freeze
      STOP_WAIT_SECONDS = 15
      POLL_SECONDS = 0.1
      LOG_TAIL_LINES = 60
      MAX_OUT_FILES = 200
      MAX_FILE_BYTES = 1_000_000
      LINES_PER_READ = 500

      def own?(id)
        id.to_s.start_with?(PREFIX)
      end

      def session_dir(runtime_root, id)
        key = id.to_s.delete_prefix(PREFIX)
        raise Error, "not a command session id: #{id.inspect}" unless own?(id) && key.match?(KEY)

        File.join(runtime_root.to_s, SESSIONS_DIR, key)
      end

      # Checks the commit out and starts the command. `spec`: run_id, label,
      # repository_path, ref, command, env ({ name => value }), port (true for
      # a free one in $PORT), timeout_seconds. Returns { "id", "pid",
      # "target_root", "commit", "port", "out_dir", "log_path" }.
      def start(spec, runtime_root:)
        spec = spec.to_h.symbolize_keys
        repository = Pathname(spec.fetch(:repository_path))
        Sandbox.guard_path!(repository, "check out a command session from")
        raise Error, "Repository does not exist: #{repository}" unless repository.directory?

        id = "#{PREFIX}#{spec.fetch(:label).to_s.gsub(/[^A-Za-z0-9._-]/, '-').first(60)}-#{SecureRandom.hex(3)}"
        dir = session_dir(runtime_root, id)
        checkout = File.join(dir, "checkout")
        out = File.join(dir, "out")
        FileUtils.mkdir_p(out)
        commits = nil
        if spec[:repositories].present?
          commits = check_out_each!(spec[:repositories], checkout)
          commit = commits.values.first
        else
          commit = check_out!(repository, checkout, spec.fetch(:ref))
        end
        port = free_port if spec[:port]
        launch = { "command" => spec.fetch(:command), "cwd" => checkout, "timeout_seconds" => spec[:timeout_seconds],
                   "commit" => commit, "port" => port, "run_id" => spec[:run_id] }
        write_private(File.join(dir, "launch.json"), JSON.generate(launch))
        scratch = Scratch.env(Scratch.create!(runtime_root, spec[:run_id])) if spec[:run_id].present?
        env = environment(spec[:env]).merge(OUT_ENV => out, **scratch.to_h, **(port ? { "PORT" => port.to_s } : {}))
        pid = ::Process.spawn(env, RbConfig.ruby, Rails.root.join("script", "command_session").to_s, dir,
          unsetenv_others: true, pgroup: true, chdir: checkout, in: File::NULL,
          out: [ File.join(dir, "supervisor.log"), "a" ], err: [ File.join(dir, "supervisor.log"), "a" ])
        ::Process.detach(pid)
        File.write(File.join(dir, "pid"), "#{pid}\n")
        { "id" => id, "pid" => pid, "target_root" => checkout, "commit" => commit, "port" => port, "out_dir" => out,
          "log_path" => File.join(dir, LOG), **(commits ? { "commits" => commits } : {}) }
      rescue Sandbox::Violation, SystemCallError => error
        FileUtils.rm_rf(checkout) if checkout
        raise Error, error.message
      rescue Runner::Error
        FileUtils.rm_rf(checkout) if checkout
        raise
      end

      # The commit `ref` names: in the repository itself (a branch, tag or
      # commit it has), else fetched from its origin into the clone only (a
      # pull request head, a branch only origin has).
      def check_out!(repository, checkout, ref)
        raise Error, "ref #{ref.inspect} is not a git ref or commit" unless ref.to_s.match?(REF)

        Worktrees.git!(repository, "clone", "--shared", "--no-checkout", "--quiet", repository.to_s, checkout)
        commit = resolve(repository, ref) || fetch!(repository, checkout, ref)
        Worktrees.git!(Pathname(checkout), "checkout", "--quiet", "--detach", commit)
        commit
      end

      # Several repositories (`repositories`: [{ "name", "repository_path",
      # "ref" }], primary first): each checked out as check_out! does, at
      # <checkout>/<name>, so a check can run one repository's tests against
      # another's checkout. Returns { name => commit }.
      def check_out_each!(repositories, checkout)
        FileUtils.mkdir_p(checkout)
        repositories.to_h do |repository|
          repository = repository.to_h.transform_keys(&:to_s)
          name = repository.fetch("name").to_s
          raise Error, "#{name.inspect} is not a repository name" unless name.match?(/\A(?!\.\.?\z)[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/)

          source = Pathname(repository.fetch("repository_path"))
          Sandbox.guard_path!(source, "check out a command session from")
          raise Error, "#{name}: repository does not exist: #{source}" unless source.directory?

          [ name, check_out!(source, File.join(checkout, name), repository.fetch("ref")) ]
        end
      end

      # Never a flag, never `..`.
      REF = %r{\A(?!.*\.\.)[A-Za-z0-9_][A-Za-z0-9._/@^~+-]*\z}

      def resolve(repository, ref)
        output, _error, status = Open3.capture3("git", "-C", repository.to_s, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}")
        status.success? ? output.strip : nil
      end

      def fetch!(repository, checkout, ref)
        origin = Worktrees.origin_url(repository)
        Sandbox.guard_git_remote!(File.directory?(origin) ? origin : nil)
        Worktrees.git!(Pathname(checkout), "fetch", "--quiet", "--no-tags", origin, ref)
        Worktrees.git!(Pathname(checkout), "rev-parse", "--verify", "FETCH_HEAD^{commit}").strip
      rescue Runner::Error => error
        raise Error, "ref #{ref} is not in #{repository} and could not be fetched from its origin: #{error.message}"
      end

      def free_port
        server = TCPServer.new("127.0.0.1", 0)
        server.addr[1]
      ensure
        server&.close
      end

      # The operator's own environment, as an agent's process session gets it
      # (Runner::Process.environment), with a UTF-8 locale when it names none
      # (Locale), and the caller's on top.
      def environment(extra)
        env = Locale.for(ShellEnvironment.for(HerdrSessions.session_env))
        env.merge(extra.to_h.to_h { |key, value| [ key.to_s, value.to_s ] })
      end

      def write_private(path, content)
        File.write(path, content)
        File.chmod(0o600, path)
      end

      # { "running", "exit" ({ "status", "signal", "reason", "at" }, nil
      # while it runs or when it ended without saying), "commit", "port",
      # "log_tail", "log_bytes", "out_dir", "out_files" ([{ "path", "bytes" }])
      # }, or nil when there is no such session here.
      def state(runtime_root, id)
        dir = session_dir(runtime_root, id)
        return nil unless File.directory?(dir)

        launch = read_json(File.join(dir, "launch.json")) || {}
        exit = read_json(File.join(dir, "exit.json"))
        pid = File.read(File.join(dir, "pid")).to_i rescue 0
        log = File.join(dir, LOG)
        { "running" => exit.nil? && pid.positive? && alive?(pid), "exit" => exit, "commit" => launch["commit"],
          "port" => launch["port"], "log_tail" => log_lines(dir).last(LOG_TAIL_LINES).join("\n"),
          "log_bytes" => (File.size(log) if File.exist?(log)), "out_dir" => File.join(dir, "out"), "out_files" => out_files(dir) }
      end

      def out_files(dir)
        out = File.join(dir, "out")
        Dir.glob("**/*", File::FNM_DOTMATCH, base: out).reject { |path| File.basename(path).in?(%w[. ..]) }
          .select { |path| File.file?(File.join(out, path)) }.sort.first(MAX_OUT_FILES)
          .map { |path| { "path" => path, "bytes" => File.size(File.join(out, path)) } }
      end

      # One out file, or the log ("output.log" outside out/ is the log):
      # { "path", "bytes", "content", "truncated" }, at most MAX_FILE_BYTES,
      # and "encoding" "base64" when it is not UTF-8 text.
      def read_file(runtime_root, id, path:)
        dir = session_dir(runtime_root, id)
        out = File.join(dir, "out")
        full = File.expand_path(path.to_s, out)
        unless full.start_with?(File.join(out, "")) && File.file?(full) && File.realpath(full).start_with?(File.join(File.realpath(out), ""))
          raise Error, "no out file #{path.to_s.inspect} in command session #{id}"
        end

        content = File.binread(full, MAX_FILE_BYTES)
        text = content.dup.force_encoding(Encoding::UTF_8)
        answer = { "path" => path.to_s, "bytes" => File.size(full), "truncated" => File.size(full) > MAX_FILE_BYTES }
        text.valid_encoding? ? answer.merge("content" => text) : answer.merge("content" => [ content ].pack("m0"), "encoding" => "base64")
      end

      # `paneyard attach`'s live view, as Process.transcript answers it: the
      # log's lines from `from` on (negative: the last -from).
      def transcript(runtime_root, id, from:)
        dir = session_dir(runtime_root, id)
        return nil unless File.directory?(dir)

        lines = log_lines(dir)
        from = from.to_i.negative? ? [ lines.size + from.to_i, 0 ].max : [ from.to_i, lines.size ].min
        taken = lines[from, LINES_PER_READ] || []
        running = state(runtime_root, id)["running"]
        { "from" => from, "next" => from + taken.size, "lines" => taken, "agent_status" => running ? "running" : "ended",
          "exited" => !running }
      end

      def snapshot(runtime_root, id, lines:)
        dir = session_dir(runtime_root, id)
        File.directory?(dir) ? log_lines(dir).last(lines).join("\n") : nil
      end

      def log_lines(dir)
        path = File.join(dir, LOG)
        return [] unless File.exist?(path)

        File.foreach(path).map { |line| line.chomp.scrub }
      end

      # Stops the command's whole process group, if it still runs: SIGTERM,
      # then SIGKILL to whatever is left after STOP_WAIT_SECONDS; then what
      # it left running outside the group (Leftovers). Its checkout and
      # scratch folder go; its directory, log and out files stay. Returns
      # what Leftovers stopped, [{ "pid", "command" }].
      def stop(runtime_root, id)
        dir = session_dir(runtime_root, id)
        pid = File.read(File.join(dir, "pid")).to_i rescue 0
        begin
          if pid.positive? && group_alive?(pid) && Sandbox.allows_signal?(pid)
            ::Process.kill("TERM", -pid)
            deadline = monotonic + STOP_WAIT_SECONDS
            sleep POLL_SECONDS while group_alive?(pid) && monotonic < deadline
            ::Process.kill("KILL", -pid) if group_alive?(pid)
          end
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        run_id = read_json(File.join(dir, "launch.json"))&.fetch("run_id", nil)
        stopped = run_id ? Leftovers.stop!(scratch: Scratch.existing(runtime_root, run_id), paths: [ File.join(dir, "checkout") ]) : []
        FileUtils.rm_rf(File.join(dir, "checkout"))
        Scratch.remove(runtime_root, run_id) if run_id
        stopped
      end

      def group_alive?(pid)
        ::Process.kill(0, -pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      def alive?(pid)
        ::Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      def read_json(path)
        File.exist?(path) ? JSON.parse(File.read(path)) : nil
      rescue JSON::ParserError
        nil
      end

      def monotonic
        ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      end
    end
  end
end
