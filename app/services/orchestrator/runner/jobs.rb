require "fileutils"

module Orchestrator
  module Runner
    # A multi-repository job's directory (docs/multi-repository.md): one
    # directory with a linked worktree of each of the workspace's
    # repositories at <job directory>/<name>, each on the job's branch from
    # that repository's own base, where the agent starts.
    #
    # herdr's worktree.create puts a worktree where herdr's config says and
    # cannot put several side by side, so these are plain `git worktree add`,
    # as the process backend's are, and marked the same way (Process::MARKER)
    # so that removing one is plain git too (Worktrees.remove!), by the same
    # rules as any run worktree. The session's herdr workspace is opened on
    # the directory with workspace.create (Runner::Local#provision_job).
    #
    # The directory is beside the primary repository:
    # <its parent>/.paneyard-jobs/<its directory name>/<branch>, so a job
    # reopened on its branch comes back at the same path. Once its last
    # worktree is removed the empty directory goes too.
    module Jobs
      class Error < Runner::Error; end

      DIR = ".paneyard-jobs".freeze

      module_function

      def root_for(primary_repository, branch)
        repository = Pathname(primary_repository).realpath
        File.join(repository.dirname.to_s, DIR, repository.basename.to_s, branch.tr("/", "-"))
      end

      # `repositories`: [{ "name", "repository_path", "branch", "base_branch",
      # "expected_base_sha"? }], primary first. `current_job_root`: where the
      # job's directory was, for a retried or reopened launch; its worktrees
      # still there are reused. Returns { "job_root", "repositories" =>
      # [{ "name", "repository_path", "target_root", "branch", "base_sha",
      # "reused" }] }, base_sha nil when reused or on an existing branch.
      def provision!(repositories:, current_job_root: nil)
        repositories = repositories.map { |repository| repository.to_h.transform_keys(&:to_s) }
        raise Error, "a job needs at least one repository" if repositories.empty?

        names = repositories.map { |repository| repository.fetch("name").to_s }
        bad = names.reject { |name| name.match?(/\A(?!\.\.?\z)[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/) }
        raise Error, "not repository names: #{bad.join(', ')}" if bad.any?
        raise Error, "repository names repeat: #{names.join(', ')}" if names.uniq.size != names.size

        primary = repositories.first
        root = current_job_root.presence && File.directory?(current_job_root.to_s) ? current_job_root.to_s : root_for(primary.fetch("repository_path"), primary.fetch("branch"))
        Sandbox.guard_path!(root, "make a job directory in")
        FileUtils.mkdir_p(root)
        made = []
        provisioned = repositories.map do |repository|
          result = worktree!(root, repository)
          made << result unless result.fetch("reused")
          result
        end
        { "job_root" => root, "repositories" => provisioned }
      rescue Sandbox::Violation => error
        undo(made, root)
        raise Error, error.message
      rescue Runner::Error
        undo(made, root)
        raise
      end

      def worktree!(root, repository)
        name = repository.fetch("name")
        source = Pathname(repository.fetch("repository_path"))
        branch = repository.fetch("branch")
        Sandbox.guard_path!(source, "provision a worktree in")
        raise Error, "#{name}: repository does not exist: #{source}" unless source.directory?

        path = File.join(root, name)
        answer = ->(base_sha, reused) {
          Process.mark_worktree!(path)
          { "name" => name, "repository_path" => source.to_s, "target_root" => path, "branch" => branch,
            "base_sha" => base_sha, "reused" => reused }
        }
        return answer.call(nil, true) if Worktrees.registered?(repository_path: source, path:)
        raise Error, "#{name}: #{path} already exists and is not this job's worktree" if File.exist?(path)

        if Worktrees.branch_exists?(repository_path: source, branch:)
          Worktrees.git!(source, "worktree", "add", path, branch)
          return answer.call(nil, false)
        end

        problem = Worktrees.base_branch_problem(source, repository.fetch("base_branch"))
        raise Error, "#{name}: base branch `#{repository.fetch('base_branch')}`: #{problem.fetch('message')}" if problem

        base = Worktrees.expected_base!(source, repository.fetch("base_branch"), repository["expected_base_sha"])
        Worktrees.git!(source, "worktree", "add", "-b", branch, path, base)
        answer.call(Worktrees.git!(Pathname(path), "rev-parse", "HEAD").strip, false)
      end

      # A launch that failed part way leaves nothing it made: the worktrees
      # it added (the branches stay, as removal always leaves them) and the
      # directory if that is then empty.
      def undo(made, root)
        made.each do |result|
          Worktrees.git!(Pathname(result.fetch("repository_path")), "worktree", "remove", "--force", result.fetch("target_root"))
        rescue Runner::Error
          nil
        end
        remove_empty(root) if root
      end

      # After a job's worktree is removed: its directory goes once empty.
      def worktree_removed(path)
        root = File.dirname(path.to_s)
        remove_empty(root) if job_root?(root)
      end

      def job_root?(path)
        File.basename(File.dirname(File.dirname(path.to_s))) == DIR
      end

      def remove_empty(root)
        Dir.rmdir(root) if File.directory?(root) && Dir.empty?(root)
      rescue SystemCallError
        nil
      end
    end
  end
end
