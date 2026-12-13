require "open3"

module Orchestrator
  module Runner
    # Stops what a job left running once it has ended: a dev server, puma, a
    # background test run, started from the agent's shell and detached from
    # its CLI's process group, so stopping the CLI did not stop it.
    #
    # A process is the job's, and stopped, when it is this user's, is not
    # this process or one of its ancestors, and
    #
    #   - its environment has the job's PANEYARD_SCRATCH (Scratch), which
    #     everything the job started inherits and nothing else has; or
    #   - its cwd is in the job's scratch folder; or
    #   - its cwd is in one of the job's worktrees and it has no terminal;
    #
    # and it is not in `spare_group`, the session's own process group, which
    # ending the session has already signalled (Local#terminate).
    #
    # The terminal rule spares the operator: a shell or server they started in
    # a terminal of their own, cd'd into the worktree, has one. Everything an
    # agent's tool runs in a herdr pane carries PANEYARD_SCRATCH instead.
    #
    # SIGTERM, then SIGKILL to whatever is still there after STOP_WAIT_SECONDS.
    # Returns what it stopped, [{ "pid", "command" }], for the run to say.
    module Leftovers
      STOP_WAIT_SECONDS = 5
      POLL_SECONDS = 0.1
      COMMAND_CHARS = 200

      module_function

      def stop!(scratch:, paths: [], spare_group: nil)
        scratch = real(scratch)
        roots = [ scratch, *Array(paths).filter_map { |path| real(path) } ].compact.uniq.reject { |path| unsafe_root?(path) }
        return [] if roots.empty?

        found = processes.select { |process| job_process?(process, scratch:, roots:) }
        found.reject! { |process| spare_group.to_i.positive? && process[:pgid] == spare_group.to_i }
        found -= ancestors_of_self(processes)
        found.select! { |process| Sandbox.allows_leftover?(process[:pid], process[:scratch]) }
        return [] if found.empty?

        found.each { |process| signal("TERM", process[:pid]) }
        deadline = monotonic + STOP_WAIT_SECONDS
        sleep POLL_SECONDS while found.any? { |process| alive?(process[:pid]) } && monotonic < deadline
        found.each { |process| signal("KILL", process[:pid]) if alive?(process[:pid]) }
        found.map { |process| { "pid" => process[:pid], "command" => process[:command].to_s.first(COMMAND_CHARS) } }
      end

      def job_process?(process, scratch:, roots:)
        return true if scratch && process[:scratch] == scratch

        cwd = process[:cwd] or return false
        return true if scratch && within?(cwd, scratch)

        !process[:tty] && roots.any? { |root| within?(cwd, root) }
      end

      def within?(path, root)
        path == root || path.start_with?(File.join(root, ""))
      end

      # Never `/` or the home directory, whatever a caller passed.
      def unsafe_root?(path)
        path == "/" || path == real(Dir.home)
      end

      def real(path)
        return nil if path.blank?

        File.realpath(path.to_s)
      rescue SystemCallError
        File.expand_path(path.to_s)
      end

      # [{ pid:, ppid:, pgid:, tty:, cwd:, scratch:, command: }] for this user's
      # processes: /proc on Linux, ps and lsof elsewhere (macOS).
      def processes
        File.directory?("/proc/self") ? proc_processes : ps_processes
      end

      def proc_processes
        uid = ::Process.uid
        Dir.children("/proc").grep(/\A\d+\z/).filter_map do |entry|
          dir = "/proc/#{entry}"
          next unless File.stat(dir).uid == uid

          # The fields after the command's closing parenthesis: state, ppid,
          # pgrp, session, tty_nr.
          fields = File.read("#{dir}/stat").rpartition(")").last.split
          cwd = File.readlink("#{dir}/cwd").delete_suffix(" (deleted)") rescue nil
          environ = File.binread("#{dir}/environ").split("\0") rescue []
          scratch = environ.find { |pair| pair.start_with?("#{Scratch::ENV_NAME}=") }&.split("=", 2)&.last
          { pid: entry.to_i, ppid: fields[1].to_i, pgid: fields[2].to_i, tty: fields[4].to_i != 0, cwd:, scratch:,
            command: (File.binread("#{dir}/cmdline").tr("\0", " ").strip rescue "") }
        rescue SystemCallError
          nil
        end
      end

      # `ps -E` appends a process's environment to its command, for this
      # user's own processes; lsof gives every process's cwd.
      def ps_processes
        listing, _error, status = Open3.capture3("ps", "-E", "-ww", "-U", ::Process.uid.to_s, "-o", "pid=,ppid=,pgid=,tty=,command=")
        return [] unless status.success?

        cwds = lsof_cwds
        listing.lines.filter_map do |line|
          pid, ppid, pgid, tty, command = line.strip.split(/\s+/, 5)
          next unless pid.to_s.match?(/\A\d+\z/)

          scratch = command.to_s[/(?:\A|\s)#{Scratch::ENV_NAME}=(\S+)/o, 1]
          { pid: pid.to_i, ppid: ppid.to_i, pgid: pgid.to_i, tty: !tty.to_s.match?(/\A(\?\?|-|\?)\z/), cwd: cwds[pid.to_i], scratch:,
            command: command.to_s.split(/\s+\w+=/).first }
        end
      rescue SystemCallError
        []
      end

      def lsof_cwds
        output, _error, _status = Open3.capture3("lsof", "-a", "-u", ::Process.uid.to_s, "-d", "cwd", "-Fpn")
        pid = nil
        output.lines.each_with_object({}) do |line, cwds|
          case line[0]
          when "p" then pid = line[1..].to_i
          when "n" then cwds[pid] = line[1..].chomp if pid
          end
        end
      rescue SystemCallError
        {}
      end

      def ancestors_of_self(list)
        parents = list.to_h { |process| [ process[:pid], process[:ppid] ] }
        mine = []
        pid = ::Process.pid
        while pid && pid > 1 && !mine.include?(pid)
          mine << pid
          pid = parents[pid]
        end
        list.select { |process| mine.include?(process[:pid]) }
      end

      def signal(name, pid)
        ::Process.kill(name, pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      def alive?(pid)
        ::Process.kill(0, pid)
        !zombie?(pid)
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      # A zombie (exited, not yet reaped by its parent) counts as gone.
      def zombie?(pid)
        state =
          if File.directory?("/proc/self")
            File.read("/proc/#{pid}/stat").rpartition(")").last.strip
          else
            Open3.capture2("ps", "-o", "stat=", "-p", pid.to_s).first.strip
          end
        state.start_with?("Z")
      rescue SystemCallError
        false
      end

      def monotonic
        ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      end
    end
  end
end
