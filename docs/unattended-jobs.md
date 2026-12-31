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
| `files` | `{ "name": "text" }` | Long material the job is given as files: see **Brief files** below. Not opt-in authority: any caller may give them. |
| `clientKey` | text, up to 200 characters | Your own name for the job, unique in the workspace. A second `queue_run` with the same one queues nothing and answers with the run the first made, plus `duplicate: true`: a call whose answer was lost can simply be sent again. Not opt-in authority: any caller may give one. |
| `sessionTools` | `all` (default), `report` | Operator-only. `report`: the job's `/mcp/run` has only `report_idle`, `job_finished` and the permission prompt. `queue_run`, `list_runs`, `get_run`, `list_workspaces` and `send_session_message` are not in its `tools/list` and a `tools/call` of one is refused, decided on the server by the session's own run. Its server instructions and prompt name only the tools it has. `get_run` shows it in `jobConfig`; a local handoff's successor inherits it. A job queued without it has every tool, as the herdr plugin and other clients expect. |
| `extraMcpServers` | a list of names, `[]` for none | Operator-only. Which of the instance's extra MCP servers (`PANEYARD_EXTRA_MCP_SERVERS`, [process-backend.md](./process-backend.md#extra-mcp-servers-for-a-job-s-agent)) the job gets. Default: all of them. A name the file does not have gives nothing. Shown in `jobConfig`; inherited by a successor. Each server it gets has the job's `clientKey`, when it has one, in `PANEYARD_CLIENT_KEY`, beside `PANEYARD_SCRATCH`. |
| `herdrSession` | a name: `[a-z][a-z0-9-]{0,39}`, not `default`, not starting `pyd-` | `headless` only. Runs the job in that named herdr session, shared with other headless jobs, instead of one of its own. See [Sharing one herdr session](#sharing-one-herdr-session). |

```json
{ "name": "queue_run", "arguments": {
  "workspace": "restaurant-sim", "task": "Measure queueing at lunch peak …",
  "mode": "headless", "finishPolicy": "local_handoff",
  "instructions": "Follow the Lab protocol: write results/summary.json …",
  "artifacts": ["results/*.json"], "successors": 1, "driver": "codex" } }
```

A run session calling `queue_run` over `/mcp/run` cannot set `mode` or `finishPolicy`, and so cannot set `artifacts` or `successors` either, which need `local_handoff`. Nor can it set `sessionTools` or `extraMcpServers`: a session can never widen or narrow its own or another job's tools. Granting unattended authority is the operator's decision. A session passes that authority on only through `job_finished`'s `successor`, within its own workspace and budget.

The effective configuration is stored on the run (`runs.execution_mode`, `runs.finish_policy`, `runs.job_config`). `get_run` shows it as `mode`, `finishPolicy` and `jobConfig`, and every prompt of the run is built from it: the first launch, a reopen, a resumed conversation. `get_run`'s `promptPath` is the prompt file the latest session was given, on its runner.

## Brief files

`instructions` stops at 20,000 characters. For more (the briefs, reports and conflict output of several pieces of work a job has to combine), pass `files`:

```json
"files": { "brief.md": "…", "inputs/run-146.md": "…" }
```

- A name is a relative file name of letters, digits, `.`, `-` and `_`, with at most one directory level. No `..`, no absolute paths, nothing starting with a dot.
- Text only (valid UTF-8). At most 50 files, 200,000 characters each and 1,000,000 in all. A call past a limit is refused with the number and the limit, and queues nothing.
- Before each of the job's sessions starts, Paneyard writes them into `brief/` inside the job's scratch folder, replacing what was there. They are never in the worktree, so they cannot be committed, and they are removed with the scratch folder.
- The prompt's **Instructions from the caller** section gets one line naming the folder's absolute path and each file with its size in bytes. The session also has the path as `PANEYARD_BRIEF_DIR`.
- They work on the herdr and process backends, on any runner (an older remote runner fails the launch, saying so). A local handoff's successor gets the same files. A command session takes none.
- `queue_run` answers with each file's name and size, and so does `get_run` as `files`; neither returns the contents.

To tell whether a Paneyard takes files, look for `files` in `queue_run`'s input schema from `tools/list`.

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
- **Instructions from the caller.** Set by `instructions`, verbatim, prefixed with a line saying they cannot override the rules above; a job with `files` gets the line naming them there too.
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
- **Ends.** Close session, `job_finished`, a timeout or reconcile stop the named session with its processes, and delete it. A job in a shared session (`herdrSession`) closes only its own workspace instead.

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

## Sharing one herdr session

By default each headless job gets a session of its own, `pyd-<run>`. A caller that runs many, such as Lab, can put them all in one session it names, with `herdrSession` (for example `"lab"`), so the operator attaches once and sees every job:

- **One workspace per job.** Each job is still its own worktree, opened by herdr's `worktree.create` as its own workspace in that session. herdr groups them under the repository's primary workspace, so a session with jobs from several projects has a group per project.
- **Started once.** The first job to launch starts the session (`herdr --session <name> server`) if it is not running; later ones find it. The check and the start run under an exclusive file lock, `<runtime root>/herdr-sessions/<name>/ensure.lock`, so two jobs launching at once start one server.
- **Never stopped by Paneyard.** Every way a job ends closes only its own workspace: `job_finished`, Close session (`close_session`), a timeout, a crashed CLI, a failed launch, and the worktree janitor, which removes the worktree through the session while it runs (herdr's `worktree.remove` closes the workspace with it). The session stays up after its last job, for the next one or for the operator to stop with `herdr session stop <name>`. If it was stopped or lost anyway, its jobs' panes count as lost, as for a `pyd-` session, and the next job starts it again.
- **Same attach.** `get_run`'s `session.attach.command` is `herdr session attach <name>`.
- **Successors** of a local handoff inherit the session, as they inherit the rest of the job's configuration.
- **Runners.** A runner must report the `shared_herdr_sessions` capability, or the launch fails saying so: an older one would stop the whole session when a job ends.
- **Primary workspace and the lobby.** `worktree.create` also opens a workspace on the repository's own checkout in the session (the primary one the job workspaces are grouped under), and leaves it there. That is a shell in the shared session's herdr, not your own, so it does not collide with the workspace's lobby: the lobby opens in your herdr and is found again by the herdr ids Paneyard stored for it, never by the checkout's path. Switching the lobby's branch changes the checkout under that idle shell, which runs nothing. A `pyd-` session had the same primary workspace and lost it when it stopped; a shared one keeps it.

Confirmed on real herdr 0.9.3 before this was built: jobs' workspaces group under the project's primary workspace, and closing one job's workspace leaves the others running. Checked again with a scratch session: herdr did not reuse a closed workspace's id (`w5` came after closing `w1`–`w4`), and closing a closed one answers `workspace_not_found`. Ids start again if the session's server restarts (the smoke test below saw a job started after a restart given the id a finished job had stored), so Paneyard does not close a job's workspace a second time once `worktree.remove` has closed it, where the id might by then be another job's, and any other close of a job's stored id in a shared session (a lost pane, a finalization retry) goes ahead only while herdr's `workspace.get` still has that workspace on the job's own worktree.

`script/smoke_shared_herdr_session` checks this behaviour against the real herdr binary, with a scripted stand-in for the agent, in a scratch herdr setup: one server for four jobs in two projects, one primary workspace per project, finishing, stopping and timing out closing only their own workspace, one notification for a blocked agent, a stale id after a server restart, and a job without `herdrSession` keeping a session of its own.

## Waiting at a question

Nobody is watching a headless job, so when its agent stops at a question or an approval prompt (herdr's agent status `blocked`), the reconciler (every 30 s) sends a notification to your own herdr: *Run &lt;id&gt; is waiting for you*, with the attach command. It is sent once each time the status changes to `blocked`, not on every check. This applies to every headless job, shared session or not. For a run on a remote runner it goes to the herdr on that machine.

## Notifications

A job going idle (`report_idle`) or ending shows a desktop notification through herdr. Nobody is watching a [process-backend](./process-backend.md) job, so its notification is shown without a sound. Set `PANEYARD_UNATTENDED_NOTIFY` in the orchestrator's environment (with the plugin, its `.env`, then restart) to change that:

| Value | Process-backend job going idle or ending |
| --- | --- |
| `quiet` (default) | Notification, no sound. A `failed` or `blocked` one is silent too. |
| `sound` | Notification with sound: `done`, or `request` for `failed` and `blocked`. |
| `off` | No notification. |

An unrecognised value is read as `quiet`. Every herdr-backend job, interactive or [headless](#headless-a-named-herdr-session-you-can-attach-to), keeps its sound whatever the value, as does a process-backend session you have taken over (`paneyard takeover`). Other notifications, such as a prompt that may be unsent, are not affected.

## Inspecting, stopping, failure

- **Inspect.**
  - `list_runs` has `mode` and `finishPolicy`. It still lists only active runs by default; pass `includeFinished`, or `runIds` for particular runs whatever their status.
  - `get_run` adds `jobConfig`, `promptPath`, `handoff`, `successorRunIds`, `handoffFromRunId`, `expectedBaseSha`, and `session.attach`/`session.herdrSession`. Checkpoints, `transcripts` and `lastScreen` work as before.
  - The named session's own herdr log is in `<runtime root>/herdr-sessions/<name>/herdr-session.log`.
- **Stop.**
  - `close_session` stops a running job, its CLI and its named session (only its workspace, in a shared one), and frees the slot.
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
