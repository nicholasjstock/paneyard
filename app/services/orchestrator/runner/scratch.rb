require "fileutils"

module Orchestrator
  module Runner
    # A job's own scratch folder: <runtime_root>/scratch/<run id>, given to
    # its agent or command as TMPDIR and PANEYARD_SCRATCH, so it never has to
    # put scratch files in its worktree or a shared /tmp, or clean them up.
    # Short on purpose: a Unix socket made in TMPDIR (tmux, a test server)
    # must fit ~104 bytes. Its path is a realpath, so it compares equal to a
    # process's cwd on macOS too (/var is /private/var).
    #
    # It goes when the job is done with, by the worktree's rules: with the
    # worktree when WorktreeJanitor removes it, and kept while a kept worktree
    # is; a command session's goes when its checkout does (Command.stop).
    # PANEYARD_SCRATCH is also how Leftovers knows the job's processes.
    module Scratch
      DIR = "scratch".freeze
      ENV_NAME = "PANEYARD_SCRATCH".freeze
      # The job's brief files (queue_run's files), in its scratch folder.
      BRIEF_DIR = "brief".freeze
      BRIEF_ENV_NAME = "PANEYARD_BRIEF_DIR".freeze

      module_function

      def path(runtime_root, run_id)
        File.join(runtime_root.to_s, DIR, Attachments.sanitize_run_id(run_id))
      end

      # Makes it (private to this user) and returns its realpath.
      def create!(runtime_root, run_id)
        dir = path(runtime_root, run_id)
        FileUtils.mkdir_p(dir, mode: 0o700)
        File.realpath(dir)
      end

      # Its realpath when it exists, else its path.
      def existing(runtime_root, run_id)
        dir = path(runtime_root, run_id)
        File.directory?(dir) ? File.realpath(dir) : dir
      end

      def remove(runtime_root, run_id)
        FileUtils.rm_rf(path(runtime_root, run_id))
        nil
      end

      # Writes { name => content } as the job's brief folder, replacing what
      # was there (rm_rf removes a link left in its place, not its target),
      # and returns its path. The names were checked when the run was queued
      # (Orchestrator::BriefFiles); one that would leave the folder is refused
      # here too.
      def write_brief(runtime_root, run_id, files)
        dir = File.join(create!(runtime_root, run_id), BRIEF_DIR)
        FileUtils.rm_rf(dir)
        Dir.mkdir(dir, 0o700)
        files.each do |name, content|
          path = File.expand_path(name.to_s, dir)
          raise Error, "brief file #{name.to_s.inspect} is outside the brief folder" unless path.start_with?("#{dir}/")

          FileUtils.mkdir_p(File.dirname(path))
          File.binwrite(path, content)
        end
        dir
      end

      # brief_dir: what write_brief returned, for a job with brief files.
      def env(dir, brief_dir: nil)
        { "TMPDIR" => dir, ENV_NAME => dir, BRIEF_ENV_NAME => brief_dir }.compact
      end
    end
  end
end
