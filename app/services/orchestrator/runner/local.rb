require "socket"

module Orchestrator
  module Runner
    # The runner on this machine, in this process: herdr over its local
    # socket, git on local checkouts, signals to local pids. Its public methods
    # are the whole runner interface -- a runner on another machine would
    # answer the same calls with the same plain data -- and the modules beside
    # it (Runner::Herdr, Runner::Process, SessionLauncher, SessionLayout, SessionArgs,
    # Worktrees, Repositories, Projects, GitHub, ClaudeTrust, CodexTrust, ConfigFile,
    # ModelDiscovery, Attachments, Transcripts, RunTransfer) are its internals, which nothing outside
    # Orchestrator::Runner uses.
    #
    # Errors leave as Runner::Error (or Runner::Unreachable when herdr never
    # answered, Runner::LaunchError when an agent never came up); herdr's and
    # git's own errors do not cross.
    class Local
      attr_reader :runtime_root

      # runtime_root is where each session's runtime files (the CLI's MCP
      # config, its prompt) are written. PANEYARD_RUNTIME_DIR moves it out of
      # the app's tmp/: the herdr plugin keeps it in its state directory,
      # since a reinstall replaces the plugin's checkout under live sessions.
      def initialize(runtime_root: ENV["PANEYARD_RUNTIME_DIR"].presence || Rails.root.join("tmp", "run_sessions"))
        @runtime_root = runtime_root.to_s
      end

      # Identifies this runner, e.g. in cache keys for what it reports.
      def id
        "local"
      end

      # That this runner answers, and which machine it is on: what
      # registering a remote runner checks first (register_runner).
      #
      # herdr: true adds "herdr", whether this machine's herdr answers
      # (HerdrPresence), which decides the default backend for a run here
      # (Orchestrator::SessionBackend). Only on request: a launch pings for the
      # capabilities, and a headless run must not reach the operator's herdr.
      def ping(herdr: false)
        # capabilities: what this runner's code can do that an older one's
        # could not; "herdr_sessions" is headless runs (HerdrSessions),
        # "shared_herdr_sessions" headless runs sharing one named session,
        # "process_backend" sessions without herdr (Runner::Process),
        # "command_sessions" commands without an agent (Runner::Command),
        # "brief_files" queue_run's files (write_brief_files).
        answer = { "hostname" => Socket.gethostname, "runtime_root" => runtime_root,
          "capabilities" => %w[herdr_sessions shared_herdr_sessions local_handoff process_backend command_sessions brief_files] }
        herdr ? answer.merge("herdr" => HerdrPresence.status) : answer
      end

      # Whether this machine's herdr answers, as { "available" => true } or
      # { "available" => false, "reason" }: what the herdr-only tools check
      # before reaching for it (Orchestrator::HerdrAvailability). A short
      # timeout, so a wedged herdr costs a listing seconds at most.
      def herdr_status
        Herdr.request!("ping", timeout: HERDR_STATUS_TIMEOUT_SECONDS)
        { "available" => true }
      rescue Herdr::Error => error
        { "available" => false, "reason" => error.message }
      end

      HERDR_STATUS_TIMEOUT_SECONDS = 2

      # --- Worktrees --------------------------------------------------------
      #
      # herdr makes and removes run worktrees, wherever its own config puts
      # them; git decides what is safe to remove (Runner::Worktrees).

      # A worktree of repository_path on `branch`, from `base_branch`, opened
      # by herdr as the run's workspace; or, when current_target_root already
      # is one, that worktree reopened; or, when `branch` already exists, a
      # worktree on it as it is. Returns { "repository_path",
      # "target_root", "branch", "base_sha", "reused", "workspace_id",
      # "tab_id", "pane_id" }.
      #
      # `herdr_session` (a headless run) does all of it in that named herdr
      # session, started first if need be, instead of the operator's herdr;
      # the ids come back qualified with its name (HerdrSessions), plus
      # "herdr_session". `expected_base_sha` starts a new branch at that
      # commit of base_branch (a local handoff's successor).
      #
      # `backend` "process" makes the worktree with plain git and no herdr
      # workspace (Runner::Process); the ids it returns are the process
      # session's, which every session call below is routed by.
      def provision_worktree(repository_path:, branch:, base_branch:, label:, current_target_root: nil, expected_base_sha: nil, herdr_session: nil,
                             backend: nil)
        options = { repository_path:, branch:, base_branch:, label:, current_target_root:, expected_base_sha: }
        return Process.provision_worktree(**options) if backend == "process"
        return Worktrees.provision!(**options) if herdr_session.blank?

        HerdrSessions.ensure!(herdr_session, log_dir: File.join(runtime_root, "herdr-sessions", herdr_session))
        result = HerdrSessions.within(herdr_session) { Worktrees.provision!(**options) }
        HerdrSessions.mark_worktree!(result.fetch("target_root"), herdr_session)
        qualify(herdr_session, result).merge("herdr_session" => herdr_session)
      end

      # A multi-repository job's worktrees (Runner::Jobs): one directory with a
      # worktree of each of `repositories` ([{ "name", "repository_path",
      # "branch", "base_branch", "expected_base_sha"? }], primary first) at
      # <directory>/<name>, and the session's workspace opened on the
      # directory -- in the operator's herdr, the named `herdr_session`, or,
      # for `backend` "process", none. Returns provision_worktree's keys for
      # the primary repository, plus "job_root" and "repositories" (each
      # repository's "name", "repository_path", "target_root", "branch",
      # "base_sha", "reused").
      def provision_job(repositories:, label:, current_job_root: nil, herdr_session: nil, backend: nil)
        job = Jobs.provision!(repositories:, current_job_root:)
        root = job.fetch("job_root")
        ids =
          if backend == "process"
            id = Process.qualify("#{label.to_s.gsub(/[^A-Za-z0-9._-]/, '-').first(60)}-#{SecureRandom.hex(3)}")
            { "workspace_id" => id, "tab_id" => id, "pane_id" => id }
          elsif herdr_session.present?
            HerdrSessions.ensure!(herdr_session, log_dir: File.join(runtime_root, "herdr-sessions", herdr_session))
            pane = HerdrSessions.within(herdr_session) { Herdr.workspace_create(cwd: root, label:, focus: false) }.fetch("root_pane")
            qualify(herdr_session, pane.slice("workspace_id", "tab_id", "pane_id")).merge("herdr_session" => herdr_session)
          else
            herdr { Herdr.workspace_create(cwd: root, label:, focus: false) }.fetch("root_pane").slice("workspace_id", "tab_id", "pane_id")
          end
        primary = job.fetch("repositories").first
        primary.slice("repository_path", "target_root", "branch", "base_sha", "reused").merge(ids).merge(job)
      rescue Herdr::Error => error
        raise Error, "herdr could not open the job's workspace: #{error.message}"
      end

      # nil when a run can start from `branch`, else { "code", "message" }.
      def base_branch_problem(repository_path:, branch:)
        Worktrees.base_branch_problem(repository_path, branch)
      end

      # Whether the repository has `branch` as a local branch.
      def branch_exists?(repository_path:, branch:)
        Worktrees.branch_exists?(repository_path:, branch:)
      end

      # Whether `branch` has commits beyond `since` and they are all in
      # `base_branch`: what a run another run is queued after must reach.
      def branch_merged?(repository_path:, branch:, base_branch:, since:)
        Worktrees.merged?(repository_path:, branch:, base_branch:, since:)
      end

      def verify_job_finished!(repository_path:, path:, branch:, base_branch:)
        Worktrees.verify_job_finished!(repository_path:, path:, branch:, base_branch:)
      end

      # Whether `path` is a linked worktree of the repository that git knows.
      def worktree_registered?(repository_path:, path:)
        Worktrees.registered?(repository_path:, path:)
      end

      # Removes `path` if it is clean and its HEAD is in base_branch or on a
      # remote branch. With branch supplied for explicit finalization, verifies
      # the actual run tip/base or push destination before removal.
      # With handoff_commit (a local handoff), the candidate commit on
      # `branch` and the artifact paths already saved (`keep_paths`) are what
      # must be safe instead (Worktrees.release).
      def release_worktree(repository_path:, path:, base_branch:, branch: nil, handoff_commit: nil, keep_paths: [], saved: {})
        Worktrees.release(repository_path:, path:, base_branch:, branch:, handoff_commit:, keep_paths:, saved:)
      end

      # A local handoff (Runner::Handoff): checks the worktree is on its
      # branch's tip with nothing uncommitted outside `artifacts`, and saves
      # those beside the run's runtime files. Returns { "commit", "branch",
      # "base_branch", "merge_base", "commits_ahead", "artifacts",
      # "artifacts_dir" }.
      def prepare_handoff(run_id:, repository_path:, path:, branch:, base_branch:, artifacts: [], commit: nil)
        if commit.present?
          Handoff.verify!(repository_path:, path:, branch:, artifacts:, commit:)
        end
        Handoff.prepare(runtime_root:, run_id:, repository_path:, path:, branch:, base_branch:, artifacts:)
      end

      # Removes `path`; refuses a dirty worktree unless `force`.
      def remove_worktree(repository_path:, path:, force: false)
        Worktrees.remove(repository_path:, path:, force:)
      end

      # Releases each of `worktrees` ([{ "path", "base_branch", "run_id" }])
      # whose work is saved, and touches nothing else; a removed one's run's
      # scratch folder (Scratch) goes with it. Returns how many it removed.
      def reclaim_worktrees(repository_path:, worktrees:)
        worktrees.count do |worktree|
          Worktrees.reclaim(repository_path:, worktrees: [ worktree ]).positive?.tap do |removed|
            Scratch.remove(runtime_root, worktree["run_id"]) if removed && worktree["run_id"].present?
          end
        end
      end

      # The checkout's `origin` remote URL.
      def origin_url(path:)
        Worktrees.origin_url(path)
      end

      # Whether `path` is a repository runs can start from, and its default
      # branch. Looks only; changes nothing. Returns { "repository_path",
      # "default_base_branch", "origin_url", "problems" => [{ "code",
      # "message" }] }, problems empty when it is fine, and "same_directory":
      # those of `known_paths` that are the same directory, symlinks resolved.
      def check_repository(path:, default_base_branch: nil, known_paths: [])
        Repositories.check(path, default_base_branch:, known_paths:)
      end

      # A checkout of the workspace's origin at `path`: the one already there
      # if it is a checkout of that origin, else a fresh `git clone` into a
      # path with nothing there; anything else there is refused untouched
      # (Repositories.ensure_checkout). Returns check_repository's keys plus
      # "cloned".
      def ensure_checkout(path:, origin_url:, default_base_branch: nil)
        Repositories.ensure_checkout(path:, origin_url:, default_base_branch:)
      end

      # Whether `path` is a directory new projects can go in (a runner's
      # projects directory): { "path" (expanded), "problems" }.
      def check_projects_dir(path:)
        Projects.check_projects_dir(path)
      end

      # What getting project `name` at `path` ready as a workspace takes, from
      # whatever exists there and on GitHub (Runner::Projects.check): the
      # steps, and every problem. Looks only. Returns { "repository_path",
      # "name", "owner", "github_repository", "visibility", "local",
      # "default_base_branch", "steps", "notes", "problems" }.
      def check_project(path:, name:, owner: nil, visibility: nil)
        Projects.check(path:, name:, owner:, visibility:)
      end

      # Carries those steps out (Runner::Projects.create): any of a new
      # directory, `git init`, a first commit, `gh repo create` or
      # `gh repo clone`, and pushing the default branch to origin. Returns
      # check_project's keys plus "created", "done", "origin_url",
      # "github_url", "remaining", and "message" on failure.
      def create_project(path:, name:, owner: nil, visibility: nil, description: nil)
        Projects.create(path:, name:, owner:, visibility:, description:)
      end

      # Puts the repository's own checkout on `branch` for its lobby, only
      # when nothing can be lost (Repositories.switch_checkout!). Returns
      # { "branch", "previous_branch", "switched" }.
      def switch_checkout(repository_path:, branch:)
        Repositories.switch_checkout!(repository_path:, branch:)
      end

      # The branch the repository's own checkout is on; nil on a detached HEAD.
      def checkout_branch(repository_path:)
        Repositories.current_branch(repository_path)
      end

      # A herdr workspace on the repository's own checkout, for its lobby:
      # { "workspace_id", "tab_id", "pane_id" }, the root pane being the
      # agent's, as provision_worktree returns for a run.
      def open_checkout_workspace(repository_path:, label:)
        Sandbox.guard_path!(repository_path, "open a workspace on")
        root_pane = herdr { Herdr.workspace_create(cwd: repository_path.to_s, label:, focus: false) }.fetch("root_pane")
        root_pane.slice("workspace_id", "tab_id", "pane_id")
      rescue Sandbox::Violation => error
        raise Error, error.message
      end

      # --- Sessions ---------------------------------------------------------
      #
      # `spec` is the plain hash Orchestrator::RunSessionRunner.session_spec
      # builds: run_id, label, driver, model, cwd, capability_token, prompt,
      # mcp_url, layout, resume_session_id, and the herdr workspace
      # provision_worktree opened (herdr_workspace_id, herdr_tab_id,
      # herdr_pane_id), which the session's layout is built in. A lobby's
      # (Orchestrator::LobbyOpen) has no prompt or capability, and
      # mcp_endpoint "admin".

      # Returns { "workspace_id", "tab_id", "pane_id", "mcp_config_path",
      # "prompt_path" }.
      def open_session(spec)
        return Process.open(spec, runtime_root:) if Process.own?(spec[:herdr_pane_id])

        session, raw = unqualified_spec(spec)
        opened = herdr_in(session) { SessionLauncher.open(raw, runtime_root:) }
        qualify(session, opened)
      end

      # Starts the agent in the pane open_session returned. Returns { "pid",
      # "lost_prompts" }: the latter a record of each start of the CLI that
      # never picked its prompt up and was restarted (SessionLauncher#launch).
      # A launch whose every start lost it raises SessionLauncher::PromptLost,
      # a LaunchError with the records in #lost_prompts.
      def launch_agent(spec, pane_id:, mcp_config_path:)
        return Process.launch(spec, pane_id:, mcp_config_path:, runtime_root:) if Process.own?(pane_id)

        session, raw = unqualified_spec(spec)
        herdr_in(session) { SessionLauncher.launch(raw, pane_id: HerdrSessions.split(pane_id).last, mcp_config_path:, runtime_root:) }
      end

      # { "agent_status", "cli_session_id" } for the agent in `pane_id`, or nil
      # when herdr says it is gone. Raises Unreachable when herdr never
      # answered, which says nothing about the pane.
      #
      # A headless session's pane is gone with its named session: stopped,
      # crashed or lost to a reboot.
      #
      # A process-backend session also answers "usage": its cost and token
      # counts so far, read from its stream (Runner::Process).
      def agent_state(pane_id)
        return Process.state(runtime_root, pane_id) if Process.own?(pane_id)

        session, pane_id = HerdrSessions.split(pane_id)
        return nil if session && !HerdrSessions.running?(session)

        agent = session ? HerdrSessions.within(session) { Herdr.agent_get(pane_id) } : Herdr.agent_get(pane_id)
        { "agent_status" => agent["agent_status"], "cli_session_id" => agent.dig("agent_session", "value").presence }
      rescue Herdr::Unreachable => error
        raise Unreachable, error.message
      rescue Herdr::Error
        nil
      end

      # Submits text to the agent as its own live input.
      def send_prompt(pane_id, text)
        raise Error, "a command session takes no input" if Command.own?(pane_id)
        return Process.send_prompt(runtime_root, pane_id, text) if Process.own?(pane_id)

        session, pane_id = HerdrSessions.split(pane_id)
        herdr_in(session) { Herdr.agent_prompt(pane_id, text) }
        nil
      end

      # The pane's newest lines, or nil when it cannot be read.
      #
      # A process-backend session has no screen: this is the tail of its
      # transcript.
      def snapshot(pane_id, lines:, source: "recent")
        return Command.snapshot(runtime_root, pane_id, lines:) if Command.own?(pane_id)
        return Process.snapshot(runtime_root, pane_id, lines:) if Process.own?(pane_id)

        session, pane_id = HerdrSessions.split(pane_id)
        return Herdr.pane_read(pane_id, source:, lines:) unless session
        return nil unless HerdrSessions.running?(session)

        HerdrSessions.within(session) { Herdr.pane_read(pane_id, source:, lines:) }
      rescue Herdr::Error, Runner::Error
        nil
      end

      # A process-backend session's transcript from a position on
      # (Process.transcript), for `paneyard attach`; nil for a herdr session,
      # which has a pane to look at instead.
      def transcript(pane_id, from:)
        return Command.transcript(runtime_root, pane_id, from:) if Command.own?(pane_id)

        Process.transcript(runtime_root, pane_id, from:) if Process.own?(pane_id)
      end

      # The session's structured events from position `from` on
      # (SessionEvents, docs/session-events.md), for a running or an ended
      # session: { schema, from, next, events, agent_status, exited, source }.
      # A process-backend session reads its own stream; a herdr one the CLI's
      # own session log (CliLogs: `run_id`, `driver`, `cwd`, `cli_session_id`,
      # `since` name it, `live` says the session still runs), else answers
      # no events with a `reason`. nil for a command session and for a
      # process session that is not here.
      def events(pane_id, from:, run_id: nil, driver: nil, cwd: nil, cli_session_id: nil, since: nil, live: true)
        return nil if Command.own?(pane_id)
        return Process.events(runtime_root, pane_id, from:) if Process.own?(pane_id)

        CliLogs.events(runtime_root:, run_id:, driver:, cwd:, cli_session_id:, since:, live:, from:)
      end

      def process_alive?(pid)
        ::Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      # SIGTERM to the session's process group. Quietly does nothing when it is
      # already gone, or when a sandbox may not signal it.
      def terminate(pid)
        return unless Sandbox.allows_signal?(pid)

        ::Process.kill("SIGTERM", -pid)
        nil
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      # Closes the herdr workspace and every pane in it. Best effort.
      #
      # A headless run's workspace is the whole of its own named session, so
      # the session is stopped with it (which takes every process in it
      # down). In a shared session only the run's own workspace is closed.
      #
      # A process-backend session has no workspace: its process is stopped.
      def close_workspace(workspace_id, path: nil)
        return Command.stop(runtime_root, workspace_id) if Command.own?(workspace_id)
        return Process.close(runtime_root, workspace_id) if Process.own?(workspace_id)
        return close_workspace!(workspace_id, path:) if HerdrSessions.split(workspace_id).first

        Herdr.workspace_close(workspace_id)
        nil
      rescue Herdr::Error, Runner::Error
        nil
      end

      # Finalization needs failures to be retryable rather than best effort.
      #
      # `path`, the run's worktree, makes the close conditional on the
      # workspace still being that worktree's. A named session's ids start
      # again when its server restarts (confirmed live on herdr 0.9.3: a job
      # started after a restart was given the id a finished job had stored),
      # so in a shared session an id kept by a job that has since ended can
      # name another job's workspace.
      def close_workspace!(workspace_id, path: nil)
        return Command.stop(runtime_root, workspace_id) if Command.own?(workspace_id)
        return Process.close(runtime_root, workspace_id) if Process.own?(workspace_id)

        session, workspace_id = HerdrSessions.split(workspace_id)
        return herdr { Herdr.workspace_close!(workspace_id) } unless session

        if HerdrSessions.running?(session)
          HerdrSessions.within(session) do
            herdr { Herdr.workspace_close!(workspace_id) if workspace_holds?(workspace_id, path) }
          end
        end
        HerdrSessions.stop!(session) unless HerdrSessions.shared_name?(session)
        nil
      end

      # Once a job's session has ended: stops the processes it left running
      # (Runner::Leftovers: carrying its scratch folder, or in that folder or,
      # with no terminal, in `paths`, its worktrees), apart from the
      # session's own process group `pid`, and answers what it stopped,
      # [{ "pid", "command" }].
      def stop_leftovers(run_id:, paths: [], pid: nil)
        Leftovers.stop!(scratch: Scratch.existing(runtime_root, run_id), paths:, spare_group: pid)
      end

      # Writes a job's brief files into its scratch folder, before its
      # session starts, and returns the folder's path (Runner::Scratch).
      def write_brief_files(run_id:, files:)
        Scratch.write_brief(runtime_root, run_id, files)
      end

      # Removes a job's scratch folder (Runner::Scratch), once its worktree
      # has gone.
      def remove_scratch(run_id:)
        Scratch.remove(runtime_root, run_id)
      end

      # --- Command sessions (Runner::Command) -------------------------------
      #
      # A command the operator queued (queue_run's kind command), with no
      # agent: checked out at a commit and run in its own process group. Its
      # ids are "command//<key>"; close_workspace stops it, snapshot and
      # transcript read its log.

      # Starts it: { "id", "pid", "target_root", "commit", "port", "out_dir",
      # "log_path" }. See Command.start for the spec.
      def start_command(spec)
        Command.start(spec, runtime_root:)
      end

      # Whether it still runs, how it ended, its log's tail and its out
      # files; nil when there is no such session here.
      def command_state(id)
        Command.state(runtime_root, id)
      end

      # One of its out files: { "path", "bytes", "content", "truncated",
      # "encoding"? }.
      def read_command_file(id, path:)
        Command.read_file(runtime_root, id, path:)
      end

      # The operator taking a process-backend session over in their own
      # terminal (`paneyard takeover`): stops its process and returns the
      # interactive command that resumes its conversation there, { "cwd",
      # "command", "args", "cli_session_id" }. A herdr session is attached
      # with herdr instead.
      def take_over_session(pane_id)
        raise Error, "only a process-backend session can be taken over; attach to a herdr session with herdr" unless Process.own?(pane_id)

        Process.take_over(runtime_root, pane_id)
      end

      def workspace_holds?(workspace_id, path)
        return true if path.blank?

        checkout = Herdr.workspace_get(workspace_id)&.dig("worktree", "checkout_path")
        checkout.present? && Worktrees.same_path?(checkout, path)
      end
      private :workspace_holds?

      # A desktop notification on this machine, through herdr. Best effort:
      # with no herdr there is none, and the report it was for is recorded
      # all the same. The first miss is logged once; later ones are silent
      # until a notification gets through again, so a machine without herdr
      # does not log a line per report.
      def notify(title:, body: nil, sound: "done")
        if Herdr.notify(title:, body:, sound:)
          @notify_failing = false
        elsif !@notify_failing
          @notify_failing = true
          Rails.logger.info("[Runner::Local] herdr did not take a notification; none are shown until it does")
        end
        nil
      end

      # --- This machine -----------------------------------------------------

      # [{ "id", "label" }] the driver's installed CLI offers; [] if none.
      def subscription_usage(driver) = SubscriptionUsage.read(driver)

      def available_models(driver)
        ModelDiscovery.models_for(driver)
      end

      # Stores a launch attachment for the run, beside its runtime files
      # rather than in the repository; returns its path.
      def store_attachment(run_id:, name:, content:)
        Attachments.store(runtime_root, run_id, name, content)
      end

      # [{ "name", "content" }]. `legacy_root` is the repository runs used to
      # keep attachments in (<checkout>/.paneyard/artifacts), still read for
      # runs from then.
      def attachments(run_id:, legacy_root: nil)
        Attachments.list(runtime_root, run_id, legacy_root:)
      end

      # Where the run's attachments are, as the session should be told.
      def attachments_dir(run_id:)
        Attachments.dir(runtime_root, run_id)
      end

      # Copies the CLI's own transcripts of the conversations it held in
      # `cwd` (the run's worktree) beside the run's runtime files. `since` is
      # when the session started (ISO 8601). Returns the saved conversation
      # files' paths, or [] when the CLI kept none.
      def save_transcripts(run_id:, driver:, cwd:, since:)
        Transcripts.save(runtime_root:, run_id:, driver:, cwd:, since:)
      rescue Sandbox::Violation => error
        raise Error, error.message
      rescue SystemCallError, IOError => error
        raise Error, "could not save #{driver} transcripts for #{run_id}: #{error.message}"
      end

      # --- Moving a run between runners (RunTransfer) ------------------------
      #
      # The orchestrator relays what export_run returns to the other runner's
      # import_run (Orchestrator::RunMove); runners never reach each other.

      # Which of `commits` the repository has, after fetching origin when any
      # is missing: { "have", "fetched", "fetch_error" }.
      def known_commits(repository_path:, commits:)
        RunTransfer.known_commits(repository_path:, commits:)
      end

      # The run's branch as a bundle (leaving out `exclude`, commits the other
      # side has), the uncommitted state of its worktree at `path` if it is
      # still there, and its saved CLI transcripts. See RunTransfer.export.
      def export_run(run_id:, repository_path:, branch:, path: nil, exclude: [])
        exported = RunTransfer.export(repository_path:, branch:, path:, exclude:)
        exported.merge("transcripts" => Transcripts.export(runtime_root:, run_id:))
      rescue SystemCallError, IOError => error
        raise Error, "could not export run #{run_id}: #{error.message}"
      end

      # The run's worktree here, on `branch` at `head`, from export_run's
      # bundle and worktree state, checked against its fingerprint and opened
      # by herdr as provision_worktree's is. `replaceable` is worktrees the run
      # left here, with the fingerprints they left with. See
      # RunTransfer.import.
      #
      # `job` ({ "root_repository", "name" }) puts it in a multi-repository
      # job's directory instead (Runner::Jobs), beside the primary repository
      # `root_repository`, as <directory>/<name>, with no workspace opened.
      def import_run(repository_path:, branch:, base_branch:, label:, head:, bundle: nil, worktree: nil, replaceable: [], job: nil)
        options = { repository_path:, branch:, base_branch:, label:, head:, bundle:, worktree:, replaceable: }
        options[:job] = job if job
        RunTransfer.import(**options)
      end

      # export_run's transcripts, put where this machine's CLI looks for the
      # conversations of `cwd`. Returns { "saved", "placed", "skipped" }.
      def restore_transcripts(run_id:, cwd:, source_cwd:, transcripts:)
        Transcripts.restore(runtime_root:, run_id:, cwd:, source_cwd:, transcripts:)
      rescue Sandbox::Violation => error
        raise Error, error.message
      rescue SystemCallError, IOError => error
        raise Error, "could not restore the transcripts of #{run_id}: #{error.message}"
      end

      private

      # herdr ids that came from a named session are qualified with its name
      # (HerdrSessions); SessionLauncher and herdr itself want them bare.
      HERDR_ID_KEYS = %w[workspace_id tab_id pane_id].freeze
      SPEC_ID_KEYS = %i[herdr_workspace_id herdr_tab_id herdr_pane_id].freeze

      def unqualified_spec(spec)
        session = spec[:herdr_session].presence || HerdrSessions.split(spec[:herdr_pane_id]).first
        raw = spec.to_h { |key, value| [ key, SPEC_ID_KEYS.include?(key) ? HerdrSessions.split(value).last : value ] }
        [ session, raw ]
      end

      def qualify(session, result)
        return result if session.blank?

        result.to_h { |key, value| [ key, HERDR_ID_KEYS.include?(key) ? HerdrSessions.qualify(session, value) : value ] }
      end

      def herdr_in(session, &block)
        session.present? ? HerdrSessions.within(session) { herdr(&block) } : herdr(&block)
      end

      def herdr
        yield
      rescue Herdr::Unreachable => error
        raise Unreachable, error.message
      rescue Herdr::Error => error
        raise Error, error.message
      end
    end
  end
end
