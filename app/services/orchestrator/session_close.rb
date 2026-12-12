module Orchestrator
  # The operator ending a session they are finished looking at: kills the CLI,
  # closes its herdr workspace, and releases the concurrency slot. Until this
  # is called an idle session keeps both. JobFinalization also uses this path
  # after explicitly requested finalization with a verified merge or push. The worktree goes too if its work is
  # already pushed or merged; otherwise it stays for the operator to deal with.
  #
  # One place for the Herdr close action and the admin MCP close_session tool.
  module SessionClose
    class NoLiveSession < StandardError; end

    module_function

    # Returns { outcome:, worktree: "removed" | "kept" | "error", error: }.
    def call(run, strict_workspace: false, finalizing: false)
      session = run.live_session
      raise NoLiveSession, "Run #{run.run_id} has no live session." if session.nil?
      # A command session has no worktree to release: stopping it is all.
      if run.command?
        CommandSession.stop!(run, reason: "Closed by the operator.")
        return { outcome: session.reload.outcome, worktree: "removed" }
      end

      outcome = session.outcome.presence || "failed"
      workspace_id = session.herdr_workspace_id
      RunSessionRunner.finish!(session, outcome:, result: session.result, close_workspace: false)
      RunCompletion.call(run:, outcome:, summary: session.result)
      released = release(run, finalizing:)
      # Removing the worktree closed its workspace; a kept one is still open.
      # A headless session's workspace is its own named herdr session, which
      # goes either way (Runner::Local#close_workspace); in a shared one it is
      # only its own workspace, as for an interactive run.
      # A multi-repository job's worktrees are git's, so removing them closes
      # nothing: its workspace is closed either way.
      if workspace_id.present? && (released[:worktree] != "removed" || (session.headless? && !session.shared_herdr_session?) ||
          run.multi_repository?)
        runner = Runner.for(run)
        owner = RunSessionRunner.workspace_owner(session)
        strict_workspace ? runner.close_workspace!(workspace_id, **owner) : runner.close_workspace(workspace_id, **owner)
      end
      { outcome:, **released }
    end

    def release(run, finalizing: false)
      { worktree: (finalizing ? WorktreeJanitor.release!(run, finalizing: true) : WorktreeJanitor.release!(run)) ? "removed" : "kept" }
    rescue Runner::Error => error
      { worktree: "error", error: error.message }
    end
  end
end
