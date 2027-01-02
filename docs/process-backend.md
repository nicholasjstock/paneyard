# The process backend: sessions without herdr

Paneyard is a herdr plugin and herdr stays its default backend where herdr
is present. The process backend is a second way to run a job's session that
needs no terminal manager at all: the agent CLI runs headless, as a detached
process on the runner, and everything Paneyard knows about it comes from its
machine-readable output. A job chooses it, or gets it on a machine without
herdr; nothing else changes for the jobs that don't.

## Without herdr, end to end

On a machine with no herdr, every step works without it:

- **Install and run:** a clone, `bin/setup`, then `bin/paneyard start`
  (`stop`, `restart`, `status`): the herdr plugin's own daemon
  (`PaneyardPlugin::Daemon`), detached, writing the same `url` file. Outside
  herdr its state is `~/.local/state/paneyard` and its settings
  `~/.config/paneyard/.env` (`PaneyardPlugin::Paths`; XDG overrides apply),
  unless those hold no instance and the herdr plugin's directories do, when
  it keeps using those. `bin/herdr-plugin config-dir` prints the one in use.
- **Keep it running:** `bin/paneyard service install` writes a systemd user
  unit (`~/.config/systemd/user/paneyard.service`) or a launchd agent
  (`~/Library/LaunchAgents/dev.paneyard.plist`) that runs `paneyard start` at
  login (`PaneyardPlugin::ServiceUnit`), with the installing shell's PATH; it
  never kills what the daemon leaves running (`KillMode=process`,
  `AbandonProcessGroup`), so process sessions outlive a stop as they outlive
  a restart. `service uninstall` stops and removes it.
- **Connect the agents:** `bin/paneyard setup [--yes]`, the CLI form of the
  herdr action `paneyard.setup` (the same code, `Cli#configure_mcp_clients`):
  it shows what each detected CLI has and what would change, then runs
  `claude mcp add --transport http -s user paneyard <url>/mcp/admin` and
  `codex mcp add paneyard --url <url>/mcp/admin`, leaving an up-to-date
  entry alone and replacing one with a stale URL.
- **Jobs:** a run that names no backend, on a workspace and instance that
  name none, gets `process` when the run's runner reports no herdr answering
  (`Runner::HerdrPresence`, in the runner's `ping` as `herdr`); see
  [Choosing it](#choosing-it).

Still herdr-only, as before: layouts, the lobby (`open_lobby`), `mode:
headless` and `herdrSession`, the plugin's popups, and desktop notifications.

## What herdr does for Paneyard, and what replaces it

| herdr's part | used for | process backend |
| --- | --- | --- |
| process and pty ownership (`agent.start`) | the CLI runs in a pane herdr owns; the session's pid is the pane's foreground group | `script/process_session`, spawned detached in a process group of its own (`pgroup: true`), runs the CLI with stdout and stderr going to files. The group leader's pid is the session's pid, as before, so `terminate` (SIGTERM to the group) and `process_alive?` are unchanged. A restart of Paneyard does not touch it. |
| worktrees (`worktree.create/open/remove`) | herdr makes the run's worktree where its config says and opens it as the run's workspace | plain `git worktree add`, at `<repository's parent>/.paneyard-worktrees/<repository>/<branch>`, with the same rules as before (`Worktrees.base_branch_problem`, `expected_base!`, an existing branch checked out as it is, a kept worktree reused). The worktree is marked in its git admin directory, so the janitor's removal is `git worktree remove` instead of herdr's (`Worktrees.remove!`). The safety rules -- clean, and saved in the base branch or a remote -- are the same code. |
| agent status (`agent.get`: idle, working, blocked, done) | `RunSessionRunner.refresh!` records it; `send_session_message` refuses a blocked agent | read from the stream: an input not yet answered (a `paneyard_input` event with no `result` after it for claude, no `paneyard_turn_end` for codex), or one still waiting in the inbox, is `working`; otherwise `idle`. A permission the agent needs is not a screen state any more but a call to Paneyard (see below), so this backend never says `blocked`: it reports it. |
| the CLI's session id (`agent.get`'s `agent_session`) | `--resume` on reopen | claude's `system`/`init` event's `session_id`; codex's `thread.started` `thread_id`. Read during the launch, so the session row has it at once. |
| sending input (`agent.prompt`) | the first prompt; `RunSessionRunner.prompt!`; `send_session_message` | a file in the session's `inbox/`, delivered in order by `script/process_session`: to claude's stdin as a stream-json user message (`--input-format stream-json`), or as the next `codex exec ... resume <thread> -` turn. Input sent while the agent works waits, as typed input waits in a TUI. |
| reading the screen (`pane.read`) | `last_screen`, launch-failure diagnostics, `get_run` | the tail of the transcript, rendered from the stream as plain lines (`Runner::Process.snapshot`); `get_run` shows it as `transcriptTail` while the session is live, and `last_screen` keeps it when the session ends. |
| layouts (`SessionLayout`: tabs and splits) | extra panes beside the agent (a log tail, a dev server) | **not offered.** |
| notify (`notification.show`) | desktop notifications on report and finish | unchanged: still sent to herdr, best effort. With no herdr running, there is no notification (the report is still recorded), and the miss is logged once (see "Without herdr"). |

Not offered, and why:

- **Layouts and panes.** A layout is panes in a herdr workspace, and the
  process backend has no workspace or terminal to put them in. Supervising
  extra processes (a dev server) would be a new feature, not a replacement.
- **Watching the live TUI and typing into it.** A headless CLI has an event
  stream, not a screen. The operator reads the transcript tail and reports,
  sends input with `send_session_message`, follows it live and types to it
  with `paneyard attach`, or takes the session over interactively with
  `paneyard takeover` (below).
- **Moving a run to another runner** (`move_run`) is refused for a
  process-backend run, as it is for a headless herdr run: neither has been
  built for it yet.

## How a session runs

Each session has a directory, `<runtime root>/process-sessions/<key>`, and
its herdr-shaped ids (workspace, tab, pane) are all `process//<key>`. The
runner (`Runner::Local`) routes every session call by that prefix to
`Runner::Process`, as it routes a named herdr session's calls by theirs, so the
orchestrator stores and hands back ids exactly as it always did and never
branches on the backend. The directory holds:

- `launch.json` (mode 0600): the driver, the command, the worktree, the MCP
  URL and capability, the resume id;
- `inbox/` and `inbox/delivered/`: inputs, one JSON file each;
- `events.jsonl`: the CLI's stream-json stdout line by line, plus the
  supervisor's own `paneyard_input`, `paneyard_turn_end` and `paneyard_exit`;
- `stderr.log`, `supervisor.log`, `pid`.

**claude** runs once, as

```
claude -p --input-format stream-json --output-format stream-json --verbose \
  [--model M] --permission-mode bypassPermissions --add-dir <worktree> \
  --mcp-config <mcp.json> --strict-mcp-config [--resume <id>] \
  --permission-prompt-tool mcp__paneyard__permission_prompt
```

-- `SessionArgs.claude_args`, the flags established live for the interactive
session, in print mode -- and stays up between turns, reading more user
messages from stdin. The session ends when claude exits.

**codex** has no streaming input in `exec` mode, so each input is a process
of its own:

```
codex exec --json [--model M] -s danger-full-access -c <the same overrides> -C <worktree> -
codex exec --json [--model M] -s danger-full-access -c <the same overrides> resume <thread> -
```

with the input on stdin. Options go before `resume`, which takes no `-s` of its
own (`codex exec resume --help`, codex 0.171). The session lasts until it is
stopped; a first turn that never starts a thread (a resume of a conversation
codex does not have) ends it, so the launch fails over to a fresh start.

**Its scratch folder** (`Runner::Scratch`, `<runtime root>/scratch/<run id>`,
a realpath) is the CLI's `TMPDIR` and `PANEYARD_SCRATCH`, set in the
supervisor's environment, so every command the agent runs inherits it. It is
the job's alone, and goes with the worktree: removed when `WorktreeJanitor`
removes it, kept while a kept worktree is. (A herdr-backend session gets the
same folder through its CLI's config, claude's `--settings` `env` or codex's
`shell_environment_policy.set`; a command session's goes with its checkout.)

**Paneyard does not depend on the locale it is started with.** A Paneyard
started with no `LANG` or `LC_*` (a supervisor's `env -i`) once gave
`script/process_session` Ruby's US-ASCII default, and a job whose brief held
one character outside ASCII died before its session started. The script (and
`script/command_session`, the plugin CLI and the fake agent) now read and
write every file and pipe as UTF-8 by their own choice, as Rails already does
for the server; bytes that are not valid UTF-8 are replaced with U+FFFD, with
a line saying so in the session's `supervisor.log`, rather than ending the
job. The children Paneyard starts for a job (the CLI and its shell, a headless
herdr session, a command session) get `LANG=C.UTF-8` (`en_US.UTF-8` on macOS)
when their environment sets none of `LANG`, `LC_ALL` and `LC_CTYPE`, and are
untouched when it sets one (`Runner::Locale`). A launch that still dies of an
encoding error says so in its first line: the brief could not be read in the
encoding in use, and which.

**When the session ends** (closed, finished, timed out, its process lost or
its launch failed), `RunSessionRunner.finish!` has the runner stop what the
job left running, `stop_leftovers` (`Runner::Leftovers`): the session's own
process group is already stopped, but a server the agent's shell started with
`nohup`, `setsid` or its own process group is not in it. A process is the
job's when it is this user's and carries the job's `PANEYARD_SCRATCH`, or its
working directory is in the scratch folder, or it has no terminal and its
working directory is in the job's worktree; never this process or its
ancestors, so another job's processes and the operator's own (a shell in a
terminal) are left alone. SIGTERM, then SIGKILL after five seconds; what was
stopped is added to the session's result. Linux reads `/proc`; macOS uses
`ps -E` and `lsof`.

The prompt tells the agent to put scratch files in `$TMPDIR` and leave the
cleanup to Paneyard, since a cleanup command at the end of a job (`kill ...;
rm -rf ...`) is exactly what Claude Code still asks permission for in bypass
mode (allowed now, see "Permissions").

In a sandbox (`PANEYARD_SANDBOX=1`), `Leftovers` stops only processes the
sandbox may signal: a fake agent's, or one carrying a scratch folder under
the sandbox root (`Sandbox.allows_leftover?`), which only the sandbox's own
jobs are given -- so a real agent's server is stopped there too.

**After a restart** nothing needs reattaching: the session's process was
never Paneyard's child in any way that matters (its own process group,
stdin from a pipe its supervisor holds, output to files). `RunSessionReconcileJob`
calls `refresh!` as for any session; the runner reads the state back from the
session's directory, and `process_alive?(pid)` says whether it is still
running. A session whose directory is gone is `pane gone`; one whose process
exited is `process lost`, and is finished with its transcript kept.

**Reopen** resumes by session id, as the herdr backend does: claude's
`--resume <id>`, codex's `exec ... resume <thread>`. A resume the CLI cannot
find exits at once, and `RunSessionRunner.launch_agent!` starts fresh in the
same session directory; the failed attempt's stream is kept beside the new one
(`events-<time>.jsonl`), and the transcript tail shows both.

## Cost and usage

New with this backend: herdr's interactive sessions never had it. Each
`refresh!` records `run_sessions.usage` from the stream, and `get_run` shows it
as `session.usage`:

- claude: `cost_usd` is the last `result` event's `total_cost_usd`, which claude
  keeps as a running total for the process; `input_tokens`, `output_tokens`,
  `cache_read_input_tokens` and `cache_creation_input_tokens` are the sum of each
  `result`'s `usage`; `turns` counts results.
- codex: no cost (codex reports none); tokens are the sum of each
  `turn.completed`'s `usage` (`cached_input_tokens` as `cache_read_input_tokens`).

`refresh!` runs when the reconciler looks (every 30 s) or a message is sent, so
the usage is also read once more when a session ends or is taken over
(`RunSessionRunner.keep_usage!`), after its CLI is stopped: a job that ends
itself between two looks still has its whole cost.

A reopened run's new session starts a new process, so cost is per session; a
run's cost is the sum of its sessions'. Both readings of claude's fields are
taken from its stream-json format and were checked against the fake agent
only: no real model is run by Paneyard's checks, so the first real job is
where to confirm that `total_cost_usd` is cumulative and `usage` per turn.

## Permissions

A headless CLI cannot show an approval prompt to anyone. Sessions keep the
full-access flags the herdr backend uses (`bypassPermissions`,
`danger-full-access`), so almost nothing asks. For what still does:

- **claude**: `--permission-prompt-tool mcp__paneyard__permission_prompt`
  sends the request to `/mcp/run`'s `permission_prompt` tool
  (`McpTools::PermissionPromptTool`), authenticated by the session's own
  capability. Every claude session Paneyard launches is in
  `bypassPermissions` mode, so the operator has already chosen not to be
  asked: the tool answers `{"behavior": "allow", "updatedInput": <the input>}`.
  Claude Code still sends some commands here in that mode with no rule in
  anyone's settings (`rm -rf "$D"`, a long `git diff`, a multi-line `curl`,
  reading its own `tool-results` files), and denying them ended jobs as
  `blocked`. There is no report and the run's state does not change; each
  question (tool name, input truncated) is added to
  `run_sessions.allowed_permissions`, which `get_run` shows as
  `allowedPermissions`, and logged. `ask` rules in a repository's or the
  operator's settings arrive the same way and are allowed too (`deny` rules
  never ask). Which sessions are in that mode is decided from the session's
  driver (`RunSession#bypass_permissions?`), never from anything the agent
  says. A session not in that mode is denied for now:
  `{"behavior": "deny"}` with a message to carry on without the step if the
  task allows, and otherwise stop. The question is a note on the run
  (`run_sessions.denied_permissions`, `get_run`'s `deniedPermissions`), not a
  report: status, outcome and the run are untouched and nobody is notified.
  Only when the session's turn then ends with nothing reported since the
  denial does `RunSessionRunner.refresh!` report it `blocked`, carrying the
  denied questions, and the operator answers (`send_session_message`,
  `paneyard attach`, or a take-over). A session that carries on and reports
  `done` ends as if never denied, the note still readable. Paneyard launches no claude
  session like that today.
- **codex**: `codex exec` has no permission-prompt hook and never asks for
  approval; with `-s danger-full-access` there is nothing it would ask about.
  A command that fails comes back to the model as a failed tool result, and the
  model can call `report_idle` with `blocked` itself, which the prompt already
  tells it to do. So codex can report blocked, but only of its own accord:
  Paneyard cannot stop it at a specific approval.

`send_session_message` refuses an agent herdr says is `blocked`, because the
text would answer a prompt; this backend has no such state, so a message is
always the agent's next input.

## Choosing it

- per run: `queue_run`'s `backend` (`herdr` or `process`), operator or run
  session alike, since it grants no authority;
- per workspace: `update_settings` with `workspace` and `defaultBackend`
  (`workspaces.default_backend`);
- per instance: `update_settings`' `defaultBackend` (Setting `default_backend`);
- else the machine's: `herdr` where the run's runner reports a herdr that
  answers on its socket, `process` where herdr is not installed or not
  running (`SessionBackend.machine_default`; a runner that cannot be asked,
  or an older one that does not say, keeps `herdr`). `get_settings` shows the
  default a job would get on the local runner as `effectiveDefaultBackend`,
  with `defaultBackendSource` (`setting` or `machine`) and
  `defaultBackendReason`.

It is resolved when the run is queued and stored in `runs.job_config`
(`"backend": "process"` only, so a herdr run's configuration is unchanged), so
`get_run` shows it, a reopen keeps it and a local handoff's successor inherits
it. A process-backend job is unattended, so it gets the headless timeout
(240 minutes) unless the caller names one. `mode: headless` and
`herdrSession` are herdr's own: asking for them with `backend: process` is
refused, and a job asking for them without naming a backend stays on herdr
whatever the defaults say. A remote runner must report the `process_backend`
capability in `ping`.

## Without herdr

A machine with no herdr (not installed, or not running) can still run jobs on
this backend, and an MCP client there never gets a herdr socket error from
Paneyard's tools: what needs herdr says so and says what to do instead.

**Telling.** The runner answers `herdr_status` (a ping of its herdr, two
seconds at most); `Orchestrator::HerdrAvailability` asks it each time, never
caching, since herdr can be started at any moment. `get_settings` shows this
machine's as `herdr: {available, reason}`, and `list_runners` one
`{runner, available, reason}` per runner in `herdr` (`available: null` when
the runner did not answer or predates `herdr_status`: unknown, and nothing is
refused on an unknown).

**Refused when herdr is absent** (error code `herdr_unavailable`; the message
is "<feature> needs herdr, and herdr is not reachable on <this machine |
runner X> (<reason>). <what to do instead>", always ending with what works
without herdr: `backend process`, `get_run`'s `transcriptTail`,
`send_session_message`, `paneyard attach`, `paneyard takeover`):

- `open_lobby`: a lobby is a herdr workspace on the local checkout.
- `update_workspace_layout`: a layout is panes in a herdr workspace; nothing
  is saved.
- `queue_run` of a job whose backend resolves to herdr, on a runner whose
  herdr is absent -- an ordinary job, `mode: headless` or `herdrSession`.
  Without the check it would be queued and fail at launch with a socket
  error. Nothing is queued; `backend: process` (or `defaultBackend: process`)
  is the way.

**Refused for a process-backend run**, worded "<feature> needs herdr, and run
X uses the process backend, which has no herdr. <instead>": `move_run`
(`not_movable`), and `queue_run`'s `mode: headless`/`herdrSession` with
`backend: process` (`job_config_invalid`, "... need herdr, and a
process-backend job has none"). `take_over_session` refuses the other way
round: a herdr session is attached with herdr. A layout is a workspace's, not
a run's: saving one for a workspace whose jobs default to the process backend
is allowed (herdr jobs queued there still use it), and the answer carries a
`note` saying it applies only to jobs queued with backend herdr.

**Not refused**, because they already handle a missing herdr: `send_session_message`
on a herdr run says herdr did not answer and nothing was sent;
`close_session` closes the session and treats closing its herdr workspace as
best effort; `get_run`, `list_runs`, `report_idle` and `job_finished` make no
herdr call that can fail them.

**Notifications.** A process-backend job's idle and end notifications have no
sound by default (`PANEYARD_UNATTENDED_NOTIFY`,
[unattended jobs](./unattended-jobs.md#notifications)).
`Runner::Local#notify` is best effort as before; with no
herdr there is no notification and the report is recorded as usual. The
first miss is logged once at info level; later ones are silent until a
notification gets through again.

**tools/list stays the same with or without herdr.** Dropping the herdr-only
tools when herdr is absent was considered and not done: herdr can come and go
while an MCP client is connected (both transports are stateless, and clients
cache the list), so a list that changed would leave clients calling tools
that are not there, or never seeing ones that came back; and the herdr plugin
calls `open_lobby` and `update_workspace_layout` by name. A refusal that names
the reason and the alternative tells the client more than a missing tool.

## Structured events

`get_run`'s `eventsFrom` answers what a session did as typed events (messages,
tool calls with their results, inputs, turn ends, exits), for a running or an
ended session, read from its `events*.jsonl`: see
[session-events.md](./session-events.md) for the schema, the caps and paging. The
transcript lines below are rendered from the same events; `transcriptFrom` also
answers for an ended session, since its directory stays.

## Watching a session: `paneyard attach <run>`

`bin/paneyard attach <run>` (the plugin CLI, also `bin/herdr-plugin attach`)
is the everyday way to look at a process-backend job, and it leaves the job
running. It shows the last lines of the job's transcript, rendered as
`transcriptTail` is (`Runner::Process.snapshot`), and keeps following it,
with the agent's status (working, idle, finished) when it changes and each
new report -- `report_idle`, and the `blocked` report a denied
`permission_prompt` makes -- inline as it arrives (`PaneyardPlugin::AttachView`).

It reads only through Paneyard's API, so a job on a remote runner works the
same: `get_run` with `transcriptFrom` (0 for the start, a previous answer's
`transcript.next`, or negative for the last that many lines) answers
`transcript: {from, next, lines, agentStatus, exited}`, from the runner's
`transcript` call (`Runner::Process.transcript`, at most 500 lines a read).
The rendering only grows at its end -- a retired attempt's stream sorts
before the live one -- so a position stays good for the session's life.

A line typed in the view goes to the job with `send_session_message`, as
its next input. While the agent is mid-turn the input waits in the session's
inbox; the view says it is queued, and says so again when the transcript
shows the agent picking it up. Ctrl-C (or ctrl-d) detaches; the job keeps
running untouched. A herdr-backend job has a pane to watch instead, and
`attach` does for it what it always did (`take_over_session`, which says to
attach with herdr).

## Taking a session over: `paneyard takeover <run>`

`bin/paneyard takeover <run>`, or `/takeover` typed in the attach view,
calls the admin-only `take_over_session` tool: the runner stops the session's
process group and answers with the interactive command that resumes the same
conversation -- `claude --resume <id> ...` or `codex resume <thread> ...`, built
by `SessionArgs.build` exactly as the herdr backend launches it, so the MCP
config and capability come along -- and the CLI runs it in the job's worktree,
in the operator's own terminal. The session stays open and its slot held;
`run_sessions.taken_over_at` records the take-over and `refresh!` leaves a
taken-over session alone instead of treating its stopped process as lost. The
operator closes it as any other session when done. A run on another machine
prints the command to run there.

## How it is checked

No check runs a real model, apart from the opt-in `--paid` smoke tests.

- `script/smoke_cleanup` (`PaneyardSandbox::CleanupSmoke`, the Lab probe
  `denied-cleanup-does-not-hang-job`): one unattended local-handoff job on
  this backend in an isolated instance with no herdr, in a repository whose
  `.claude/settings.json` has `ask` rules for `kill` and `rm` (claude still
  asks for those under `bypassPermissions`, as it asked for the real
  cleanup, and Paneyard allows them). The job adds a line and commits, leaves the repository's preview
  server running, and is told, in Lab's own words, to delete its throwaway
  files. Checks: it committed, it ended itself with `job_finished` rather
  than waiting at a step it asked about, the server's `TMPDIR` was its own scratch
  folder, the server was stopped when the job ended and the run says so
  (or the job was allowed to kill it, and did), and the folder was removed. Dry by default (the fake agent follows
  scripted steps; `--calibrate` shows a player that stops and waits after
  asking fails). `--paid` runs the real claude on haiku as the job (about a cent a
  run; `--max-usd` caps the estimate); `--insist` asks for the cleanup
  outright so the model asks; `--app-root` runs it on another
  checkout's code. On 2026-12-13, paid on the code before this change, haiku
  ran `rm -rf /tmp/...`, was denied with "stop here" and waited, its server
  still running; on this code it finished (with `--insist`, after one
  denial).

- `script/fake_agent` speaks both streams when launched as `claude -p
  --output-format stream-json` or `codex exec --json`, with the usual
  `[fake-agent: ...]` directives, a made-up cost per claude turn, and a real
  `permission_prompt` call for `approval`.
- `spec/integration/process_backend_lifecycle_spec.rb`: start, status and
  cost, send message, a fresh runner finding a live session (restart), reopen
  with `--resume`, the fresh-start fallback, take-over, the permission prompt,
  a crash, codex, and how the backend is chosen.
- `spec/integration/process_backend_attach_spec.rb`: `paneyard attach`
  against the fake agent, through the app's own `/mcp/admin` -- it follows
  the transcript, status and a report without stopping the process (never
  taken over), a line typed mid-turn is queued, delivered through the inbox
  and shown picked up, ctrl+c leaves the job running, and `/takeover` and
  `paneyard takeover` take it over; `get_run`'s `transcriptFrom`.
- `spec/integration/without_herdr_spec.rb`: `bin/paneyard start`, `status`,
  `setup --yes` (against stub claude and codex CLIs) and `stop`, with herdr
  absent from PATH and a scratch HOME, and a job that names no backend
  running on this backend with the fake agent and reporting.
- `spec/services/orchestrator/session_backend_spec.rb`,
  `spec/services/orchestrator/runner/herdr_presence_spec.rb`: the default
  with and without herdr; `spec/lib/paneyard_plugin/{paths,cli}_spec.rb`:
  the directories, `setup` and the service units.
- `spec/services/orchestrator/runner/process_spec.rb`: reading the stream,
  the transcript tail, plain-git worktrees, the sandbox guard.
- `bin/sandbox verify` drives one process-backend run out of process: it
  reports over real HTTP, its usage is recorded by the recurring reconcile,
  its permission prompt is allowed without a report, the sandbox's
  `bin/production` is restarted under it and the session carries on, and it is
  taken over and closed.

A sandbox starts only the fake agent on this backend unless real herdr --
also the opt-in to real model use -- was asked for (`Sandbox.guard_process_agent!`).

Checked against the real CLIs without a model (scratch `CLAUDE_CONFIG_DIR`
and `CODEX_HOME`, API base URLs pointed at a closed port, no input), on
claude 2.1.341 and codex 0.171.0: claude accepts the whole headless command
line above, `--permission-prompt-tool` included, and exits cleanly with no
input (it rejects an unknown flag); `codex exec --json -s danger-full-access
-c ... resume <id> -` parses and stops only for want of a prompt, while `-s`
after `resume` is rejected. Not verified: how the real CLIs behave once a
model answers -- that `total_cost_usd` is cumulative and `usage` per turn, the exact codex event
names. The first real process-backend job should be watched with `get_run`
for those. (`script/smoke_cleanup --paid` has since shown a denied
`permission_prompt` steering claude: with the old denial it ended its turn
and waited; with the next one it skipped the step and finished. Both
predate bypass sessions being allowed.)

## Extra MCP servers for a job's agent

`PANEYARD_EXTRA_MCP_SERVERS` (an environment variable of the Paneyard process, or of a runner's) names a JSON file:

```json
{"mcpServers": {"operator": {"command": "gembani", "args": ["operator-mcp"], "env": {"K": "v"}, "timeout": 600000}}}
```

Each server is added to claude's per-job `mcp.json` beside `paneyard` (`--strict-mcp-config` stays) and to codex as `-c mcp_servers.<name>.command`, `.args`, `.env`, `.tool_timeout_sec` (from `timeout`, milliseconds) and `.env_vars`. Both get the job's `PANEYARD_SCRATCH` in the server's environment, and its `clientKey` as `PANEYARD_CLIENT_KEY` when it has one, so a server started for a job knows which job it serves. A job queued with `extraMcpServers` (a list of names) gets only those servers; by default all. `paneyard` is always Paneyard's own: a server of that name in the file is ignored and a log line says so. A file that is missing, is not JSON or has the wrong shape (and any one malformed server) is ignored with one plain log line (`[ExtraMcpServers]`); the job starts with only `paneyard`. It is read when each job starts. (`Runner::ExtraMcpServers`, `Runner::SessionArgs`.)
