require "open3"
require "shellwords"
require "timeout"
require "uri"

module Orchestrator
  module Runner
    # Run worktrees on the runner's machine. herdr makes and removes them
    # (worktree.create puts each where the operator's herdr config says, and
    # opens it as the run's herdr workspace; worktree.remove takes it away);
    # this module decides, with git, whether a removal is safe. Which worktree
    # belongs to which run, and whether that run's session is over, is the
    # orchestrator's knowledge (Orchestrator::GitWorktree,
    # Orchestrator::WorktreeJanitor): this only acts on the paths it is given,
    # never on whatever else `git worktree list` shows.
    #
    # Three rules make removal safe to run unattended:
    #
    #   * never the repository's own checkout, or anything that is not a linked
    #     worktree of it. herdr refuses a primary checkout too
    #     (not_linked_worktree); this does not rely on that.
    #   * never a dirty worktree, unless forced. Uncommitted work in a failed
    #     run is exactly the work an operator is most likely to want back, so
    #     `force` is reserved for the operator's explicit per-run button.
    #   * only work that is saved: HEAD already in the run's own base branch,
    #     or on a remote branch.
    #
    # And removing a worktree never deletes its branch.
    module Worktrees
      class Error < Runner::Error; end
      module_function

      # A worktree of `repository_path` on `branch`, from `base_branch` (a
      # local branch, whatever the repository has checked out), made and
      # opened by herdr. When `current_target_root` already is a worktree of
      # the repository (a retried launch, or a reopened run whose worktree was
      # kept), herdr reopens it instead.
      #
      # When `branch` already exists (a reopened run whose worktree was
      # removed), the worktree is made on it as it is, and base_branch plays no
      # part: herdr's worktree.create checks an existing branch out at its own
      # commit, ignoring `base` (confirmed live on herdr 0.7.5, with and
      # without a base), so the run's committed work comes back and a base
      # branch deleted since does not matter. herdr picks the path from the
      # branch name, so the worktree normally comes back where it was.
      #
      # Returns { "repository_path", "target_root", "branch", "base_sha",
      # "reused", "workspace_id", "tab_id", "pane_id" }: the herdr workspace
      # and its root pane, which becomes the agent's. base_sha is nil when
      # reused, or when the branch already existed.
      #
      # `expected_base_sha` (a local handoff's successor) starts a new branch
      # at that commit rather than at base_branch's tip, and only when the
      # commit is in base_branch, so it is the candidate that was handed off.
      def provision!(repository_path:, branch:, base_branch:, label:, current_target_root: nil, expected_base_sha: nil)
        repository = Pathname(repository_path)
        Sandbox.guard_path!(repository, "provision a worktree in")
        raise Error, "Repository does not exist: #{repository}" unless repository.directory?

        if current_target_root.present? && registered?(repository_path: repository, path: current_target_root)
          opened = Herdr.worktree_open(cwd: repository.to_s, path: current_target_root.to_s, label:, focus: false)
          return provisioned(repository, opened, branch:, base_sha: nil, reused: true)
        end

        if local_branch?(repository, branch)
          created = Herdr.worktree_create(cwd: repository.to_s, branch:, base: nil, label:, focus: false)
          return provisioned(repository, created, branch:, base_sha: nil, reused: false)
        end

        problem = base_branch_problem(repository, base_branch)
        raise Error, "Base branch `#{base_branch}`: #{problem.fetch('message')}" if problem

        base = expected_base!(repository, base_branch, expected_base_sha)
        created = Herdr.worktree_create(cwd: repository.to_s, branch:, base:, label:, focus: false)
        path = created.dig("worktree", "path")
        provisioned(repository, created, branch:, base_sha: path && git!(Pathname(path), "rev-parse", "HEAD").strip, reused: false)
      rescue Sandbox::Violation => error
        raise Error, error.message
      rescue Herdr::Error => error
        raise Error, "herdr could not create the worktree: #{error.message}"
      end

      # The ref a new run branch starts from: base_branch, or the handed-off
      # commit, which has to be in it.
      def expected_base!(repository, base_branch, expected_base_sha)
        return base_branch if expected_base_sha.blank?
        raise Error, "expected base commit #{expected_base_sha.inspect} is not a commit id" unless expected_base_sha.to_s.match?(/\A\h{7,64}\z/)

        commit = git!(repository, "rev-parse", "--verify", "--quiet", "#{expected_base_sha}^{commit}").strip
        unless git_success?(repository, "merge-base", "--is-ancestor", commit, "refs/heads/#{base_branch}")
          raise Error, "expected base commit #{expected_base_sha} is not in `#{base_branch}` any more; the handed-off candidate was rewritten"
        end
        commit
      rescue Error => error
        raise if error.message.start_with?("expected base commit")

        raise Error, "expected base commit #{expected_base_sha} is not in #{repository}"
      end

      def provisioned(repository, herdr_result, branch:, base_sha:, reused:)
        workspace = herdr_result.fetch("workspace")
        root_pane = herdr_result["root_pane"] || first_pane(workspace.fetch("workspace_id"))
        {
          "repository_path" => repository.to_s, "target_root" => herdr_result.dig("worktree", "path"),
          "branch" => herdr_result.dig("worktree", "branch").presence || branch, "base_sha" => base_sha, "reused" => reused,
          "workspace_id" => workspace.fetch("workspace_id"), "tab_id" => root_pane.fetch("tab_id"),
          "pane_id" => root_pane.fetch("pane_id")
        }
      end

      # worktree.open answers with the workspace only; its first pane is the
      # one a reopened workspace starts with.
      def first_pane(workspace_id)
        Herdr.pane_list(workspace_id:).first || raise(Error, "herdr opened workspace #{workspace_id} with no pane")
      end

      # nil when a run can start from `branch` in `repository`, else
      # { "code", "message" } with how to fix it. A local branch is required:
      # herdr creates the run's branch from it, and the run merges back into it.
      def base_branch_problem(repository, branch)
        repository = Pathname(repository)
        unless GitRef.branch?(branch)
          return problem("base_branch_invalid", "#{branch.to_s.inspect} is not a valid branch name.")
        end
        return nil if local_branch?(repository, branch)

        dir = Shellwords.escape(repository.to_s)
        name = Shellwords.escape(branch)
        fix =
          if git_success?(repository, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}^{commit}")
            "It exists on origin; create it locally (this checks nothing out): git -C #{dir} branch #{name} origin/#{name}"
          else
            "Check the name with git -C #{dir} branch --list, or git -C #{dir} fetch origin first."
          end
        problem("base_branch_missing", "there is no local branch `#{branch}` in #{repository}. #{fix}")
      end

      # Whether the repository has `branch` as a local branch.
      def branch_exists?(repository_path:, branch:)
        GitRef.branch?(branch) && local_branch?(Pathname(repository_path), branch)
      end

      # Whether `branch` has work of its own -- commits beyond `since`, the
      # commit it started from -- and all of it is in `base_branch`, by a
      # merge or a fast-forward. A branch with no commits yet has nothing
      # merged, however much it is "in" its base.
      def merged?(repository_path:, branch:, base_branch:, since:)
        repository = Pathname(repository_path)
        return false unless GitRef.branch?(branch) && GitRef.branch?(base_branch) && since.to_s.match?(/\A\h{7,64}\z/)
        return false unless local_branch?(repository, branch) && local_branch?(repository, base_branch)
        return false unless git_success?(repository, "merge-base", "--is-ancestor", "refs/heads/#{branch}", "refs/heads/#{base_branch}")

        output, _error, status = Open3.capture3("git", "-C", repository.to_s, "rev-list", "--count", "#{since}..refs/heads/#{branch}")
        status.success? && output.to_i.positive?
      end

      # Finishing is an explicit operator-requested action. Both the branch
      # tip and worktree must be saved: in the local base, or at the actual
      # configured push destination (never just stale remote-tracking refs).
      def verify_job_finished!(repository_path:, path:, branch:, base_branch:)
        guard_sandbox!(repository_path)
        guard_sandbox!(path)
        repository = Pathname(repository_path)
        target = Pathname(path)
        raise Error, "Not a managed linked worktree" unless registered?(repository_path:, path:)
        if dirty?(target) || git!(target, "ls-files", "--others", "--ignored", "--exclude-standard").strip.present?
          raise Error, "Worktree contains uncommitted or ignored files that would be lost"
        end
        raise Error, "Run branch does not exist" unless GitRef.branch?(branch) && local_branch?(repository, branch)

        if GitRef.branch?(base_branch) && local_branch?(repository, base_branch) &&
            git_success?(repository, "merge-base", "--is-ancestor", "refs/heads/#{branch}", "refs/heads/#{base_branch}") &&
            git_success?(target, "merge-base", "--is-ancestor", "HEAD", "refs/heads/#{base_branch}")
          return true
        end
        branch_tip = git!(repository, "rev-parse", "refs/heads/#{branch}").strip
        unless git!(target, "rev-parse", "HEAD").strip == branch_tip && pushed_tip?(repository, branch, branch_tip)
          raise Error, "Run branch and worktree HEAD must be merged into #{base_branch} or fully pushed"
        end
        true
      end

      def pushed_tip?(repository, branch, tip)
        upstream = git!(repository, "for-each-ref", "--format=%(upstream:remotename) %(upstream:remoteref)", "refs/heads/#{branch}").strip.split
        remote, ref = upstream.presence || [ "origin", "refs/heads/#{branch}" ]
        return false if remote == "." || !ref.to_s.start_with?("refs/heads/")

        url = git!(repository, "remote", "get-url", "--push", "--all", remote).strip
        raise Error, "Ambiguous push destination" if url.include?("\n")

        local_path = local_remote_path(repository, url)
        Sandbox.guard_git_remote!(local_path)
        output = remote_refs(repository, url, ref)
        output.lines.any? { |line| line.split == [ tip, ref ] }
      rescue Sandbox::Violation => error
        raise Error, error.message
      end

      def local_remote_path(repository, url)
        if url.start_with?("file://")
          uri = URI.parse(url)
          return unless uri.host.blank? || uri.host == "localhost"

          URI::DEFAULT_PARSER.unescape(uri.path)
        elsif !url.include?(":")
          File.expand_path(url, repository.to_s)
        end
      rescue URI::InvalidURIError
        nil
      end

      # Do not leave a worker stuck on authentication or an unreachable host.
      # Only this newly spawned Git process group is signalled on timeout.
      def remote_refs(repository, url, ref)
        Open3.popen3({ "GIT_TERMINAL_PROMPT" => "0" }, "git", "-C", repository.to_s,
          "-c", "credential.interactive=false", "ls-remote", "--exit-code", "--", url, ref, pgroup: true) do |input, output, errors, process|
          input.close
          reader = Thread.new { output.read }
          error_reader = Thread.new { errors.read }
          begin
            Timeout.timeout(15) do
              status = process.value
              raise Error, "Could not verify the pushed branch at its remote; push it first or check remote access" unless status.success?

              reader.value
            end
          rescue Timeout::Error
            begin
              ::Process.kill("KILL", -process.pid)
            rescue Errno::ESRCH
              # The child exited while its deadline was being handled.
            end
            raise Error, "Timed out verifying the pushed branch; session remains open"
          ensure
            reader.join
            error_reader.join
          end
        end
      end

      def local_branch?(repository, branch)
        git_success?(repository, "rev-parse", "--verify", "--quiet", "refs/heads/#{branch}^{commit}")
      end

      def problem(code, message)
        { "code" => code, "message" => message }
      end

      # Whether `path` is a linked worktree of the repository that git knows
      # about, as opposed to a directory that merely exists there or the
      # repository's own checkout.
      def registered?(repository_path:, path:)
        repository = Pathname(repository_path)
        target = Pathname(path)
        return false unless target.directory? && repository.directory?
        return false if protected_path?(repository, target)

        linked_entries(repository).any? { |entry| same_path?(entry, target) }
      end

      # Removes each of `worktrees` ([{ "path", "base_branch" }], the run
      # worktrees whose sessions are over) whose work is saved. Nothing else of
      # the repository's is looked at. Returns the number removed.
      def reclaim(repository_path:, worktrees:)
        worktrees.count do |worktree|
          release(repository_path:, path: worktree.fetch("path"), base_branch: worktree.fetch("base_branch"))
        rescue Error => error
          Rails.logger.warn("WorktreeJanitor: #{worktree.fetch('path')}: #{error.message}")
          false
        end
      end

      # Removes `path` when nothing in it would be lost; returns whether it did.
      #
      # A local handoff (`handoff_commit`) needs no merge or push: the branch
      # keeps the candidate, so the worktree goes once HEAD is that commit and
      # nothing else is in it -- uncommitted, untracked or ignored -- but the
      # `keep_paths` already saved as artifacts, each file still identical to
      # its saved copy (`saved`: { path => sha256 }), which is what makes
      # forcing git past those files safe. Anything more keeps it, for the
      # operator, and returns false.
      def release(repository_path:, path:, base_branch:, branch: nil, handoff_commit: nil, keep_paths: [], saved: {})
        repository = Pathname(repository_path)
        path = Pathname(path)
        return false unless registered?(repository_path: repository, path:)
        if handoff_commit
          Handoff.verify!(repository_path: repository, path:, branch:, commit: handoff_commit, artifacts: keep_paths)
          return false unless Handoff.only_saved_artifacts?(path, keep_paths, saved)

          remove!(repository, path, force: true)
          return true
        elsif branch
          verify_job_finished!(repository_path: repository, path:, branch:, base_branch:)
        else
          return false unless work_saved?(path, repository:, base_branch:)
        end

        remove!(repository, path)
        true
      end

      # The explicit per-run removal. `force` is the operator's own decision
      # about their own uncommitted work.
      def remove(repository_path:, path:, force: false)
        repository = Pathname(repository_path)
        path = Pathname(path)
        raise Error, "Refusing to remove the repository's own checkout" if protected_path?(repository, path)
        raise Error, "#{path} is not a worktree of #{repository}" unless registered?(repository_path: repository, path:)
        raise Error, "Worktree has uncommitted changes; removing it would discard them" if !force && dirty?(path)

        remove!(repository, path, force:)
        nil
      end

      def origin_url(path)
        git!(Pathname(path), "config", "--get", "remote.origin.url").strip
      end

      # The linked worktrees git lists for the repository: every entry after
      # the first, which is the main checkout (or the bare repository).
      def linked_entries(repository)
        git!(repository, "worktree", "list", "--porcelain")
          .split("\n")
          .filter_map { |line| Pathname(line.delete_prefix("worktree ")) if line.start_with?("worktree ") }
          .drop(1)
      end

      # `git worktree list` reports every path with its symlinks resolved, while
      # a Run's target_root is whatever string provisioned it. Those two are not
      # interchangeable: anywhere a parent directory is a symlink (on macOS
      # /tmp and /var both are) git says /private/var/... where the Run row says
      # /var/..., so every path comparison here resolves both sides first.
      def same_path?(one, other)
        real_path(one) == real_path(other)
      end

      def real_path(path)
        Pathname(path).realpath
      rescue SystemCallError
        Pathname(path).expand_path
      end

      def protected_path?(repository, path)
        same_path?(path, repository) ||
          same_path?(path, git!(repository, "rev-parse", "--show-toplevel").strip)
      rescue Error
        true
      end

      def dirty?(path)
        return false unless path.directory?

        git!(path, "status", "--porcelain").strip.present?
      rescue Error
        # If git cannot even report on it, treat it as dirty: refusing to remove
        # something we cannot inspect is the safe direction.
        true
      end

      # Clean, and HEAD is already in the run's base branch or on a remote
      # branch. A base branch that no longer exists saves nothing.
      def work_saved?(path, repository:, base_branch:)
        return false if dirty?(path)

        (local_branch?(repository, base_branch) &&
          git_success?(path, "merge-base", "--is-ancestor", "HEAD", "refs/heads/#{base_branch}")) ||
          git!(path, "branch", "--remotes", "--contains", "HEAD").strip.present?
      rescue Error
        false
      end

      # herdr removes only a worktree whose workspace is open, so open it first
      # (worktree.open returns it if it already is); removing it closes it.
      #
      # A headless run's worktree was made in its own named herdr session
      # (HerdrSessions), which has it open while it runs; once that session
      # is stopped no herdr has it, and git removes it, never the operator's
      # herdr.
      #
      # A process-backend worktree (Runner::Process) or a multi-repository
      # job's (Runner::Jobs) was made by git, and git removes it.
      def remove!(repository, path, force: false)
        guard_sandbox!(repository)
        if Process.worktree?(path)
          git!(repository, "worktree", "remove", *("--force" if force), path.to_s)
          # A multi-repository job's directory goes with its last worktree.
          return Jobs.worktree_removed(path)
        end

        session = HerdrSessions.worktree_session(path)
        if session
          return HerdrSessions.within(session) { remove_with_herdr!(repository, path, force:) } if HerdrSessions.running?(session)

          return git!(repository, "worktree", "remove", *("--force" if force), path.to_s)
        end
        remove_with_herdr!(repository, path, force:)
      end

      def remove_with_herdr!(repository, path, force: false)
        opened = Herdr.worktree_open(cwd: repository.to_s, path: path.to_s, focus: false)
        Herdr.worktree_remove(opened.fetch("workspace").fetch("workspace_id"), force:)
      rescue Herdr::Error => error
        raise Error, "herdr could not remove #{path}: #{error.message}"
      end

      def guard_sandbox!(path)
        Sandbox.guard_path!(path, "remove worktrees in")
      rescue Sandbox::Violation => error
        raise Error, error.message
      end

      def git_success?(root, *args)
        _output, _error, status = Open3.capture3("git", "-C", root.to_s, *args)
        status.success?
      end

      def git!(root, *args)
        output, error, status = Open3.capture3("git", "-C", root.to_s, *args)
        return output if status.success?

        raise Error, "git #{args.join(' ')} failed in #{root}: #{error.presence || output}"
      end
    end
  end
end
