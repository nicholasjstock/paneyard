# Unattended jobs: caller instructions, headless sessions, local handoff

Everything here is opt-in, per run, and only through `/mcp/admin`. Without it a job is what it always was: an interactive session in your herdr that reports with `report_idle` and waits for you to review it. Paneyard runs the job: its worktree, its session, its state and the evidence it leaves. Workflow state, such as which research loop a job belongs to and whether to run another iteration, stays with the caller (for example Simulation Workbench's Lab).

## Queuing one

`queue_run` takes these on top of its usual arguments (`task`, `workspace`, `baseBranch`, `driver`, `model`, `runner`, `after`):

| Argument | Values | What it does |
|---|---|---|
| `instructions` | text, up to 20,000 characters | Added to the agent's prompt as its own section, **Instructions from the caller**, after Paneyard's rules and before the task. |
| `finishPolicy` | `operator_review` (default), `local_handoff` | `local_handoff` lets the session commit locally on its own branch and end itself with `job_finished`. No push or merge is needed. |
| `mode` | `interactive` (default), `headless` | `headless` runs the same CLI session in a dedicated named herdr session. Nothing appears in your herdr until you attach. |
| `artifacts` | worktree-relative paths or globs | `local_handoff` only. Saved when the job finishes, whether git ignores them or not. |
| `successors` | 0–10 | `local_handoff` only. How many follow-up jobs the session may queue, as a chain. |
| `timeoutMinutes` | 1–10080 | Ends the session as failed if it still holds its slot this long after starting. Headless jobs default to 240. |

```json
{ "name": "queue_run", "arguments": {
  "workspace": "restaurant-sim", "task": "Measure queueing at lunch peak …",
  "mode": "headless", "finishPolicy": "local_handoff",
  "instructions": "Follow the Lab protocol: write results/summary.json …",
  "artifacts": ["results/*.json"], "successors": 1, "driver": "codex" } }
```

A run session calling `queue_run` over `/mcp/run` cannot set `mode` or `finishPolicy`, and so cannot set `artifacts` or `successors` either, which need `local_handoff`. Granting unattended authority is the operator's decision. A session passes that authority on only through `job_finished`'s `successor`, within its own workspace and budget.

The effective configuration is stored on the run (`runs.execution_mode`, `runs.finish_policy`, `runs.job_config`). `get_run` shows it as `mode`, `finishPolicy` and `jobConfig`, and every prompt of the run is built from it: the first launch, a reopen, a resumed conversation. `get_run`'s `promptPath` is the prompt file the latest session was given, on its runner.

## What the prompt contains, and what a caller can change

Paneyard writes the prompt (`Orchestrator::RunPrompt`). A caller changes it only in these ways:

- **Header** (run id, worktree, branch, base commit, "follow the repo's AGENTS.md"). Paneyard's own; not adjustable.
- **Changes and authorization.** Fixed text, chosen by `finishPolicy`:
  - `operator_review`: leave changes uncommitted; commit, push and merge only when asked.
  - `local_handoff`: commit locally on this branch; never push, merge, rebase the base branch or open a PR; never touch the operator's checkout.
- **Reporting and finishing.** Fixed text, chosen by `finishPolicy`:
  - `operator_review`: `report_idle` and wait; `job_finished` only on an explicit request, after a merge or push.
  - `local_handoff`: `report_idle` for progress, without waiting for an answer. End the job yourself with `job_finished` (`outcome` `done`, `failed` or `blocked`). This section names the run's artifacts and its successor budget.
- **Headless note.** Added by `mode: headless`: nobody is watching, the operator may attach, don't wait on interactive prompts.
- **Attachments**, then **Reopened** (on a fresh restart of a reopened run). Not adjustable.
- **Instructions from the caller.** Set by `instructions`, verbatim, prefixed with a line saying they cannot override the rules above.
- **Task.** Set by `task`.

## Headless: a named herdr session you can attach to

A headless run's session is the ordinary interactive CLI, `claude` or `codex`, started exactly as for an interactive run. The difference is where: a herdr server of its own, `herdr --session pyd-<run> server`, rather than your herdr. Paneyard starts that server when the run launches, makes the worktree and layout in it, starts the agent and types the prompt. Your herdr shows nothing. Everything Paneyard already did for a pane still works the same way:

- reports;
- `send_session_message`;
- reconcile;
- transcripts;
- resuming on reopen.

There is one agent process, one run id, one worktree and one conversation, whether or not anyone is attached.

- **Attach.** `get_run`'s `session.attach.command` is `herdr session attach pyd-<run>`. Run it on the run's runner, in a terminal that is not itself a herdr pane: herdr refuses nested clients unless that is enabled in its config. You then see the agent's real pane and can type into it to take over.
- **Detach.** herdr's detach, prefix+q (`ctrl+b q` by default), leaves the session running.
- **Ends.** Close session, `job_finished`, a timeout or reconcile stop the named session with its processes, and delete it.

Verified live on herdr 0.9.3 with an isolated config, not your herdr:

- `herdr --session <name> server` starts a headless server with its own socket.
- `workspace.create`, `worktree.create` and `agent.start` work on that socket; `claude` was detected with no client attached.
- `herdr session attach <name>` (under a pty) showed its workspace. prefix+q detached, with the client exiting 0, and the pane's process kept the same pid and kept running through two attach/detach cycles.
- `herdr session stop` killed it.

This is **interactive attachment**, not a log viewer. There is no separate non-interactive CLI launcher (`claude -p`, `codex exec`).

Supported: `claude` and `codex`, on the local runner. A remote runner needs this version of Paneyard (it must report the `herdr_sessions` capability, or the launch fails saying so) and herdr installed there. The session lives on that machine, so attach there, or try herdr's own `herdr --remote <ssh-target> --session <name>`, which Paneyard has not verified. `move_run` refuses headless runs. A sandbox without `--real-herdr` uses fake named sessions under its root.

## Local handoff: finishing without a push or merge

Under `local_handoff` the session calls `job_finished` itself, with:

- `summary`;
- optional `outcome`: `done` (default), `failed` or `blocked`;
- `artifacts`, adding to the run's own;
- `successor`: `{ "task": … }`.

Paneyard (`Orchestrator::JobFinalization`, `Runner::Handoff`) then:

1. **Checks** that the worktree's HEAD is the tip of the run's branch, and that nothing uncommitted remains outside the artifacts. Modified, staged and untracked files all count; ignored files do not. If anything is left, it **refuses** while the session can still act, naming the files. Unsaved work is never discarded.
2. **Saves the artifacts** to `<runtime root>/<run>/artifacts/<path>`, with sizes and SHA-256s; ignored files count. The runtime root is `PANEYARD_RUNTIME_DIR`, or `tmp/run_sessions`. A pattern that matches nothing refuses the handoff.
3. **Records the handoff** on the session (`get_run`'s `handoff`): the candidate commit, the merge base, commits ahead, the artifacts and any successor. It also adds the final checkpoint.
4. **Queues at most one successor per session**, if the run's `successors` budget allows. A retry, or a race, finds the one already queued (`runs.handoff_key`). The successor is pinned to the parent's workspace, runner, driver, model, mode, policy, instructions and artifacts, with one fewer successor. Its base branch is the parent's branch, and its `expectedBaseSha` is the candidate commit. It starts from exactly that commit, which has to still be in that branch.
5. **Shuts down** through the usual path once the response is delivered (`JobFinalizationJob` → Close session): it rechecks the commit and saves the artifacts again, stops the CLI and its named session, and frees the slot. The worktree is **removed** only when the commit and saved artifacts are all it holds. Otherwise it is **kept**, for example when ignored build output remains, and `handoff.worktree` says which. The branch is never deleted. A kept worktree goes on the janitor's usual rule, once its work is merged or pushed.

The run becomes `completed`, `failed` (outcome `failed`) or `stopped` (outcome `blocked`). Merging the candidate, pushing it and opening a PR remain separate operator decisions.

## Inspecting, stopping, failure

- **Inspect.**
  - `list_runs` has `mode` and `finishPolicy`. It still lists only active runs by default; pass `includeFinished`, or `runIds` for particular runs whatever their status.
  - `get_run` adds `jobConfig`, `promptPath`, `handoff`, `successorRunIds`, `handoffFromRunId`, `expectedBaseSha`, and `session.attach`/`session.herdrSession`. Checkpoints, `transcripts` and `lastScreen` work as before.
  - The named session's own herdr log is in `<runtime root>/herdr-sessions/<name>/herdr-session.log`.
- **Stop.**
  - `close_session` stops a running job, its CLI and its named session, and frees the slot.
  - `cancel_run` stops a queued one.
- **Timeout.** Once `timeoutMinutes` have passed since the session started, the reconciler records a `failed` checkpoint and ends the session. A session that has already called `job_finished` is exempt.
- **Process exit or crash.** The reconciler (every 30 s) ends the session with its last reported outcome, or `failed` if it never reported.
- **Restart.** A named herdr session is in its own process group, so restarting Paneyard leaves it running, and the reconciler picks it up again. If the named session itself is gone (stopped, crashed, rebooted), its pane counts as lost and the run ends with its last report. **Reopen session** brings the run back in a new named session of the same name, resuming the CLI conversation where the worktree is unchanged.

## Limits found

- The attach command must run on the runner's machine, outside a herdr pane, or with nesting enabled in herdr's config.
- Named-session socket paths must fit a Unix socket (about 108 bytes), so names are `pyd-<run id without "run-">`.
- Headless sessions run in herdr's login shell, like interactive ones, so the CLI's config is your login shell's.
- No cost or token accounting, as for every session.
- `codex` headless was exercised only through the fake herdr and fake agent. A live `codex` launch in a named session is the same code path as an interactive one, but has not been run.
