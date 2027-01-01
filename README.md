# Paneyard

## Keep coding while your agents take the next tasks

Paneyard is a local job queue for [Claude Code](https://docs.anthropic.com/en/docs/claude-code) and [Codex](https://github.com/openai/codex) in [herdr](https://herdr.dev). Hand off a well-defined task from the repository you are already in. Paneyard gives it a separate branch, worktree and live agent session, then brings back a report when the work is ready for you.

Brief each task once, where its boundaries are clearest. Paneyard handles the waiting, isolation and session lifecycle—not the judgment about what the agent should do. You can watch every session, talk to it directly and decide exactly when its changes are committed, pushed or merged.

_Free and MIT licensed · Runs on your machine · macOS and Linux · Herdr 0.7.0+_

![Claude Code queues two jobs over Paneyard's MCP endpoint; each opens in its own herdr workspace, its diff grows in Hunk, and each is told to merge to main and closed](docs/images/demo.gif)

*A live take with real Claude Code (Sonnet), sped up where the agents work: recorded in Docker with `demo/bin/record`, see [docs/demo-recording-plan.md](./docs/demo-recording-plan.md).*

## Hand off the task. Keep control of the work.

- **Stay in your flow.** Queue work from one Herdr menu or ask the Claude or Codex session you are already using to hand it off.
- **Run several jobs safely side by side.** Every job gets its own branch, worktree and Herdr workspace; your checkout is never switched or reset.
- **Keep the conversation alive.** These are interactive sessions, not one-shot workers. Open one, inspect its work and change direction in the same conversation.
- **Review before anything moves.** Agents report and leave changes uncommitted. Commit, push and merge happen only when you ask for that specific action.
- **Recover without losing the work.** Close a session to free its slot, then reopen it on the same branch later. Dirty or unpushed worktrees are kept.

## One task, one accountable session

Choose a task worth handing off and give its session the context it needs. Paneyard takes care of where and when it runs, keeps the work isolated, and makes the result easy to pick up.

Your brief goes straight to the agent doing the work. When the task needs judgment, you continue that same conversation—with the agent, repository and working tree still in place.

|  | Paneyard | Opening agents by hand | Headless agent queue |
| --- | --- | --- | --- |
| Parallel work on isolated branches | Yes | Yes | Yes |
| Queue and concurrency limit | Yes | No | Yes |
| Live session you can watch and steer | Yes | Yes | No |
| Agent receives your brief directly | Yes | Yes | Yes |
| Changes wait for your commit, push or merge request | Yes | Up to you | Varies |
| Runs locally in the CLI you already use | Yes | Yes | Varies |

## A small deterministic core

One of the hardest parts of figuring out what an agent factory should be is deciding which parts are deterministic and belong in code, and which are agentic and belong to the agent.

Paneyard draws the line like this:

| Code owns | The agent owns |
| --- | --- |
| Queue order, admission and slot ownership | How to do the task |
| Worktree and herdr workspace lifecycle | What to read, change and test |
| Job and session state | When it is done, blocked or failed, and what to report |
| The rules for safe worktree cleanup | How to carry out a commit, push or merge when you ask |

If something must be true for Paneyard to stay correct, code owns it. If it requires judgment about the work, the agent owns it. Paneyard keeps the first category as small, explicit state in SQLite and deterministic code; none of those invariants depend on a model remembering or correctly interpreting an instruction.

An earlier version drew the line elsewhere. An LLM planner split tasks into steps, handed them to one-shot workers and tried to recover when they failed. Making that reliable kept adding machinery around the planner: step queues, a chaperone, acceptance criteria, recovery paths and capacity failover. Replacing that loop with one live interactive session per run removed most of that machinery; the rewrite cut the app from about 12.7k lines to 4.6k and the MCP surface from 30 tools to 9.

The Claude or Codex session you already work in can also queue jobs through Paneyard's MCP endpoint. Paneyard stays focused on running those jobs reliably and keeping each session available to you.

It installs as a herdr plugin and is used from one menu inside herdr: hand off a task from the repository you are in, read a job's report, close it, or change its layout. Underneath it is a Rails 8 app running on your own machine, which the plugin starts and looks after for you. Rails decides *which* task runs, *where*, and what happens to the worktree afterwards; the agent session decides everything else. There is no planner, no step queue and no pull-request automation.

> [!WARNING]
> **Read the [security model](#security-model) before you run this.** It has no authentication, and it hands AI agents unrestricted access to the repositories you register and to your user account.

Ready to try it? The complete walkthrough is below; the install starts with:

```sh
herdr plugin install nicholasjstock/paneyard
herdr plugin action invoke setup --plugin paneyard
```

## Contents

- [Hand off the task. Keep control of the work.](#hand-off-the-task-keep-control-of-the-work)
- [One task, one accountable session](#one-task-one-accountable-session)
- [A small deterministic core](#a-small-deterministic-core)
- [Security model](#security-model)
- [Requirements](#requirements)
- [Getting started](#getting-started)
  1. [Install the plugin](#1-install-the-plugin)
  2. [Connect your coding agents](#2-connect-your-coding-agents)
  3. [Bind one menu key](#3-bind-one-menu-key)
  4. [Queue a task](#4-queue-a-task)
  5. [Read reports, close and reopen jobs](#5-read-reports-close-and-reopen-jobs)
  6. [Queue jobs from your own agent](#6-queue-jobs-from-your-own-agent)
  - [Settings, updates and removal](#settings-updates-and-removal)
  - [Running Paneyard on another machine](#running-paneyard-on-another-machine)
  - [Running without the plugin](#running-without-the-plugin)
  - [Without herdr](#without-herdr)
- [How a job works](#how-a-job-works)
- [Workspace layouts](#workspace-layouts)
- [Configuration](#configuration)
- [Documentation](#documentation)
- [Contributing](#contributing)
- [License](#license)

## Security model

This is a tool for one trusted person on their own machine. Treat anything that can reach it as having a shell on that machine. [SECURITY.md](./SECURITY.md) has the full threat model and how to report a vulnerability.

- **No authentication.** The `/mcp/admin` MCP endpoint is open to whoever can connect. There are no user accounts; the operator is whoever is at the keyboard.
- **Loopback only.** The plugin, `bin/service` and `bin/production` bind to `127.0.0.1` and `bin/dev` to `localhost`, so nothing else on your network can connect. In production the app also answers only loopback `Host` names (`localhost`, `127.0.0.1`, `[::1]`), which stops DNS-rebinding attacks from web pages you visit. `BINDING` and `PANEYARD_ALLOWED_HOSTS` widen this; if you set either, whatever sits in front of the app must provide the authentication it lacks.
- **Agents run with approvals bypassed.** Each session is launched with full access and no confirmation prompts: `claude --permission-mode bypassPermissions`, `codex -s danger-full-access`. It works in its own worktree but is not sandboxed: it can read and write anything your user account can, run any command, and use your network. The only review gate is you, reading its report and trying its changes before asking it to commit.
- **Registered repositories are fully exposed to their sessions**, including any secrets you keep in them. A session's panes are your own login shell, with whatever credentials it has (your SSH agent, your `gh` login).
- **It can edit itself.** If you register this repository as one of its own workspaces, a session can change the orchestrator's code, and the change reaches the running instance when it is next restarted. Nothing stops a session from merging into its base branch when asked to.
- **GitHub credentials.** Paneyard makes no GitHub calls and hands sessions no tokens. A session pushes, when asked to, with whatever your login shell can push with (your SSH key, your `gh` login), so it can do anything you can on those repositories.
- **Plaintext state.** Jobs and reports are stored unencrypted in SQLite: in the plugin's state directory (`~/.local/state/herdr/plugins/paneyard/storage`), or under `storage/` for `bin/service`.
- **The plugin is code herdr runs as you.** herdr does not sandbox plugins. Its startup hook starts Paneyard whenever herdr starts; review `herdr-plugin.toml` and `bin/herdr-plugin` before installing, as herdr's install preview suggests.

## Requirements

- **[herdr](https://herdr.dev) 0.7.0 or newer, running.** herdr owns every terminal pane and agent process, and Paneyard installs into it as a plugin. Without herdr, see [Without herdr](#without-herdr): jobs then run as headless processes.
- **macOS or Linux**, on Intel or ARM64. Windows is not supported.
- **`curl`, `tar`, and a SHA-256 utility** (`shasum` on macOS, `sha256sum` on Linux). The plugin downloads a verified, platform-specific Ruby and production gem bundle; it does not need a system Ruby, Bundler, compiler, or development headers.
- **git**, with each repository you want to queue tasks for checked out as described in [Preparing a repository](./docs/operating.md#preparing-a-repository).
- **At least one agent CLI, already signed in:** `claude` and/or `codex`, on the `PATH` of your login shell (the shell a herdr pane opens). Sessions start non-interactively and cannot complete a login flow, or Claude Code's folder-trust prompt: open `claude` once in a new repository's `main` checkout and trust it. Unless you pick one when queueing, a session uses its driver's default model: `opus` for `claude`, and whatever `codex` is itself configured with (see [Configuration](#configuration)).
- **Optional:** `gh` signed in (for sessions pushing over HTTPS).

## Getting started

### 1. Install the plugin

```sh
herdr plugin install nicholasjstock/paneyard
```

herdr shows what the plugin will run, then downloads the matching bundled Ruby and production gems. No compiler is used on your machine. Paneyard starts on its own the next time herdr starts, or the first time you use any of its actions. Its database, logs and generated secrets live in the plugin's state directory (`~/.local/state/herdr/plugins/paneyard`), and it picks a free local port for itself and keeps it.

### 2. Connect your coding agents

The installer prints this as its final step:

```sh
herdr plugin action invoke setup --plugin paneyard
```

Run it once. The setup pane starts Paneyard, detects installed Claude Code and Codex CLIs, shows what it found, and asks for approval before changing either client's user-level MCP configuration. It configures each approved client independently, reports registrations that are already current, and leaves missing clients alone. You can safely run it again after an update or port change.

Herdr plugin builds do not have a reliable interactive-input contract, so this explicit action is the safe equivalent of an installer prompt. If you skip it, Paneyard still works through its Herdr actions; [manual MCP commands](#6-queue-jobs-from-your-own-agent) remain available.

### 3. Bind one menu key

Plugins can't bind keys themselves. Add one Paneyard menu key to Herdr's `config.toml` (choose any unused key), then run `herdr server reload-config`:

```toml
[[keys.command]]
key = "prefix+comma"
type = "plugin_action"
command = "paneyard.menu"
description = "paneyard menu"
```

The menu offers: hand off a task, jobs and reports (where a closed job can be reopened), a lobby, a new workspace, this job's report, close this job, the job layout, and letting your agents queue jobs. Individual actions remain available through Herdr's action menu or the CLI: `herdr plugin action list --plugin paneyard`, then `herdr plugin action invoke <id> --plugin paneyard`.

| Action | What it does |
| --- | --- |
| `paneyard.menu` | Open the single Paneyard menu recommended for key binding. |
| `paneyard.queue` | Hand off a task from the repository and branch of the current pane. |
| `paneyard.runs` | Open lobbies, then the 40 newest jobs, newest first, a follow-up marked with its parent (`22da ↳7efb`). Pick one to read its newest report, jump to its herdr workspace, close it, or reopen it once closed. |
| `paneyard.lobby` | Pick a workspace (Enter for the current repository's) and open its [lobby](./docs/operating.md#the-lobby): an agent on its own checkout, connected to Paneyard, to hand off jobs and merge them. Name a branch or `#PR`; it switches the checkout only if nothing would be lost. |
| `paneyard.project` | **New workspace**: type a project name (or `owner/name`) to start a new project in your projects directory, or clone it if it is already on GitHub; or a path (`/…`, `~/…`, `./…`) to add an existing directory or repository, doing only what it lacks. New projects go in your projects directory (`~/Source` unless setup chose another; `d` changes it). Then offers to hand off its first task or open its lobby. See [Starting a new project](./docs/operating.md#starting-a-new-project). |
| `paneyard.report` | Inside a job's herdr workspace: that job's newest report. |
| `paneyard.close` | Inside a job's herdr workspace: close it (asks first). |
| `paneyard.layout` | Visually build and validate the current repository's tabs and panes in a Herdr popup, including from one of its job worktrees. |
| `paneyard.setup` | Ask for this machine's projects directory (default `~/Source`), then detect Claude Code and Codex and offer to connect them to Paneyard. |
| `paneyard.mcp-url` | Show the `/mcp/admin` URL as a notification. |
| `paneyard.restart`, `paneyard.stop` | Apply a settings change; stop Paneyard (any action starts it again). Running sessions are not affected by either. |

### 4. Queue a task

Any git checkout you already have will do, with any branch checked out, as long as it has an `origin` remote. Open a herdr pane anywhere in it, open the **Paneyard menu**, and choose **Hand off a task**. Paneyard resolves the checkout to a workspace, registering it through the same repository checks as the admin MCP tool when needed. Describe the task (Enter submits, Shift-Enter adds a line, Ctrl-C cancels), choose the **base branch** to start from (Enter for the branch your pane is on, or the workspace's default on a detached HEAD; or type another), pick a driver and model (Enter keeps the agent running in your pane, and the model it is on now, `/model` switches included; with no agent there, `claude` on its default model; or pick another from the list), and it is queued. When a slot frees, herdr creates the job's worktree from that branch, wherever your herdr config puts worktrees, and opens it as a herdr workspace with the agent in it. Your own checkout is never touched. [Preparing a repository](./docs/operating.md#preparing-a-repository) has every rule the launch checks, and how to tell a session to set up and test your repository.

### 5. Read reports, close and reopen jobs

When the agent stops, it posts a report. Open **Jobs and reports** from the Paneyard menu (or **This job's report** inside the job's workspace). Type into the agent's pane to give it more work, and ask it to commit, push or merge when you are happy; it merges back into the branch it started from. When you are done with it, choose **Close this job** to end its session and free its slot. Layouts are edited from the menu (or the admin MCP tool `update_workspace_layout`).

Closed the wrong one? Pick the job in **Jobs and reports** and press `o` to **reopen** it. It is queued again and gets a new session on its own branch when a slot is free: in its worktree if that was kept, or in one herdr makes again from the branch if it was removed. The agent resumes its conversation where it can, and otherwise starts fresh with the task and the job's newest report. A job whose branch is gone as well cannot be reopened.

A job that has to build on another job's work can be queued **after** it (`queue_run`'s `after`, from your own agent). It waits, holding no slot, until that job's work is merged into the branch both started from, then starts from there. **Jobs and reports** shows it as `queued/waiting`, or `queued/blocked` if the job it waits for failed or was stopped. Press `s` on its screen to start it without waiting, or `x` to cancel it: a queued job that has not started can be taken out of the queue (`cancel_run`), and becomes `stopped` without ever launching. A job that has started is ended with **Close session** instead.

A job handed off from another job's branch is a **follow-up** of it. **Jobs and reports** shows the parent's short id after the follow-up's own (`22da ↳7efb`), and a job's screen lists its follow-ups.

### 6. Queue jobs from your own agent

Paneyard's `/mcp/admin` endpoint lets an MCP client queue and inspect jobs. At the end of installation, Herdr prints the command for the interactive `paneyard.setup` action. It first asks for your projects directory (Enter keeps `~/Source`, or what it was), where new projects go and where this machine clones workspaces it has no checkout of. Then it detects installed Claude Code and Codex CLIs, asks before changing either one, and registers the endpoint at user scope. Running it again recognizes an up-to-date entry and does not duplicate it. By hand:

```sh
claude mcp add --transport http -s user paneyard "$(cat ~/.local/state/herdr/plugins/paneyard/url)/mcp/admin"
codex mcp add paneyard --url "$(cat ~/.local/state/herdr/plugins/paneyard/url)/mcp/admin"
```

To teach Claude Code to hand off jobs well (finding the workspace, writing a self-contained brief, splitting work, queuing one job `after` another instead of merging in order), link the skill that ships with Paneyard. `paneyard.setup` prints this command with the plugin's own path:

```sh
mkdir -p ~/.claude/skills && ln -sfn <paneyard checkout>/skills/paneyard ~/.claude/skills/paneyard
```

[skills/paneyard/SKILL.md](./skills/paneyard/SKILL.md) is a plain skill file, so other agents that read skills can use it the same way.

The port stays the same across restarts; if it ever has to change (something else took it), Paneyard shows a notification, and `paneyard.setup` updates the registrations in one action. Then ask your agent to hand off a task, list jobs, or check on one. To start a project, or to bring in one that is only local or only on GitHub, use **New workspace** in the Paneyard menu, or ask your agent to "start a new project called lists with Paneyard": `create_workspace` does whatever is missing (the directory, `git init` on `main` with a first commit, the GitHub repository via `gh`, private by default, a clone, a push) and registers it, ready to queue into. New projects go in your projects directory, `~/Source` unless you chose another when running `paneyard.setup` (it is `PANEYARD_PROJECTS_DIR` in the plugin's `.env`). It is also where a machine clones a workspace it has no checkout of when a job runs there. The endpoint is unauthenticated, like the rest of the app, so it only listens on loopback. [MCP endpoints](./docs/operating.md#mcp-endpoints) lists its tools.

### Settings, updates and removal

- **Settings** live in `$(herdr plugin config-dir paneyard)/.env`, written on first start with every option commented out: concurrency, default models, and a fixed port. Run `paneyard.restart` after editing it (the next action notices the edit and restarts too).
- **Updating:** `herdr plugin install nicholasjstock/paneyard` again (`--ref <tag-or-commit>` to pin a version). The next action or herdr start restarts Paneyard on the new code and migrates its database; state and settings are kept.
- **Removing:** `herdr plugin action invoke stop --plugin paneyard`, then `herdr plugin uninstall paneyard`. herdr leaves the state and config directories in place; delete them to remove your job history too.
- **Logs:** `~/.local/state/herdr/plugins/paneyard/log/paneyard.log`, and `herdr plugin log list --plugin paneyard` for the actions themselves.

### Running Paneyard on another machine

Paneyard can run on a second machine, such as an always-on Linux box, while you hand off and read jobs from the one you sit at. The jobs run in the server's herdr, on the server's own checkouts of your repositories, and your machine's plugin only drives it. Both machines need herdr and the plugin. Paneyard has no authentication, so reach the server over a private network such as [Tailscale](https://tailscale.com). The example below uses a server called `server`, with the tailnet name `server.example.ts.net`.

1. **On the server, install and prepare as usual.** Install the plugin ([step 1](#1-install-the-plugin)). Sign in to the agent CLIs (and `gh`, if sessions push over HTTPS). Clone the repositories you want jobs for, each with an `origin` remote. The [Requirements](#requirements) all apply to the server.
2. **On the server, pin the port and allow the name** that you'll reach it by. Add these to `$(herdr plugin config-dir paneyard)/.env`, then run `herdr plugin action invoke restart --plugin paneyard`:

   ```sh
   PORT=7263
   PANEYARD_ALLOWED_HOSTS=server.example.ts.net
   ```

3. **On the server, expose it to your own machines only.** Paneyard keeps listening on loopback; `tailscale serve` (not Funnel, which is public) forwards the tailnet name to it:

   ```sh
   tailscale serve --bg --http=7263 http://127.0.0.1:7263
   ```

   From your machine, `curl http://server.example.ts.net:7263/up` should now answer.
4. **On your machine, point the plugin at the server.** Install the plugin there too. Add these to its `.env`, then run any Paneyard action:

   ```sh
   PANEYARD_REMOTE_URL=http://server.example.ts.net:7263
   PANEYARD_REMOTE_PATHS=/Users/me=/home/me
   ```

   With `PANEYARD_REMOTE_URL` set, the plugin starts no Paneyard of its own. `PANEYARD_REMOTE_PATHS` lists `local=remote` path prefixes, separated by commas. It tells Paneyard where a checkout here is on the server, so keep your clones at matching paths under those prefixes. `bin/herdr-plugin status`, run in the plugin's directory, shows whether the server answers and how paths map.
5. **Connect your agents** with `paneyard.setup` ([step 2](#2-connect-your-coding-agents)) on each machine where you run one. It registers the server's `/mcp/admin` URL.
6. **Optionally, see the server's herdr from yours.** `herdr machine add server` saves it as an SSH machine, so your herdr can reach the server's herdr. `herdr --remote server` attaches to it in a terminal.

Some things differ with a remote server:

- A job starts from the server's copy of its base branch, so push the commits it should build on first.
- Jobs and lobbies open in the server's herdr, and the plugin can't move your herdr window to another machine. Going to one closes the popup with a notification saying which machine and workspace to select in herdr's sidebar. To skip that step, select the server's machine first and use the Paneyard menu from there: actions then run on the server and focus directly.
- **This job's report** and **Close this job** send you to the jobs list.
- `paneyard.restart` has to be run on the server.

[Operating](./docs/operating.md#as-a-herdr-plugin) has the details.

#### Running jobs on your machine too, and moving them

What the plugin starts on a machine depends on its `.env`:

| `.env` | What runs on this machine |
|---|---|
| neither `PANEYARD_REMOTE_URL` nor `PANEYARD_RUNNER_URL` (the default) | All of Paneyard: the queue, the database, both MCP endpoints, and this machine's own runner, in one process. Jobs run here. |
| `PANEYARD_REMOTE_URL` only | Nothing. The plugin drives the server, and jobs run there. |
| `PANEYARD_REMOTE_URL` and `PANEYARD_RUNNER_URL` | Only a runner (`bin/runner`), registered with the server, so jobs can run here or there. |

To make your machine a runner too, add these to its `.env` beside `PANEYARD_REMOTE_URL` and `PANEYARD_REMOTE_PATHS`:

```sh
PANEYARD_RUNNER_URL=https://laptop.example.ts.net:7264   # the tailnet URL the server reaches this runner at
PANEYARD_RUNNER_PORT=7264                                # its loopback port; must match tailscale serve below
# PANEYARD_RUNNER_NAME=laptop                            # defaults to this machine's host name
# PANEYARD_PROJECTS_DIR=~/Source                         # where it clones a workspace it lacks (paneyard.setup asks)
```

Expose that port to your tailnet only, then run any Paneyard action, which starts the runner and registers it:

```sh
tailscale serve --bg --https=7264 http://127.0.0.1:7264
```

Without `PANEYARD_RUNNER_PORT` the runner picks a free port of its own, which `tailscale serve` would not be forwarding to. The server must answer its tailnet name ([step 2 above](#running-paneyard-on-another-machine)), since sessions on this machine report to it there.

On each start of the runner, and whenever the checkouts here change, the plugin registers it with the server: its name, URL and projects directory, and every checkout here of the server's workspaces. A checkout is refused, with a warning in `herdr plugin log list --plugin paneyard`, when this clone lacks the workspace's default base branch. `list_runners` shows each runner and whether the server can reach it. The queue popup then asks which machine a job runs on. A machine with no checkout of the workspace clones it into its projects directory when the job starts there, with its own git credentials. It tries the repository's recorded URL first, then the same repository over the other protocol (https or ssh), so a machine with only one kind of credential still gets its clone. It needs read access to the repository; moving a job to it does the same. A repository you have only on this machine registers with this machine's runner, and the server clones it when it needs it there.

Updating means installing the new version on both machines: the runner restarts on its next action, like the server.

To move a job from one machine to the other, open its screen in the jobs popup and press `m` (**Move to** the other machine), or ask your agent to `move_run` it. Paneyard closes its session if it is idle (one still working is refused unless you force it), and carries over its branch, uncommitted changes (staged ones staged again), untracked files and saved conversation transcripts. It checks that the new worktree matches the old one, then reopens the job there. Nothing is committed or pushed, and files git ignores (dependencies, build output, `.env` files) stay behind. The worktree on the machine it left stays until its work is saved, as any closed job's would. The agent's conversation resumes on the other machine; that was confirmed live with Claude Code between Linux and macOS, and Codex has not been tried yet. If it doesn't resume, the job starts fresh with its task and newest report, as a reopened job does. [Moving a run](./docs/operating.md#moving-a-run-to-another-runner) has the details.

### Running without the plugin

Paneyard is an ordinary Rails app, and the plugin only packages it. To run it from a clone instead (as its contributors do):

```sh
git clone https://github.com/nicholasjstock/paneyard.git && cd paneyard
bin/setup                    # install gems
bin/service start            # also: stop | restart | status; http://127.0.0.1:7263
```

`bin/service` keeps its state in the clone's `storage/` and logs to `log/production_service.log`; [Long-running: `bin/service`](./docs/operating.md#long-running-binservice) has the details, and [CONTRIBUTING.md](./CONTRIBUTING.md) covers `bin/dev` and the sandbox.

To move from `bin/service` to the plugin with your history, stop `bin/service`, run `paneyard.stop`, copy `storage/production*.sqlite3` from the clone into `~/.local/state/herdr/plugins/paneyard/storage/`, and invoke any action. (Two instances side by side are safe for your worktrees, since each only ever cleans up its own runs', but they share no queue and no concurrency cap.)

### Without herdr

Paneyard also runs on a machine with no herdr at all, as a local MCP server for Claude Code and Codex. Jobs then run on the [process backend](./docs/process-backend.md): the agent CLI headless (`claude -p`, `codex exec`) in its own git worktree, with its transcript tail in `get_run`, `paneyard attach <run>` to watch one live and message it, and `paneyard takeover <run>` to take it over in your terminal. You need Ruby (the version in `.ruby-version`) and Bundler, git, and `claude` and/or `codex` signed in.

```sh
git clone https://github.com/nicholasjstock/paneyard.git && cd paneyard
bin/setup                    # install gems
bin/paneyard start           # also: stop | restart | status; prints its URL
bin/paneyard service install # optional: start it at every login (systemd user unit, or launchd agent on macOS)
bin/paneyard setup           # register <url>/mcp/admin with claude and codex at user scope (--yes: don't ask)
```

`paneyard start` runs the same detached daemon as the plugin, on a free local port it keeps. Its state is in `~/.local/state/paneyard` (the URL in its `url` file, the log in `log/paneyard.log`) and its settings in `~/.config/paneyard/.env`. A machine where the herdr plugin already ran Paneyard keeps using the plugin's directories, and its data. `paneyard setup` shows what it will change in each CLI's configuration before asking, leaves an up-to-date entry alone and updates one with an old URL; run it again if the port ever changes. `paneyard service uninstall` removes the login service. Put `bin/paneyard` on your `PATH` (or link it into `~/.local/bin`) to type `paneyard`.

A job that names no backend runs on herdr where herdr answers and on the process backend where it is not installed or not running; a backend named for the job, its workspace or the instance (`update_settings`' `defaultBackend`) still wins. `get_settings` shows which applies and why (`effectiveDefaultBackend`, `defaultBackendReason`). Without herdr there are no workspace layouts, lobbies or headless herdr sessions, and nothing to watch live: read reports with `get_run`, and send a session more work with `send_session_message`.

## How a job works

The code and the MCP tools call a job a *run* (`queue_run`, `list_runs`, `runId`).

1. **Queue.** A job waits for a slot. The cap is global across all workspaces: `PANEYARD_MAX_CONCURRENT_RUNS`, default 4.
2. **Dispatch.** When a slot frees, herdr creates the oldest queued job's worktree on a `paneyard/<name>` branch, from the current local tip of the job's **base branch** (the branch you handed it off from; the workspace's default when none was named), and opens it as a herdr workspace, where one interactive agent session starts with the task as its first prompt. Several jobs of one repository can start from different branches at once.
3. **Work.** The session explores, edits and runs the repository's own commands, then leaves its changes uncommitted. Commit, push and merge are separate requests; it does only the one you ask for, and a merge goes back into the job's own base branch.
4. **Report.** Each time it stops, the session calls the `report_idle` MCP tool (`done`, `blocked` or `failed`) with a Markdown report. The session stays open and keeps its slot; reports accumulate as checkpoints shown by the Herdr actions and MCP tools.
5. **Close.** **Close session** quits the agent, closes its herdr workspace and frees the slot. A job you haven't closed keeps holding its slot. A closed job can be **reopened**: it queues again for a new session on its own branch.
6. **Clean up.** herdr removes the worktree once its work is saved (clean, and in the job's base branch or pushed). Otherwise it is kept (closing the session says so) until you push or merge it, or remove it yourself. Only Paneyard's own job worktrees are ever removed, never yours. Each job also has its own scratch folder, its `TMPDIR` and `PANEYARD_SCRATCH` (`<runtime dir>/scratch/<run>`), removed with its worktree; when a job ends, Paneyard stops whatever it left running (a dev server, a background test run: processes carrying that folder, or with no terminal and their working directory in its worktree) and says so in the session's result. Agents are told to leave cleaning up to Paneyard, and a step they are denied (claude still asks before some commands in bypass mode) does not stop a job whose work is done from finishing; `script/smoke_cleanup` checks both.

If a session dies without reporting, the orchestrator notices within about 30 seconds and frees the slot. Pull requests are yours to open from a pushed branch; the orchestrator never opens, watches or merges them.

**Several repositories.** A workspace may hold several repositories (`update_workspace`'s `addRepository`, or `register_workspace`'s `addTo`). A job queued there gets one job directory with a worktree of each at `<job directory>/<name>`, each on the job's branch from its own base (`queue_run`'s `baseBranch` may be `{ name: branch }`), and the agent starts in that directory. `job_finished` records a candidate commit for each repository the job changed, and a job queued `after` it waits on each of those. A workspace with one repository works as it always did. [docs/multi-repository.md](./docs/multi-repository.md) has the details.

**What a job's session can do.** By default a job's session has every Paneyard tool on `/mcp/run` (it can queue, list and read jobs and message other sessions). A caller on `/mcp/admin` can queue a job with `sessionTools: "report"`, whose session has only `report_idle`, `job_finished` and the permission prompt (the rest are not listed and are refused when called), and with `extraMcpServers` to name which of the instance's extra MCP servers it gets; each such server also learns the job's `clientKey` (`PANEYARD_CLIENT_KEY`). See [docs/unattended-jobs.md](./docs/unattended-jobs.md).

**Without herdr.** A job can instead run on the **process backend** (`queue_run`'s `backend: process`, or a workspace or instance default through `update_settings`' `defaultBackend`): the agent runs headless (`claude -p` with stream-json, or `codex exec --json`) as a detached process with its output in files, in a plain git worktree, and no herdr pane or layout. It survives a Paneyard restart, `get_run` shows the tail of its transcript and, new with this backend, its cost and token usage, a permission it needs is denied and noted on the run (a job whose work is done finishes without that step; one that then stops is reported `blocked`), `bin/paneyard attach <run>` follows it live (transcript, status, reports) and sends what you type to it, and `bin/paneyard takeover <run>` stops it and resumes its conversation interactively in your terminal. herdr stays the default. [docs/process-backend.md](./docs/process-backend.md) has the design.


Only when the operator explicitly asks to **end the job/session**, the agent completes every requested action and calls the run-session-only `job_finished` tool with a final Markdown `summary`. For example: "merge into main, then end the job" or "push the branch, create a PR, then end the job." A push, PR creation or merge alone is not permission to end: the agent reports through `report_idle` and keeps the pane open. This is the narrow exception allowing an agent to close its own session. Paneyard verifies the actual local branch tip and worktree HEAD are in the run's own base branch, or that the clean worktree HEAD matches the branch tip at its actual configured push destination. Push verification queries the remote directly; stale remote-tracking refs do not count. It uses the branch's configured upstream remote/ref, or `origin` and the run's branch name when no upstream is configured. Failed verification before shutdown leaves the session open; a cleanup failure after shutdown keeps the worktree for retry.

Paneyard never commits, pushes, merges or creates PRs, and never force-removes dirty or unsaved work. Commit, push, merge and PR creation remain user-authorized actions performed by the agent. When a PR was requested, create it successfully before calling `job_finished` and include its URL in the summary; Paneyard verifies Git preservation, not GitHub PR state. A PR may remain open for review after its session and disposable worktree are removed; its branch remains. Ordinary pauses, blockers and completion awaiting review use `report_idle`, which keeps the session and slot open; operator **Close session** retains its existing behavior.

`job_finished` records one final checkpoint and a durable request, returns an acknowledgment, and arms shutdown when the HTTP response body closes, with a five-second grace period. Shutdown uses the existing session-close and janitor paths; the branch, checkpoints, run history and operator checkout are preserved. The concurrency slot is released on session close and dependent jobs still use Git merge checks. Cleanup failures are recorded in `get_run`'s session finalization fields and retried by the queue and recurring reconciler; worktree cleanup also retains its periodic sweep. A later edit, branch change or remote verification failure can prevent shutdown on revalidation; inspect the error and correct it or use operator Close session, which preserves unsaved work.

Repeated calls while the capability is live acknowledge the same request without adding checkpoints. If the response was interrupted before its body closed, retry with the same live capability to arm shutdown. Once the session ends, its capability is revoked and retries return HTTP 401: use the operator's `/mcp/admin` `get_run` to inspect completion and cleanup errors instead. Reopening a session supersedes old cleanup requests so they cannot close the new session or remove its worktree.

## Workspace layouts

Each job opens in its own herdr workspace. A workspace's **layout** decides which tabs and panes that herdr workspace has: the agent, plus anything you want running beside it, such as an editor, a dev server or a log tail. By default a job gets just the agent.

To change it from Herdr, invoke `paneyard.layout` in any pane belonging to the repository. Its interactive builder redraws a tree preview as you add tabs and panes, edit commands, choose split targets, directions and ratios, or delete leaf panes and tabs; `agent` is reserved for the agent's own pane, which cannot be edited or deleted. Save validates the complete result before changing anything; Reset restores the default. Raw YAML remains available under the builder's advanced `y` option:

```yaml
tabs:
  - name: main
    panes:
      - agent                       # required: the first pane of the first tab
      - name: editor
        command: nvim .
        split: { of: agent, direction: right, ratio: 0.5 }
  - name: logs
    panes:
      - name: dev-log
        command: tail -f log/development.log
```

Every pane opens in the job's worktree as your normal login shell; Paneyard sets no environment in any of them. A pane with no command is a plain shell. Panes are set up once, when the session starts: Paneyard never watches or restarts them, and **Close session** closes them all. [Workspace layouts](./docs/operating.md#workspace-layouts) in operating.md has the full rules.

## Configuration

Everything is optional except herdr and an agent CLI. With the plugin, put these in `$(herdr plugin config-dir paneyard)/.env`; the plugin sets `PORT` (unless you pin one there), `BINDING`, `PANEYARD_RAILS_URL` and `HERDR_SOCKET_PATH` itself. Running from a clone, they are environment variables.

| Setting | Default | Purpose |
| --- | --- | --- |
| `PORT` | chosen once and kept (plugin), random (`bin/dev`), `7263` (`bin/service`) | HTTP port. |
| `BINDING` | `localhost` (dev), `127.0.0.1` (`bin/service`) | Interface Rails listens on. Widening it exposes an unauthenticated app; see [SECURITY.md](./SECURITY.md). |
| `PANEYARD_ALLOWED_HOSTS` | unset | Extra `Host` names production answers to (comma-separated), for example behind a reverse proxy. |
| `PANEYARD_RAILS_URL` | `http://127.0.0.1:$PORT` | URL sessions use to reach the orchestrator's MCP endpoint. Keep it in step with `PORT`. |
| `PANEYARD_MAX_CONCURRENT_RUNS` | `4` | Global cap on live sessions. |
| `PANEYARD_UNATTENDED_NOTIFY` | `quiet` | The notification when an unattended (process-backend) job goes idle or ends: `quiet` (shown without a sound), `sound`, or `off`. [Details](./docs/unattended-jobs.md#notifications). |
| `PANEYARD_CLAUDE_MODEL`, `PANEYARD_CODEX_MODEL` | `opus`; none (codex's own default) | Default model per driver; a model picked when queueing wins. |
| `HERDR_SOCKET_PATH` | the socket herdr gives the plugin, else `~/.config/herdr/herdr.sock` | herdr's socket. |
| `PANEYARD_RUBY` | bundled runtime | Development links only: fallback Ruby when `[[build]]` has not installed the bundle. |

Pane layouts are set per workspace ([above](#workspace-layouts)). Paneyard sets no environment variables in a session's panes; see [What a job starts with](./docs/operating.md#3-what-a-run-starts-with-inside-the-repo).

## Documentation

- [docs/herdr-plugin-plan.md](./docs/herdr-plugin-plan.md) — how the herdr plugin is put together, and why.
- [docs/multi-repository.md](./docs/multi-repository.md) — workspaces of several repositories: one job, a worktree of each, a candidate per repository.
- [docs/process-backend.md](./docs/process-backend.md) — running a job's session without herdr: what replaces each part of herdr, and what is not offered.
- [docs/operating.md](./docs/operating.md) — running the orchestrator day to day: preparing repositories, base branches, git and cleanup rules, workspace layouts, MCP endpoints, troubleshooting a failed launch.
- [docs/README.md](./docs/README.md) — index of the design records behind the current architecture.
- [AGENTS.md](./AGENTS.md) — the architecture and conventions guide for anyone (human or agent) changing this codebase.
- [CHANGELOG.md](./CHANGELOG.md) — what has changed.

## Contributing

See [CONTRIBUTING.md](./CONTRIBUTING.md) for setting up to develop Paneyard, running it with `bin/dev` or in the sandbox, the tests and CI, the code layout, and the design rules a change has to follow; [AGENTS.md](./AGENTS.md) is the detailed architecture guide behind it. In short: `bin/setup`, make your change, and run `bin/verify` (specs, RuboCop, a production boot smoke test, an end-to-end run through the sandbox, and security audits) before opening a pull request.

## License

Released under the [MIT License](./LICENSE). Copyright (c) 2026 Nicholas Stock.
