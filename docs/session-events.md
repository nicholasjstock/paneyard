# Session events

One normalized, driver-neutral record of what a session did, read through
`get_run`'s `eventsFrom`. It is the structured counterpart of the rendered
transcript (`transcriptFrom`, `paneyard attach`): the transcript's lines are
rendered *from* these events, and nothing here is stored beyond the files a
session already leaves on its runner's disk.

## Asking

`get_run` with `runId` (and `workspace`) and `eventsFrom: N`:

- `0` reads from the start, a previous answer's `next` carries on, a negative
  number is the last that many events. A position past the end answers no
  events at `next = the end`.
- Works for a running session and an ended one (a run's session directory stays
  after it ends), so `list_runs` with `includeFinished` plus `get_run` inspects a
  completed run. A run with several sessions (reopened) answers the latest one's.
- `transcriptFrom` (the raw rendered lines) answers for an ended process-backend
  session too.
- The call goes to the run's own runner (the runner method `events`), so it works
  for a run on a remote runner. A command session has no events (`events` is
  absent).

The answer is `events` in `get_run`'s result. As on the rest of the MCP wire its
keys are camelCase (`agent_status` arrives as `agentStatus`); every event field
below is a single word, so it arrives as written. A tool call's `input` keeps its
own keys exactly as the CLI wrote them.

```json
{ "schema": 1, "from": 0, "next": 12, "events": [ ... ],
  "agentStatus": "idle", "exited": false, "source": "process_stream" }
```

| field | meaning |
| --- | --- |
| `schema` | `1`. Fields are only ever added within a schema; a reader ignores what it does not know. |
| `from` | the position the events start at (a negative `eventsFrom` resolved). |
| `next` | `from` plus the events returned: pass it as the next `eventsFrom`. |
| `events` | the events, oldest first. |
| `agentStatus` | `working`, `idle`, or whatever the herdr agent state was last; `idle` once the session is closed. |
| `exited` | true once the session's process is over (its stream says so, or the session was closed). |
| `source` | `process_stream`, `cli_log`, `saved_transcript`, or `null` (see below). |
| `reason` | only when `source` is `null`: why there are no events. |

## Paging

`seq` is an event's position in the session: 0, 1, 2 ... with no gaps, and the
same event keeps the same `seq` on every later read, because a session's record
only ever grows at its end (a launch attempt that is retired sorts before the live
one). A reader keeps `next` and asks again; it loses and repeats nothing while the
file grows. A line the CLI is still writing (not yet newline-terminated) is left
for the next read.

Caps: a read answers at most **500 events**, and stops earlier once their JSON comes
to **200,000 characters** (the event that crosses it is included, so a read always
advances). Each text field is cut at **8,000 characters** (`FIELD_CHARS`). A cut is
never silent: the event carries `clipped`, an object naming each cut field with its
full size in characters, e.g. `{ "text": 20000 }`. A tool call's `input` over the cap
(measured as its JSON) becomes the first 8,000 characters of that JSON, a string, and
`clipped.input` is the JSON's full length. (Rendered transcript lines are cut shorter,
as they always were.) Nothing else is cut.

## Events

Every event has `seq` (integer), `at` (an ISO-8601 time when the source has one,
else `null`) and `kind`, and the kind's fields. A field with no value is absent,
except `at` and a tool result's `ok`, which are `null` when unknown.

| kind | fields |
| --- | --- |
| `message` | `text`: the agent's own words. |
| `thinking` | `text`: reasoning the CLI recorded (codex's reasoning items, claude's thinking blocks). Never a `message`. |
| `input` | `text`: what the session was told: its prompt, and each later message. |
| `tool_call` | `id` (pairs it with its result), `name`, `input` (the arguments: an object, or a string when clipped). |
| `tool_result` | `id` (the call's), `ok` (`true`, `false` for an error, `null` when the CLI does not say), `text`, and `code` (a shell command's exit code, codex only). |
| `status` | `state`, and by state: see below. |
| `note` | `topic`, `text`: anything else worth a line. `topic` `raw` is a line of the stream that is not JSON; `turn.failed` and `error` carry the CLI's failure message; `item` is a codex item kind that has no event of its own (its name in `text`). |

`status` states:

- `launch`: a launch attempt begins (process stream only). `attempt` is 1 for the
  first, 2 for the next (a resume that failed and a fresh start, or a crash
  restarted), ... in order; `at` is the time of its first delivered input.
- `session`: the CLI named its conversation. `session` is its id, and `model` when
  it says.
- `turn_end`: a turn ended. Whatever the CLI reports is present: `usage`
  (`input`, `output`, `cached` and, for claude, `created` tokens of that turn),
  `cost` (claude: the session's running total in USD; opencode: that step's),
  `result` (claude's subtype, e.g. `success`; codex's `task_complete`),
  `text` (claude's result text when the turn did not succeed), and `code` (codex:
  the exit status of that turn's process).
- `exit`: the session's process ended. `code` is its exit status. A session stopped
  by Close session is killed and has no `exit` event; `exited` is still true.

Events of the CLI that carry nothing in this model (claude's `system` events other
than `init`, codex's `turn.started`, token-count lines, snapshots) are dropped.

## Sources

| `source` | what | when |
| --- | --- | --- |
| `process_stream` | the process backend's `process-sessions/<key>/events*.jsonl` (`script/process_session`: the CLI's `stream-json`, or `codex exec --json`, plus `paneyard_input`, `paneyard_turn_end`, `paneyard_exit`), earlier attempts' `events-<ts>.jsonl` first | a process-backend session, running or ended |
| `cli_log` | the CLI's own session log: claude's `<config>/projects/<cwd>/<id>.jsonl`, codex's `rollout-*.jsonl` whose first line names the worktree | a herdr session that still runs |
| `saved_transcript` | the copy kept at the session's end (`run_sessions.transcript_paths`, `<runtime root>/<run>/transcripts/<driver>/`); the CLI's own directory when no copy exists | a herdr session that is over |
| `null` | there is no structured source: `events` is `[]`, `next` is 0 and `reason` says why (the CLI has no log file, no log yet, a sandbox refusal). Never a guess from the rendered pane. | |

Several conversations in one worktree (a reopened run): the log whose file name holds
the session's CLI session id is read, else the most recently written one. A herdr
session's events have no `launch`, `exit` or claude `turn_end` events (its logs do
not record them). Moving a run to another runner leaves an earlier session's files
on the first runner: its events are not read across.

### Drivers

- **claude**, process backend: `stream-json`; full coverage. Herdr: its session log
  (same message format); `at` is the log's timestamp.
- **codex**, process backend: `codex exec --json` items (`agent_message`,
  `reasoning`, `command_execution` as a `command_execution` call and its result,
  `file_change`, `mcp_tool_call`), `turn.completed`, `turn.failed`. Herdr: its
  rollout file (`response_item` lines; `event_msg` lines repeat them and are used
  only for the turn's end). The injected environment/permissions messages are not
  inputs.
- **opencode**: supported only as far as its process-stream code ever worked (text,
  tool use by name, step start and finish); opencode was dropped as a driver, was
  not re-verified here, and has no session log file, so a herdr opencode session
  answers `source: null`.

## Transcript lines

`transcriptFrom` (and `transcript_tail`, `paneyard attach`) show the same events
as lines (`Runner::SessionEvents.lines`): `> input` for a prompt, `* Name {input}`
for a call (input cut at 300 characters), `  -> result` (500), `[turn ...]`,
`[session process exited N]`, and so on. One difference from before the model
existed: a long message is cut per event, not per assistant message.
