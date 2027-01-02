# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). The project has no tagged releases yet.

## [Unreleased]

The first public version. It includes:

### A small tool set for a job's session

- `queue_run`'s `sessionTools` (operator-only): `report` gives the job's `/mcp/run` only `report_idle`, `job_finished` and the permission prompt. The other tools are not listed and are refused when called, decided by the capability's own run; the server instructions and prompt name only what the session has. Default `all`, as before. Inherited by a local handoff's successor and shown in `get_run`'s `jobConfig`.
- `queue_run`'s `extraMcpServers` (operator-only): which of the instance's extra MCP servers a job gets, by name (default all). Each server's environment also gets the job's `clientKey` as `PANEYARD_CLIENT_KEY` when it has one.

### Session events

- `get_run`'s `eventsFrom` (and the runner method `events`) answers a session's structured events, `{ schema, from, next, events, agentStatus, exited, source }` ([docs/session-events.md](./docs/session-events.md)): `message`, `thinking`, `input`, `tool_call`, `tool_result`, `status`, `note`, paged by a stable `seq`, with a cap per field and per read and `clipped` when cut. A process-backend session, running or ended (earlier launch attempts included), reads its `events*.jsonl`; a herdr session reads the CLI's own session log while it runs and the saved copy after, else answers no events with a `reason`.
- `transcriptFrom` answers for an ended process-backend session too. The rendered transcript lines (`paneyard attach`, `transcriptTail`) are now rendered from the same events, with the same text except that a long assistant message is cut per part.

### Command sessions

- A run with no agent ([docs/operating.md](./docs/operating.md#command-sessions)): `queue_run` with `kind: "command"` (operator-only) runs `command` with `sh -c` in a `git clone --shared` of the workspace detached at `ref` (a branch, commit, or an origin ref such as `refs/pull/N/head`), in its own process group (`script/command_session`), with its log, `$PANEYARD_OUT` for result files, `env`, and with `port: true` a free port in `$PORT`. Nothing merges back. It ends with its exit status, at its timeout (default 60 minutes, a day for `longLived`/`port`), or by `cancel_run`, which kills its whole process group.
- `get_run`'s `command` (state up or ended, exit status, commit, port, log tail, out files) and `outFile`; `paneyard attach` follows its log; `paneyard command ... -- COMMAND` queues one from a terminal; the plugin marks it `command`.
- Its own slots, per runner (`PANEYARD_MAX_CONCURRENT_COMMANDS`, default 4), none for a long-lived one, and never an agent slot. Needs no herdr.
- Migration: `run_sessions.exit_status`, `run_sessions.port`.

### Process backend

- A process-backend job's idle and end notifications have no sound; `PANEYARD_UNATTENDED_NOTIFY` (`quiet` by default, `sound`, `off`) changes that. Herdr jobs are unchanged.
- A second session backend that needs no herdr ([docs/process-backend.md](./docs/process-backend.md)): `Runner::Process` runs the agent headless -- `claude -p` with stream-json in and out, or one `codex exec --json` per input -- as a detached process (`script/process_session`) whose output goes to per-session files, in a plain git worktree. It survives a restart of Paneyard, which finds it again from its pid and files. Status, the CLI's session id and, new, cost and token usage (`get_run`'s `session.usage`) come from the stream; `get_run`'s `transcriptTail` stands in for the screen; reopen resumes with `--resume`; `send_session_message` still works.
- Chosen per job (`queue_run`'s `backend`), per workspace and per instance (`update_settings`' `defaultBackend`, with or without `workspace`); herdr stays the default. Layouts and panes are not offered on it, and `move_run` refuses it.
- A permission a headless claude needs goes through `--permission-prompt-tool` to `/mcp/run`'s `permission_prompt`, which denies it for now and keeps the question as a note on the run (`deniedPermissions`); the run is reported `blocked` only if the session then ends its turn without finishing. codex's exec mode has no such hook.
- `bin/paneyard attach <run>` (the plugin CLI) is a live view of a process-backend job that leaves it running: its transcript as it grows, its status and its reports, read through `get_run`'s new `transcriptFrom` (so a job on a remote runner works too); a line typed there is sent with `send_session_message`, said to be queued while the agent is mid-turn; ctrl+c detaches.
- `bin/paneyard takeover <run>` (or `/takeover` in the attach view; `take_over_session` on `/mcp/admin`) stops a process-backend session and resumes its conversation interactively in the operator's terminal, recording the take-over (`run_sessions.taken_over_at`).
- Migration: `workspaces.default_backend`, `run_sessions.usage`, `run_sessions.taken_over_at`.
- Without herdr end to end: `bin/paneyard start|stop|status|restart` runs the plugin's daemon from a clone, with state in `~/.local/state/paneyard` and settings in `~/.config/paneyard` (the herdr plugin's directories when they already hold an instance); `bin/paneyard service install|uninstall` writes a systemd user unit or launchd agent that starts it at login; `bin/paneyard setup [--yes]`, sharing the herdr action's code, registers `/mcp/admin` with claude and codex. A job that names no backend gets `process` where the runner's herdr does not answer (the runner's `ping` reports `herdr`), and `get_settings` shows `effectiveDefaultBackend` and why.

### herdr plugin

- `herdr plugin install nicholasjstock/paneyard` installs Paneyard as a herdr plugin: its build installs gems into the managed checkout, and a daemon it owns runs `bin/production` with the databases, logs, a generated `secret_key_base` and a port chosen once and kept in herdr's plugin state directory. No `bin/setup`, `bin/service` or credentials to manage.
- Actions and popups for queueing a job for the repository and branch the focused pane is in (registering it as a workspace when needed), listing jobs, reading reports, jumping to a job's herdr workspace, closing or reopening its session, editing the workspace layout, and registering `/mcp/admin` with Claude Code or Codex.
- Settings from `$(herdr plugin config-dir paneyard)/.env`, written as a commented sample on first start.
- `PANEYARD_REMOTE_URL` (with `PANEYARD_REMOTE_PATHS`) makes the plugin drive a Paneyard running on another machine instead of starting its own.
- The queue popup defaults to the agent running in the focused pane, and the model it is on now (read from the CLI's session log, so `/model` switches count), and offers the driver's models to pick another (`list_models` on `/mcp/admin`; `queue_run` takes `model`).
- `close_session`, `reopen_session`, `list_models` and `update_workspace_layout` on `/mcp/admin`, `PANEYARD_RUNTIME_DIR`, and each run's herdr workspace id and follow-up relationships in `list_runs`/`get_run`.
- A workspace's lobby: the plugin's lobby action (and `open_lobby` on `/mcp/admin`) opens an agent on the repository's own checkout, connected to `/mcp/admin`, on the branch the checkout is on, or another branch or a pull request's (`#123`). Opening it on another branch switches the checkout, only when tracked files have no uncommitted changes. It holds no job slot, and `list_workspaces` and the jobs popup show it while it is open.

### Repositories, base branches and herdr worktrees

- A workspace is any existing git checkout plus a default base branch (`repository_path`, `default_base_branch`), registered directly (`register_workspace` takes `path`, and optionally `name` and `defaultBaseBranch`). No `<root>/main` layout, no need to have the default branch checked out; the default is detected from the repository (origin's HEAD, `init.defaultBranch`, `main`/`master`).
- Checkouts on demand: a workspace is a name and an origin, checked out per runner (`workspace_checkouts`), the local one no different from a remote one. A runner without a checkout clones the origin into its projects directory (`PANEYARD_PROJECTS_DIR`, default `~/Source`, asked for by `paneyard.setup`; sent by a remote runner with `register_runner`) when a job launches or moves there, or the lobby opens there. `register_workspace` and `create_workspace` take a `runner`, so a repository that exists only on another machine registers there. The `projects_dir` setting became the local runner's projects directory.
- Each run records its own `base_branch` (`queue_run`'s `baseBranch`, or the plugin queue popup's branch; default the workspace's), validated when queued. Runs of one workspace can start from different branches at once, and each merges back into its own.
- herdr creates and removes run worktrees (`worktree.create` / `worktree.remove`), wherever its config puts them, and the worktree's herdr workspace is the run's session workspace.
- Cleanup judges a worktree against its run's base branch, and only ever touches Paneyard's own runs' worktrees, never other worktrees of the repository or the checkout itself.
- Existing `<root>/main` workspaces migrate to `repository_path = <root>/main`, `default_base_branch = main`; existing runs to `base_branch = main`.
- Launch attachments are stored beside a run's runtime files instead of in the repository.

### Run dependencies and the Paneyard skill

- `queue_run` takes `after`: runIds in the same workspace and base branch whose work the new run builds on. It stays queued, holding no slot, until each one's commits are merged into that base branch (read from git: the branch has commits of its own, all in the base), and only then gets its worktree, from the base including that work. Unknown runs, runs in another workspace or on another base branch, failed or stopped runs, and cycles are refused. A run whose dependency failed or stopped unmerged waits as blocked. `list_runs`, `get_run` and the plugin's jobs popup show `after` and the waiting or blocked state with its reason. Schema: `runs.dependency_run_ids` (JSON, default `[]`).
- `update_run_dependencies` on `/mcp/admin` (and `s` on a waiting job's screen in the plugin) re-points a waiting run or releases it.
- `skills/paneyard/SKILL.md`: a short skill that teaches an agent to queue jobs well. `paneyard.setup` prints the command that links it into Claude Code.

### Removed

- Rails credentials setup. Production now generates its only required secret, `secret_key_base`, beside the instance's databases on first start.
- Telegram remote control was removed in favor of external Herdr-native control surfaces. This includes its adapter, polling and pane-streaming jobs, configuration, persistence, sandbox mode, test server and platform-neutral remote-control layer.
- Session environment: no pane gets env from Paneyard. claude's MCP capability is in its config file, codex's in a `-c` header override. With it went workspace environment variables (`record_workspace_env_var`), GitHub App token minting (`GITHUB_APP_*`), and the opencode driver, whose MCP config could only travel through env.

### Runs and sessions

- Workspaces: register an existing repository checkout and its default base branch. Runs, sessions, reports and worktrees are scoped to their workspace.
- A global run queue with a concurrency cap (`PANEYARD_MAX_CONCURRENT_RUNS`, default 4), dispatched oldest first.
- One git worktree per run, on a `paneyard/<name>` branch created from that run's local base branch.
- One live, interactive agent session per run, in a herdr pane rooted in its worktree, with `claude` (Claude Code) or `codex` as the driver and a per-driver default model (`PANEYARD_*_MODEL`) or a model picked per run.
- Sessions leave changes uncommitted; commit, push and merge into `main` each happen only when the operator asks for that step.
- Reports: a session calls `report_idle` (`done`, `blocked`, `failed`) with a Markdown summary each time it stops, and reports accumulate as checkpoints on the run screen.
- A message box on the run screen that types into the live session, and **Close session** to end it and free its slot.
- `send_session_message` on `/mcp/admin` and `/mcp/run`: when the operator asks an agent to pass something on to another running job, it types the message into that job's live session through herdr, refusing a session that is not live, still starting, or waiting at a permission prompt. From a run, only other runs of the same workspace.
- **Reopen session** queues a closed run again on its existing branch, restores its kept worktree or recreates one, and resumes the previous CLI conversation where possible; otherwise it starts fresh with the task and latest report.
- Attachments added at launch are handed to the session as file paths.
- Reconciliation that notices within about 30 seconds when a session dies without reporting, and keeps the agent pane's last screen when a launch fails.
- A slow herdr `agent.prompt` no longer fails a launch. It gets its own 30 s timeout (other herdr requests keep 5 s), is never resent, and when it still times out the launch watches whether the agent picked the prompt up, failing only if the agent never showed any activity, with what it saw. herdr not running still fails at once. Every launch logs how long `agent.prompt` took.
- An agent that never shows any sign of its prompt, through every Enter, whether or not `agent.prompt` answered in time, is no longer left as a live, idle session that never starts its task: its CLI is stopped and started again once in the same pane with the prompt sent afresh, and the launch fails, saying what it saw, if the second start never picks it up either.
- Each prompt the CLI loses is recorded on its session (`lost_prompts`, in `get_run`, and a `[lost-prompt]` log line) with herdr's and the CLI's versions, the pane's screen, and the bytes left unread in the CLI's terminal input (some: herdr wrote it and the CLI never read it; none: it never arrived), so it shows whether the restart workaround still fires and whether herdr or the CLI is at fault.
- Every session keeps its agent pane's last screen (`last_screen`, in `get_run`), read just before Paneyard kills its CLI or closes the pane: on Close session, a CLI that exited, or a failed launch. Restarting a CLI that lost its prompt logs what its pane showed.
- Every session saves a copy of the CLI's own conversation transcripts (claude's project directory for the worktree, codex's rollouts that ran there) beside the run's runtime files when it ends, and lists them in `get_run` (`transcripts`). The CLIs prune their own copies, and a session whose CLI never began a conversation is logged as having kept none.

### Worktree cleanup

- A worktree janitor that removes a run's worktree (keeping its branch) once its session is over and its work is clean and merged or pushed, on Close session and on a ten-minute sweep.
- Worktrees with uncommitted or unpushed work are kept and flagged indefinitely.

### Configuration

- Per-workspace herdr layouts (tabs and split panes with commands), edited from the plugin's layout popup, defaulting to the agent alone.

### Integrations

- `/mcp/run`, a per-session authenticated MCP endpoint wired into every session.
- `/mcp/admin`, an unauthenticated loopback MCP endpoint for the operator's own MCP clients and the herdr plugin: `queue_run`, `list_runs`, `get_run`, `list_workspaces`, `register_workspace`, `update_workspace_layout`, `close_session`, `reopen_session`, `list_models`, and `ping`.
- `create_workspace` on `/mcp/admin`: gets a project ready and registers it in one call, from whatever exists -- nothing yet (a new directory, `git init` on `main` with a first commit, its GitHub repository as `origin` via `gh repo create`, private by default), a GitHub repository not cloned here (`gh repo clone`), or a local directory or repository without a GitHub one (only the missing steps; nothing but the README and AGENTS.md stub is ever committed). It checks everything first and does nothing if anything is wrong; on a later failure it removes only a directory it made, and calling it again carries on.
- **New workspace** in the plugin's menu (`paneyard.project`): a project name, `owner/name` or path, through `create_workspace`; asks for the projects directory the first time and saves it; then hands off the first task or opens the lobby.
- `get_settings` / `update_settings` on `/mcp/admin`: operator settings kept in the database, applied without a restart: `projectsDir` (where `create_workspace` puts a project given no path; unset, it asks) and `defaultGithubOwner`. Schema: `settings` (`key`, `value`).
- `register_workspace` on `/mcp/admin`: registers a workspace from your own agent or the plugin, given the repository's path (or a directory or linked worktree in it). It checks everything first, creates nothing if anything is wrong, and returns every problem with how to fix it.
- `queue_run` over `/mcp/admin` now requires `workspace` instead of falling back to the oldest workspace, and `/mcp/admin` has server instructions for the flow: find the workspace for this repository, register it if missing, then queue. From inside a run it still defaults to the run's own workspace.

### Security

- Loopback-only by default: Puma binds `127.0.0.1`, and production answers only loopback `Host` names (DNS-rebinding protection, `PANEYARD_ALLOWED_HOSTS` to extend). See `SECURITY.md`.

### Operations and development

- `bin/dev` for development and `bin/service` for a daemonized long-running instance, whose `restart` refuses to replace a working instance with code that fails a production boot check (`bin/preflight`).
- `bin/sandbox`: an isolated instance with a fake herdr and fake agent that spends no model usage, with opt-in real herdr.
- `bin/verify`: specs, RuboCop, boot smoke test, an end-to-end sandbox run, and security audits in one command.
- Released under the MIT License.
