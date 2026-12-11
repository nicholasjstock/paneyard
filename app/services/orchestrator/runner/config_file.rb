require "fileutils"
require "digest"
require "securerandom"
require "tmpdir"

module Orchestrator
  module Runner
    # Replaces an agent CLI's own config file (ClaudeTrust, CodexTrust) in one
    # rename, so the CLI never reads it half written, keeping its mode: these
    # files can hold credentials, and some are kept 0600.
    module ConfigFile
      module_function

      # Reads the file (nil when there is none), yields its text, and writes
      # what the block returns (nothing when it returns nil), holding a lock
      # on that path throughout. Two sessions launched at once each mark
      # their own folder in the same ~/.claude.json, from threads of one
      # process: unlocked (and sharing one temporary name), the second write
      # can drop the first's mark, and that claude then sits at its
      # folder-trust prompt, as the first of two shared-session jobs did in a
      # paid smoke run. The lock lives in the
      # temporary directory, not beside the CLI's config.
      def update!(path)
        path = File.expand_path(path)
        FileUtils.mkdir_p(File.dirname(path))
        lock_path = File.join(Dir.tmpdir, "paneyard-config-#{Digest::SHA256.hexdigest(path)[0, 16]}.lock")
        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          content = yield(File.exist?(path) ? File.read(path) : nil)
          replace!(path, content) if content
          !content.nil?
        end
      end

      def replace!(path, content)
        FileUtils.mkdir_p(File.dirname(path))
        tmp = "#{path}.paneyard-#{::Process.pid}-#{SecureRandom.hex(4)}.tmp"
        File.write(tmp, content)
        File.chmod(File.stat(path).mode & 0o7777, tmp) if File.exist?(path)
        File.rename(tmp, path)
      ensure
        FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
      end
    end
  end
end
