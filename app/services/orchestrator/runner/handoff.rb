require "digest"
require "fileutils"
require "open3"

module Orchestrator
  module Runner
    # A local handoff, on the runner's machine: an unattended job ending
    # itself (job_finished under finishPolicy local_handoff) with neither a
    # push nor a merge. What makes that safe is that nothing is left only in
    # the worktree:
    #
    #   - the candidate is the run branch's tip, which removing a worktree
    #     never deletes; the worktree's HEAD has to be that tip;
    #   - result files the caller or agent named as artifacts -- tracked,
    #     untracked or ignored by git -- are copied beside the run's runtime
    #     files (<runtime root>/<run>/artifacts/<relative path>), with sizes
    #     and SHA-256s, before anything is closed;
    #   - any other uncommitted change refuses the handoff while the session
    #     can still act on it; anything else left (ignored build output, say)
    #     keeps the worktree instead of removing it (Worktrees.release).
    module Handoff
      class Error < Runner::Error; end

      module_function

      MAX_ARTIFACT_FILES = 1_000
      MAX_ARTIFACT_BYTES = 512 * 1024 * 1024

      def artifacts_dir(runtime_root, run_id)
        File.join(runtime_root.to_s, Attachments.sanitize_run_id(run_id), "artifacts")
      end

      # Checks the handoff can be taken and saves the artifacts. Returns
      # { "commit", "branch", "base_branch", "merge_base", "commits_ahead",
      # "artifacts" => [{ "path", "saved_to", "bytes", "sha256" }],
      # "artifacts_dir" }.
      def prepare(runtime_root:, run_id:, repository_path:, path:, branch:, base_branch:, artifacts:)
        commit = verify!(repository_path:, path:, branch:, artifacts:)
        repository = Pathname(repository_path)
        merge_base = git(repository, "merge-base", "refs/heads/#{branch}", "refs/heads/#{base_branch}")&.strip
        ahead = merge_base.present? ? git(repository, "rev-list", "--count", "#{merge_base}..refs/heads/#{branch}").to_i : nil
        target = artifacts_dir(runtime_root, run_id)
        {
          "commit" => commit, "branch" => branch, "base_branch" => base_branch, "merge_base" => merge_base,
          "commits_ahead" => ahead, "artifacts" => save_artifacts(path, artifacts, target), "artifacts_dir" => target
        }
      end

      # The worktree is the run's, on its branch at `commit` (when given),
      # and holds no uncommitted change outside `artifacts`. Returns the
      # branch tip.
      def verify!(repository_path:, path:, branch:, artifacts:, commit: nil)
        Sandbox.guard_path!(repository_path, "hand off a worktree of")
        Sandbox.guard_path!(path, "hand off")
        raise Error, "Not a managed linked worktree" unless Worktrees.registered?(repository_path:, path:)
        raise Error, "Run branch does not exist" unless Worktrees.branch_exists?(repository_path:, branch:)

        tip = git!(Pathname(repository_path), "rev-parse", "refs/heads/#{branch}").strip
        head = git!(Pathname(path), "rev-parse", "HEAD").strip
        raise Error, "The worktree's HEAD (#{head.first(12)}) is not the tip of #{branch} (#{tip.first(12)}); check out #{branch} at its tip" if head != tip
        if commit.present? && !tip.start_with?(commit.to_s)
          raise Error, "#{branch} moved from the handed-off commit #{commit.to_s.first(12)} to #{tip.first(12)}; call job_finished again"
        end

        dirty = uncommitted(path, artifacts)
        if dirty.any?
          raise Error, "Uncommitted changes would be left behind: #{dirty.first(20).join(', ')}#{' ...' if dirty.size > 20}. " \
            "Commit them, list them as artifacts, or remove what is scratch, then call job_finished again"
        end
        tip
      rescue Sandbox::Violation => error
        raise Error, error.message
      end

      # Modified, staged or untracked paths (not ignored ones) that no
      # artifact pattern covers.
      def uncommitted(path, artifacts)
        porcelain(path, "--untracked-files=all").reject { |file| covered?(file, artifacts) }
      end

      # Everything still in the worktree that is not in the commit or saved:
      # uncommitted, untracked and ignored paths outside the artifacts.
      def leftovers(path, artifacts)
        porcelain(path, "--untracked-files=all", "--ignored").reject { |file| covered?(file, artifacts) }
      end

      # Whether the worktree holds nothing but its commit and artifact files
      # identical to their saved copies (`saved`: { relative path => sha256 }).
      def only_saved_artifacts?(path, artifacts, saved)
        return false if leftovers(path, artifacts).any?

        root = File.realpath(path.to_s)
        artifact_files = porcelain(path, "--untracked-files=all", "--ignored").flat_map { |file| expand(root, file) }
        artifact_files.all? do |file|
          absolute = File.join(root, file)
          File.file?(absolute) && saved[file] == Digest::SHA256.file(absolute).hexdigest
        end
      end

      def porcelain(path, *args)
        output = git!(Pathname(path), "status", "--porcelain=v1", "-z", *args)
        entries = output.split("\0")
        files = []
        until entries.empty?
          entry = entries.shift
          status, file = entry[0, 2], entry[3..]
          entries.shift if status.include?("R") || status.include?("C") # the rename's source
          files << file.to_s.delete_suffix("/")
        end
        files.reject(&:empty?)
      end

      def covered?(file, artifacts)
        artifacts.any? do |pattern|
          pattern = pattern.delete_suffix("/")
          File.fnmatch?(pattern, file, File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB) ||
            file.start_with?("#{pattern}/") || pattern.start_with?("#{file}/")
        end
      end

      # Copies each file the patterns match (directories whole) under
      # `target`, refreshing earlier copies. A pattern that matches nothing
      # refuses the handoff: an artifact the caller needs must exist.
      def save_artifacts(path, artifacts, target)
        root = File.realpath(path.to_s)
        files = artifacts.flat_map do |pattern|
          matched = Dir.glob(pattern, File::FNM_DOTMATCH | File::FNM_EXTGLOB, base: root).reject { |file| File.basename(file).in?([ ".", ".." ]) }
          raise Error, "Artifact #{pattern.inspect} matches nothing in the worktree" if matched.empty?

          matched.flat_map { |file| expand(root, file) }
        end.uniq
        raise Error, "More than #{MAX_ARTIFACT_FILES} artifact files" if files.size > MAX_ARTIFACT_FILES

        total = 0
        files.map do |file|
          source = File.join(root, file)
          # realdirpath, not realpath: a link out of the worktree is refused as
          # one even if its target is not there (macOS has no /etc/hostname).
          real = File.realdirpath(source)
          raise Error, "Artifact #{file} resolves outside the worktree" unless real.start_with?("#{root}/")

          total += File.size(real)
          raise Error, "Artifacts exceed #{MAX_ARTIFACT_BYTES / 1024 / 1024} MB" if total > MAX_ARTIFACT_BYTES

          destination = File.join(target, file)
          FileUtils.mkdir_p(File.dirname(destination))
          FileUtils.cp(real, destination)
          { "path" => file, "saved_to" => destination, "bytes" => File.size(destination), "sha256" => Digest::SHA256.file(destination).hexdigest }
        end
      rescue SystemCallError => error
        raise Error, "could not save the artifacts: #{error.message}"
      end

      def expand(root, file)
        absolute = File.join(root, file)
        return [ file ] unless File.directory?(absolute)

        Dir.glob("**/*", File::FNM_DOTMATCH, base: absolute)
          .reject { |child| File.basename(child).in?([ ".", ".." ]) || File.directory?(File.join(absolute, child)) }
          .map { |child| File.join(file, child) }
      end

      def git(root, *args)
        output, _error, status = Open3.capture3("git", "-C", root.to_s, *args)
        status.success? ? output : nil
      end

      def git!(root, *args)
        output, error, status = Open3.capture3("git", "-C", root.to_s, *args)
        return output if status.success?

        raise Error, "git #{args.join(' ')} failed in #{root}: #{error.presence || output}"
      end
    end
  end
end
