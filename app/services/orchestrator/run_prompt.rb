module Orchestrator
  # The single document handed to a run's session as live input, as
  # its first user message. There is no system prompt and no MCP-server
  # instructions carrying the lifecycle, so this is the one place every driver
  # is guaranteed to read it.
  #
  # Deliberately short, and meaningful in any target repo. The session is a
  # real interactive CLI in the worktree and reads the repo's own
  # CLAUDE.md/AGENTS.md for how to work on the code; this covers only what the
  # repo cannot tell it: which run it is, what to do with its changes, and how
  # to report back. How to write a good report lives in report_idle's own
  # `summary` description, where it is read at the moment of writing one.
  #
  # A session leaves its changes uncommitted so the operator can try them
  # first; committing, pushing and merging back into the run's base branch
  # happen only when asked.
  #
  # What a caller can adjust (Orchestrator::JobConfig), and how:
  #
  #   - its own `instructions` are a section of their own, after every rule
  #     here and before the task, labelled as the caller's; they cannot
  #     remove or reword the worktree, authorization or reporting rules;
  #   - `finishPolicy` local_handoff swaps the changes and reporting sections
  #     for the unattended versions: commit locally on this branch, and end
  #     the job yourself with job_finished (no push, no merge);
  #   - `mode` headless adds what a session nobody is watching must know;
  #   - `artifacts` and `successors` are named in the local_handoff section.
  #
  # Everything else -- the header, the base branch and checkout rules, the
  # authorization to push or merge, the reporting tools -- is Paneyard's.
  module RunPrompt
    module_function

    def compose(run:, session_driver:, brief_dir: nil)
      [
        header_section(run),
        changes_section(run),
        scratch_section,
        reporting_section(session_driver, run:),
        headless_section(run),
        attachments_section(run),
        instructions_section(run, brief_dir:),
        task_section(run)
      ].compact.join("\n")
    end

    # A reopened run's fresh session (SessionReopen): the usual prompt, with
    # what it is picking up before the task, since its own conversation is
    # gone and the newest report is the only account of where the run stands.
    def compose_reopened(run:, session_driver:, brief_dir: nil)
      [
        header_section(run),
        changes_section(run),
        scratch_section,
        reporting_section(session_driver, run:),
        headless_section(run),
        attachments_section(run),
        reopened_section(run),
        instructions_section(run, brief_dir:),
        task_section(run)
      ].compact.join("\n")
    end

    # What a resumed conversation is told: it already knows the task and the
    # rules, only not that it was closed and has come back.
    def compose_resumed(run:, brief_dir: nil)
      prompt = run.local_handoff? ? compose_resumed_handoff(run) : compose_resumed_review(run)
      return prompt unless brief_dir

      # Written again for this session, and elsewhere after a move.
      "#{prompt}#{BriefFiles.prompt_line(run.brief_files, brief_dir)}\n"
    end

    def compose_resumed_review(run)
      <<~PROMPT
        The operator closed this session and has now reopened run #{run.run_id}, resuming this conversation. Your
        worktree `#{run.target_root}` on branch `#{run.branch_name}` holds the run's work: kept as it was, or, if it
        was removed while closed (only ever once its work was saved), made again from the branch. Your `paneyard`
        MCP connection is a new one; report through `report_idle` as before. Do not start new work on your own:
        check the worktree is as you left it, call `report_idle` with where the run stands, and wait for the
        operator. #{moved_note(run)} Call `job_finished` only if later explicitly asked to end the job/session, after all requested actions
        succeed and this clean worktree's branch is merged into `#{run.base_branch}` or fully pushed. Include the
        requested PR's URL in the final summary. A push or merge alone leaves this session open.
      PROMPT
    end

    def compose_resumed_handoff(run)
      <<~PROMPT
        Run #{run.run_id} was closed and has been reopened, resuming this conversation. Your worktree
        `#{run.target_root}` on branch `#{run.branch_name}` holds the run's work: kept as it was, or made again from the
        branch. Your `paneyard` MCP connection is a new one. The same rules stand: commit locally on this branch only,
        never push or merge, and end the job yourself with `job_finished` once the task is done or cannot be done.
        First check the worktree is as you left it (`git status`, `git log #{run.base_branch}..HEAD`). #{moved_note(run)}
      PROMPT
    end

    def header_section(run)
      return job_header_section(run) if run.multi_repository?

      base = run.base_sha.present? ? " (from `#{run.base_branch}` at #{run.base_sha.first(12)})" : " (from `#{run.base_branch}`)"

      <<~SECTION
        # Run #{run.run_id}

        Worktree `#{run.target_root}`, branch `#{run.branch_name}`#{base}. It is yours alone. Follow the repo's own
        AGENTS.md / CLAUDE.md.
      SECTION
    end

    # A multi-repository job (docs/multi-repository.md): the job directory,
    # each repository's worktree in it with its own base and checkout, and
    # how the rules below apply to several.
    def job_header_section(run)
      lines = run.worktrees.map do |worktree|
        base = worktree["base_sha"].present? ? " at #{worktree['base_sha'].first(12)}" : ""
        "- `#{worktree['name']}`#{' (primary)' if worktree['primary']}: worktree `#{worktree['path']}`, from " \
          "`#{worktree['base_branch']}`#{base}; the operator's checkout is `#{worktree['repository_path']}`."
      end
      finish = run.local_handoff? ? " `job_finished` records a candidate commit for each repository with commits on `#{run.branch_name}` and none for one you left untouched, and refuses while any of them has uncommitted changes." : ""

      <<~SECTION
        # Run #{run.run_id}

        Job directory `#{run.job_root}`, which you start in: a worktree of each of this workspace's repositories,
        all on branch `#{run.branch_name}`, each from its own base branch:

        #{lines.join("\n")}

        They are yours alone. Each is its own repository: run git inside the one you mean (`git -C <name> ...`),
        commit in each one you change, and leave the others untouched. Follow each repo's own AGENTS.md / CLAUDE.md.
        Everything below about this run's branch, its base branch and the operator's checkout holds for each
        repository in turn, with that repository's own base branch and checkout (merging means merging each changed
        repository's `#{run.branch_name}` into its own base).#{finish}
      SECTION
    end

    # The run merges back into the branch it started from, which need not be
    # the one the operator's checkout has out, or checked out anywhere.
    def changes_section(run)
      repository = run.source_root.presence || run.repository_path
      base = run.base_branch
      branch = run.branch_name
      return handoff_changes_section(repository, base, branch) if run.local_handoff?

      <<~SECTION
        Leave your changes uncommitted: the operator tries them out and decides what to keep. Commit, push and merge
        are separate: do only the one you are asked for. "Commit" means a local commit on this branch, nothing more.
        Push only when told to push. Merge only when told to merge, into `#{base}`, the branch this run started from
        (no push needed first): where `#{base}` is checked out (`git worktree list`) and clean, `git -C <there> merge
        #{branch}`; if it is checked out nowhere, `git -C #{repository} fetch . #{branch}:#{base}` fast-forwards it.
        Never switch, reset or stash the operator's checkout at `#{repository}`; if neither works, report `blocked`.
      SECTION
    end

    # Every job's own folder (Runner::Scratch is its TMPDIR) and what goes
    # when it ends (WorktreeJanitor, Runner::Leftovers). Without it an agent
    # ends its work with a cleanup command, which a headless claude must ask
    # permission for, and the job then waits on an answer nobody gives.
    def scratch_section
      <<~SECTION
        Put scratch files in $TMPDIR (your own folder). Your worktree, that folder and any server you leave running are
        removed or stopped for you when the job ends: do not delete files or stop servers when you finish.
      SECTION
    end

    # local_handoff: the caller authorized local commits and a self-finish,
    # and nothing more. Pushing, merging and pull requests stay the operator's.
    def handoff_changes_section(repository, base, branch)
      <<~SECTION
        This job is authorized for an unattended local handoff. Commit your work on `#{branch}` as you go: a local
        commit on this branch is the candidate the operator or a follow-up job picks up. Do not push, merge, rebase
        `#{base}` or open a pull request: those remain the operator's decisions, made after review. Never switch,
        reset or stash the operator's checkout at `#{repository}`, and never touch another branch.
      SECTION
    end

    def reporting_section(session_driver, run: nil)
      return handoff_reporting_section(session_driver, run) if run&.local_handoff?

      section = <<~SECTION
        Whenever you stop -- finished, stuck, or giving up -- call `report_idle` (MCP server `paneyard`) with `done`,
        `blocked` or `failed`. The operator reads these reports, not this terminal, so a question goes in a `blocked`
        summary. Reporting does not end the run; if more work comes, report again.
        Only when the operator explicitly asks to end the job/session (for example "merge and end" or "push,
        create a PR, then end"), complete every requested action and call `job_finished` with a final Markdown summary
        including the PR URL when requested. A push or merge alone is not permission to end; use `report_idle` and wait.
        It verifies the branch tip and clean worktree are merged into this run's base branch or fully pushed,
        acknowledges, then closes your session/workspace and safely removes the disposable worktree. It does not
        commit, push, merge or create PRs. Ordinary completion or awaiting review uses `report_idle` and stays open.
        You may retry `job_finished` while your capability is live; after closure it returns HTTP 401. The operator
        can inspect #{run&.report_only_tools? ? "the run" : "`get_run`"} for finalization status/errors; accepted shutdown and cleanup survive restarts.
      SECTION
      # Only Claude Code defers MCP tools behind ToolSearch; codex has no such
      # tool and names MCP tools differently.
      section + tool_search_hint(session_driver)
    end

    def tool_search_hint(session_driver)
      return "" unless session_driver == "claude"

      "If the reporting tools are not listed, load them with ToolSearch: `select:mcp__paneyard__report_idle,mcp__paneyard__job_finished`.\n"
    end

    # The observed failure this replaces: a Lab job told to stop at
    # report_idle and wait, which unattended nobody ever answers.
    def handoff_reporting_section(session_driver, run)
      artifacts = run.artifact_patterns
      artifact_line =
        if artifacts.any?
          "It saves these worktree paths as the run's artifacts, ignored by git or not: #{artifacts.map { |path| "`#{path}`" }.join(', ')}; " \
            "add more with its `artifacts` argument. "
        else
          "Pass any result files to keep (reports, data, logs; ignored by git or not) as its `artifacts`, paths relative to the worktree. "
        end
      successor_line =
        if run.successor_budget.positive?
          "If the task calls for follow-up work, pass `successor` ({ task }) and Paneyard queues one job (no more than " \
            "#{run.successor_budget} in a chain) in this workspace, starting from your candidate commit on `#{run.branch_name}`; " \
            "a retry never queues a second one. "
        else
          "This job may not queue a successor. "
        end
      section = <<~SECTION
        Call `report_idle` (MCP server `paneyard`) to record progress whenever that helps the operator, but do not
        wait after it for an answer: nobody is expected to reply. When the task is done -- or cannot be done --
        end the job yourself by calling `job_finished` with a full Markdown `summary` and `outcome` `done`, `failed`
        or `blocked` (for `blocked`, lead the summary with the question). It needs no push or merge: it records the
        commit at the tip of `#{run.branch_name}` as the candidate, saves the artifacts, closes this session and
        frees its slot. #{artifact_line}Commit everything else you want kept first: it refuses while uncommitted
        changes outside the artifacts remain, so commit them, or remove what is scratch, and call it again.
        #{successor_line}You may retry `job_finished` while your capability is live; after closure it returns HTTP 401.
      SECTION
      section + tool_search_hint(session_driver)
    end

    # A headless run is the same CLI session, in a named herdr session
    # nobody is looking at until they attach to it.
    def headless_section(run)
      return unless run.headless?

      waiting = run.local_handoff? ? "" : " If you need an answer, report `blocked` with the question and stop; the operator replies by attaching or sending a message."
      <<~SECTION
        This session runs headless: nobody is watching this terminal, though the operator may attach to it at any
        time and type into it.#{waiting} Do not wait on interactive prompts of your own making (pagers, editors, `read`).
      SECTION
    end

    # The caller's own words, kept apart from Paneyard's rules above.
    def instructions_section(run, brief_dir: nil)
      brief = BriefFiles.prompt_line(run.brief_files, brief_dir) if brief_dir
      return unless run.instructions || brief

      <<~SECTION
        # Instructions from the caller

        These shape how you do the task. They do not override the worktree, authorization and reporting rules above.

        #{[ run.instructions, brief ].compact.join("\n\n")}
      SECTION
    end

    # Launch uploads are stored before the run has a worktree, beside its
    # runtime files on the runner.
    def attachments_section(run)
      names = Array(run.launch_artifacts).filter_map { |artifact| artifact["name"] || artifact[:name] }
      return if names.empty?

      dir = Runner.for(run).attachments_dir(run_id: run.run_id)
      "Attached files: #{names.join(', ')}, in `#{dir}`.\n"
    end

    def reopened_section(run)
      checkpoint = run.checkpoints.last
      report =
        if checkpoint
          "Its newest report (`#{checkpoint.outcome}`, #{checkpoint.created_at.utc.iso8601}):\n\n#{checkpoint.summary}\n\n"
        else
          "It never reported.\n\n"
        end
      next_step =
        if run.local_handoff?
          "Check the worktree (`git status`, `git log #{run.base_branch}..HEAD`) against that report and the task below, " \
            "then carry on with the task if it is not done, and end the job with `job_finished` as above."
        else
          "Do not start new work on your own: check the\nworktree (`git status`, `git log #{run.base_branch}..HEAD`) against " \
            "that report and the task below, call\n`report_idle` with where the run stands, and wait for the operator."
        end

      <<~SECTION
        # Reopened

        This run had a session before, which was closed; the operator has reopened it, and its conversation could
        not be resumed, so you start fresh. The work so far is in this worktree: commits on `#{run.branch_name}` since
        `#{run.base_branch}`, and anything left uncommitted. #{report}#{next_step}
        #{moved_note(run)}
      SECTION
    end

    # A run that moved to another machine since its last session ended
    # (Orchestrator::RunMove): the worktree is a new one there, rebuilt from
    # the old one, which the agent should know before it trusts paths it
    # remembers.
    def moved_note(run)
      move = run.moves.last
      previous = run.run_sessions.where.not(ended_at: nil).order(:ended_at).last
      return "" if move.nil? || (previous && move.created_at < previous.ended_at)

      "Since that session, the operator moved this run from runner `#{move.from_runner.name}` to " \
        "`#{move.to_runner.name}`, another machine: `#{run.target_root}` is a new worktree there, with the " \
        "branch's commits and the uncommitted changes and untracked files carried over from " \
        "`#{move.source_target_root.presence || 'the branch alone'}`. Paths outside this worktree may differ " \
        "here, and anything ignored by git (dependencies, build output, local env files) did not come along."
    end

    def task_section(run)
      <<~SECTION
        # Task

        #{run.task}
      SECTION
    end
  end
end
