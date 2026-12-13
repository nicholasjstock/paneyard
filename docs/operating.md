# Operating the orchestrator

This guide is for **operators**: people running Paneyard and pointing it at their repositories. Start with the [README](../README.md) (and its security model) if you haven't. If you are changing the orchestrator's own code, read [AGENTS.md](../AGENTS.md) and [CONTRIBUTING.md](../CONTRIBUTING.md) instead.

Every rule below names the code it comes from, so you can check it.

- [Running it](#running-it)
- [Preparing a repository](#preparing-a-repository)
  1. [The repository and its worktrees](#1-the-repository-and-its-worktrees)
  2. [Branches and git requirements](#2-branches-and-git-requirements)
  3. [What a run starts with inside the repo](#3-what-a-run-starts-with-inside-the-repo)
  4. [GitHub access](#4-github-access)
  5. [Register the workspace](#5-register-the-workspace)
  6. [First run](#6-first-run)
- [Workspace layouts](#workspace-layouts)
- [How a run works](#how-a-run-works)
- [MCP endpoints](#mcp-endpoints)
- [Remote control](#remote-control)
- [The sandbox](#the-sandbox)

## Running it

### As a herdr plugin

`herdr plugin install nicholasjstock/paneyard` ([Getting started](./getting-started.md)) is the usual way. The plugin (`herdr-plugin.toml`, `bin/herdr-plugin`, `lib/paneyard_plugin/`) runs the same `bin/production` that `bin/service` does, as a daemon it owns, so everything else in this guide applies unchanged. [docs/herdr-plugin-plan.md](./herdr-plugin-plan.md) has the design.

- **When it runs.** herdr's startup hook starts it when the herdr server starts, and every action starts it if it is not running (herdr does not run startup hooks on install). It keeps running when herdr stops; `paneyard.stop` stops it. Starting is idempotent and locked, so two callers never start two servers.
- **Where its state is.** Under `~/.local/state/herdr/plugins/paneyard` (`HERDR_PLUGIN_STATE_DIR`): `storage/` (the databases, `PANEYARD_STORAGE_DIR`), `run_sessions/` (each session's MCP config and prompt, `PANEYARD_RUNTIME_DIR`), `log/paneyard.log` (rotated at 10 MB), `secret_key_base` (generated on first start), `port` and `url`, and `daemon.json` (pid, port, herdr socket). The managed checkout holds the code, bundled Ruby (`.paneyard/runtime`) and its production gems (`vendor/bundle`).
- **Settings.** `$(herdr plugin config-dir paneyard)/.env`, dotenv format, every key passed to the app as an environment variable. Keys the plugin sets itself (`RAILS_ENV`, `BINDING`, `PIDFILE`, `HERDR_SOCKET_PATH`, `PANEYARD_STORAGE_DIR`, `PANEYARD_RUNTIME_DIR`, `PANEYARD_RAILS_URL`, the sandbox switches) are ignored there. `PORT` pins the port. `PANEYARD_RUBY` is only a fallback for a development checkout linked without running the plugin build. A change applies on `paneyard.restart`, or on the next action, which notices the file changed.
- **Port.** Chosen the first time and kept, so an MCP registration keeps working. If something else holds it at a later start, a new one is chosen and a herdr notification says so; re-register with `paneyard.setup`.
- **Which herdr.** It uses the socket herdr hands the plugin, and stays with the herdr server that started it. A startup hook from another herdr server (a named session) leaves it running where it is, since its sessions live there; `paneyard.restart` from the other server moves it deliberately, after which reconcile treats the first server's live sessions as lost.
- **Restarts and upgrades.** `paneyard.restart` is the plugin's `bin/service restart`, minus the preflight. Reinstalling (`herdr plugin install` again, optionally `--ref`) replaces the code; the next action or herdr start restarts the daemon because the version or lockfile changed, and `bin/production` migrates on start. Until then the old daemon keeps running from a checkout herdr has deleted, serving `/mcp/admin` to your agents, so run `paneyard.restart` straight after reinstalling. Sessions keep running through a restart: herdr owns them.
- **Troubleshooting.** `bin/herdr-plugin status` in the plugin's directory (`herdr plugin list --plugin paneyard` shows it) prints the URL, socket and paths. A failed runtime download or checksum leaves its error in the install output; reinstall after checking GitHub connectivity. A popup that closes straight away, or an action that fails, leaves its error in `herdr plugin log list --plugin paneyard`; a daemon that will not boot leaves it at the end of `log/paneyard.log`.
- **Paneyard on another machine.** Set `PANEYARD_REMOTE_URL` in the plugin's `.env` to drive a Paneyard that runs somewhere else (installed there as a plugin, with its port pinned and its name in `PANEYARD_ALLOWED_HOSTS`, reached over Tailscale or similar) instead of starting one here (`PaneyardPlugin::Remote`). Its jobs run in that machine's herdr, on its own checkouts of your repositories, from its own copies of their branches, so push the commits a job should start from there first. `PANEYARD_REMOTE_PATHS` (`local=remote` prefixes, comma-separated, such as `/Users/me=/home/me`) says where a checkout here is there, which is how a pane here finds its workspace and registers its repository. Actions that would focus a job's or lobby's herdr workspace close with a notification naming it, since a plugin cannot switch the herdr window to another machine (select the server in the sidebar and use the menu from there to go straight to it), report and close from inside a job's workspace send you to the jobs list, and restart has to be run on the server. Point your agents' MCP at the remote URL (`paneyard.setup` does). The app has no authentication, so expose it only to your own machines: `tailscale serve` (not Funnel) in front of its loopback port does that.
- **That other machine's jobs on this one too.** With `PANEYARD_REMOTE_URL` and `PANEYARD_RUNNER_URL` (the tailnet URL the server reaches this machine at, e.g. `https://laptop.example.ts.net:7264`), the plugin also runs a runner here: `bin/runner` alone, on loopback at `PANEYARD_RUNNER_PORT` (set it, so `tailscale serve --bg --https=7264 http://127.0.0.1:7264` forwards to it; otherwise it picks a free port of its own). It registers it with the server as `PANEYARD_RUNNER_NAME` (default: the host name) on each start and whenever its checkouts change, with this machine's projects directory (`PANEYARD_PROJECTS_DIR`, default `~/Source`) and every checkout here of the server's workspaces, found through `PANEYARD_REMOTE_PATHS`; a checkout lacking its workspace's default base branch is refused with a warning in the plugin log. So in all: no `PANEYARD_REMOTE_URL` runs everything here; `PANEYARD_REMOTE_URL` alone runs nothing here; both run only a runner here. Installing a new version means installing it on both machines.
- **One instance per machine.** Do not run the plugin and `bin/service` against the same repositories: each one's janitor treats worktrees the other created as orphans and removes the clean ones. See the [Running without the plugin](./getting-started.md#running-without-the-plugin) for moving data from one to the other.

### Development: `bin/dev`

```sh
bin/setup
PORT=3000 bin/dev
```

`bin/dev` starts Puma and Solid Queue together. Before starting either one, it checks the bundle and pending migrations and exits with a recovery command if something is missing. Without `PORT` it picks a random free port, and gives both processes the same one: Solid Queue is what launches sessions, and it points each session's MCP server at `SessionArgs.rails_mcp_url` (`PANEYARD_RAILS_URL`, falling back to `http://127.0.0.1:$PORT`). If you set `PANEYARD_RAILS_URL`, keep it in step with `PORT`:

```sh
PORT=3300 PANEYARD_RAILS_URL=http://127.0.0.1:3300 bin/dev
```

`bin/dev` is not isolated: it runs the full recurring schedule (dispatch, reconcile and the worktree janitor) against your real herdr. To try things without that, use [the sandbox](#the-sandbox).

### Long-running: `bin/service`

For the instance you keep running, use `bin/service start|stop|restart|status`. It daemonizes `bin/production` (Puma plus Solid Queue in production mode, against `storage/production.sqlite3`), defaults to port `7263`, tracks its pid in `tmp/pids/production.pid`, and logs to `log/production_service.log`. `start` waits for `/up` to answer and fails after two minutes, naming the log.

```sh
bin/service start
```

- **Upgrading from port 3001.** The default used to be `3001`. To keep it, start the service with `PORT=3001 bin/service start` (and `restart`). Otherwise, re-register your MCP client against the new port (`claude mcp remove paneyard-admin -s user`, then the `claude mcp add` in [MCP endpoints](#mcp-endpoints)), and point any `tailscale serve` config at `7263`.
- **Upgrading to repository workspaces.** The migration turns every `<root>/main` workspace into that repository with `main` as its default base branch, and every existing run into one from `main`. Nothing on disk moves. Old runs' worktrees beside `main` keep working: herdr can open and remove any linked worktree of the repository.
- **Loopback only.** `bin/production` binds to `127.0.0.1` (`BINDING`), and production answers only loopback `Host` names (`lib/paneyard_allowed_hosts.rb`). Read [SECURITY.md](../SECURITY.md) before widening either with `BINDING` or `PANEYARD_ALLOWED_HOSTS`: the app has no authentication.
- **Secret key.** Production creates a private `secret_key_base` beside its databases on first start and reuses it. Paneyard has no application credentials to configure. `SECRET_KEY_BASE` can still override the generated value.
- **Restarting.** The running instance does not reload code. Every change, application code and migrations included as well as `config/queue.yml`, `config/recurring.yml` and initializers, takes effect on `bin/service restart`. It first runs `bin/preflight --prod-copy` (the new code booted on a scratch port against a copy of the production database) and leaves the running instance alone if that fails. `bin/service restart --skip-preflight` skips the check.
- **Console commands** against this instance need `RAILS_ENV=production`, for example `RAILS_ENV=production bin/rails runner '...'`.

The health endpoint `/up` returns `{"status":"ok","service":"paneyard"}` with an `X-Paneyard-Service: paneyard` header, so you can't mistake it for a target Rails app's own `/up`.

## Preparing a repository

Follow these steps once for each repository you want to run jobs against.

### 1. The repository and its worktrees

A workspace is a repository -- its origin -- plus the branch runs start from by default (`default_base_branch`), checked out on each machine (runner) that has it: usually a checkout you already work in, registered from this machine. Any machine that has no checkout yet clones one when it first needs it (see [Checkouts on demand](#checkouts-on-demand)). Any directory name, any parent directory, and any branch checked out: runs never work in your checkout, and Paneyard never resets, stashes or deletes it. It switches its branch only when you open the workspace's [lobby](#the-lobby) on another branch, and refuses when tracked files have uncommitted changes.

Each run gets its own **linked worktree** of the repository, on a branch `paneyard/<name>`, made by herdr (`worktree.create`) wherever your herdr config puts worktrees (by default `~/.herdr/worktrees/<repository>/<branch>`). Paneyard never chooses that location. herdr opens the worktree as the run's herdr workspace, and the session's layout is built in it. Worktree and branch names are a slug of the task plus a short run-id suffix (`GitWorktree.name_for`). The first run in a repository may also open a herdr workspace for the repository itself: that is herdr grouping a repository's worktrees, and Paneyard leaves it alone.

```
~/code/my-app/                                    <- the repository you register, on whatever branch
~/.herdr/worktrees/my-app/paneyard-add-cart-1a2b  <- a run from main
~/.herdr/worktrees/my-app/paneyard-fix-tax-9f3c   <- a run from feature/payments
```

### 2. Branches and git requirements

Each run has a **base branch**: the workspace's default unless the run names another when it is queued (`base_branch` on the run, `baseBranch` on `queue_run`, or the branch in the plugin's queue popup). The plugin names the branch your pane is on unless you type another, and `/mcp/admin`'s instructions tell an agent to pass the branch it has checked out, so in practice a run starts from whatever you are working on. It is fixed on the run when it is queued, so changing the workspace's default later doesn't move it, and two runs of one workspace can start from different branches at the same time. The run's branch starts from the base branch's current **local** tip (`git worktree add -b paneyard/<name> <path> <base>`, done by herdr), whatever your checkout has checked out, and the run merges back into that same branch when asked to merge (`Orchestrator::RunPrompt`):

```
feature/payments -> paneyard/fix-tax-9f3c -> merged back into feature/payments
main             -> paneyard/add-cart-1a2b -> merged back into main
```

The rules, checked when a workspace is registered and again when a run is queued (`Runner::Worktrees.base_branch_problem`), so a bad branch is an error then rather than a failed launch later:

- The base branch must exist **locally**. A branch that only exists on `origin` is not used directly; the error gives the command to create it locally (`git branch <name> origin/<name>`, which checks nothing out).
- The repository needs an `origin` remote. If you ask a session to push, it pushes `paneyard/<name>` to `origin`, so it must be a remote this machine can push to. It pushes only when asked to push, not when asked to commit.
- The orchestrator never fetches or pulls, so keep your base branches up to date yourself. Uncommitted changes in your checkout are not carried into a run.

To merge, a session merges into the base branch where it is checked out (if that checkout is clean), or, when it is checked out nowhere, fast-forwards it with `git fetch . paneyard/<name>:<base>`. It never switches your checkout to do it, and reports `blocked` when neither works.

For the cleanup side, `Orchestrator::WorktreeJanitor` removes a run's worktree (never its branch) on **Close session**, when you close a run's herdr workspace by hand, and on a ten-minute sweep (`WorktreeCleanupJob`, `config/recurring.yml`). It considers **only worktrees that belong to its own runs**, and removes one only when all of these hold:

- the run's session is over;
- `git status --porcelain` is empty in the worktree;
- `HEAD` is either an ancestor of the run's own base branch (`git merge-base --is-ancestor HEAD refs/heads/<base>`) or contained in some remote-tracking branch (`git branch --remotes --contains HEAD`).

Removal goes through herdr (`worktree.remove`, which needs the worktree's herdr workspace open, so the janitor reopens it first when it was closed). Anything else stays on disk indefinitely as a **kept worktree**; closing the session says it was kept. Worktrees you make yourself, and your repository's own checkout, are never touched.

### 3. What a run starts with inside the repo

A worktree is a fresh checkout of committed files only. Anything untracked or gitignored in your checkout (`.env`, `node_modules`, a local database) is **not** there. The orchestrator runs no setup commands and never infers a language, package manager, or ports. The session works those out itself each run. That puts the burden on the repository:

- **`AGENTS.md` / `CLAUDE.md` in the target repository** are how you tell a session how to set up, build, and test. Sessions start in the worktree and read the repository's own instruction files the way they would if you ran the CLI there yourself. `claude` is deliberately launched without `--setting-sources`, so it loads the repository's `CLAUDE.md` and `.claude/` settings. It does get `--strict-mcp-config`, so any `.mcp.json` in the repository is ignored in favour of the orchestrator's MCP server (`Runner::SessionArgs`). `codex` reads `AGENTS.md`.
- **Tests.** The run prompt (`Orchestrator::RunPrompt`) does not tell the session to run tests. It tells the session to leave its changes uncommitted until asked, and asks for a `report_idle` summary that includes how the change was verified. If a repository needs particular verification, put the commands in its `AGENTS.md`/`CLAUDE.md`, or in the task text.
- **Environment.** Paneyard gives a session's panes no environment of its own: each pane is your normal login shell, exactly as any herdr pane is (herdr's `worktree.create` takes no environment, and a pane inherits nothing from Paneyard's process). What a session needs from Paneyard -- its `/mcp/run` capability -- is in its CLI's own config: claude's `--mcp-config` file, codex's `-c` header override. Anything a repository needs set belongs in its own tooling (`.envrc`, `mise.toml`, its `AGENTS.md`).
- **Permissions.** Every session runs with full access and approvals bypassed (`--permission-mode bypassPermissions`, `-s danger-full-access`). The review gate is you trying the session's changes before you ask it to commit.

### 4. GitHub access

The orchestrator opens no pull requests, and its only GitHub calls are `create_workspace`'s, which use the `gh` CLI you are logged in to (see [Starting a new project](#starting-a-new-project)). What needs credentials is a session's `git push`, and it uses whatever your login shell has: an SSH key through ssh-agent for an SSH `origin`, or your `gh` login (`gh auth login`, with gh as git's credential helper) for an HTTPS one. A session pushes as you.

### 5. Register the workspace

Registering takes the repository's **path** -- the checkout, any directory in it, or a linked worktree of it, from which its main checkout is worked out -- and optionally a **name** (default: the checkout's directory name, made unique) and a **default base branch** (default: the repository's own default branch: `origin/HEAD`, then `init.defaultBranch`, then `main` or `master`, whichever exists locally; never just whatever happens to be checked out). None of these can be changed after registering; only the workspace's [layout](#workspace-layouts) can.

Registration checks everything first (`Orchestrator::WorkspaceRegistration`, which asks the runner's `check_repository`): the path exists and is in a git checkout, the default base branch exists locally, the repository has an `origin`, and no other workspace has the name or the repository. If anything is wrong, nothing is saved and every problem is listed with how to fix it. The check only looks; it never clones, fetches, switches or renames anything.

- **The herdr plugin**: the **queue** action registers the repository the focused pane is in, the first time you queue a task there.
- **MCP**, from your own agent over [`/mcp/admin`](#mcp-endpoints): the `register_workspace` tool. For example, in a Claude Code session with Paneyard registered, ask "register this repository with Paneyard", which calls

  ```json
  { "name": "register_workspace", "arguments": { "path": "~/code/my-app" } }
  ```

  or, to choose the branch runs start from, `{ "path": "~/code/my-app", "defaultBaseBranch": "develop" }`. On success it returns the workspace as `list_workspaces` shows it, plus `originUrl`. Otherwise it returns an error result whose `problems` list every problem (`code` and `message`), and your agent can run the fixes it suggests and call it again. The tool is on `/mcp/admin` only; a run session can't register workspaces.
- **Console**, which skips the check:

  ```sh
  bin/rails runner 'Workspace.create!(name: "my-app", repository_path: File.expand_path("~/code/my-app"), default_base_branch: "main")'
  ```

  (`repository_path` there records the local runner's checkout.)

- **A repository on another machine only.** With that machine registered as a runner, pass its `runner` and the path there: `{ "path": "/home/me/code/my-app", "runner": "laptop" }`. It is checked on that machine, and only that checkout is recorded; this machine clones it when a job or the lobby needs it here. The herdr plugin on that machine does this for a repository its `PANEYARD_REMOTE_PATHS` do not map.

- **Another repository of the same workspace.** `update_workspace` with `addRepository: { path }` (or `register_workspace` with `addTo`) adds a second repository, so every job gets a worktree of each. See [multi-repository.md](./multi-repository.md).

### Checkouts on demand

Each runner, this machine's included, has a **projects directory**, `~/Source` unless you choose another. The plugin's setup action (`paneyard.setup`) asks for it and saves it to the plugin's `.env` as `PANEYARD_PROJECTS_DIR`; a remote runner sends it to the orchestrator when it registers. It may well exist already, with your other projects in it.

When a job is queued on (or moved to) a runner that has no checkout of the workspace, or the lobby is opened on a machine without one, Paneyard clones the workspace's origin there as `<projects directory>/<workspace name>` and records it (`Orchestrator::WorkspaceCheckout`). Queuing stays instant: a queued job's clone happens when it starts, and if the clone fails -- most often because that machine's git has no access to the repository -- the job fails with git's reason. The clone uses the machine's own git credentials and only reads from origin. It tries the origin as recorded first, and if that fails, the same repository over the other protocol (`git@github.com:me/app.git` for `https://github.com/me/app.git`, and the other way round), so a machine that holds only ssh keys, or only https credentials, still gets its clone; the clone keeps the URL that worked as its origin, and a failure gives both attempts' errors. A clone of the same repository already at that path is reused as it is; an empty directory is cloned into; anything else there (another repository, files) is refused and left alone, so name the job's runner elsewhere or move what is there. A fresh clone has the workspace's default branch as a local branch; a job starting from another branch needs it there too (the launch error says how).

### Starting a new project

`create_workspace` on [`/mcp/admin`](#mcp-endpoints) gets a project ready and does step 5 in the same call (`Orchestrator::WorkspaceCreation`, with the runner's `Runner::Projects` doing the work). It starts from whatever already exists and does only what is missing, so it serves a brand-new project, one that so far exists only on your disk, and one that exists only on GitHub. From the herdr plugin, **New workspace** in the Paneyard menu (`paneyard.project`) asks for a project name, `owner/name` or path, then the owner and visibility, and calls it; `d` there changes the projects directory (this machine's `PANEYARD_PROJECTS_DIR`, restarting Paneyard to take it). Or ask your agent, from any session connected to `/mcp/admin` -- another workspace's lobby, say -- to "start a new project called lists with Paneyard, under Gembani", which calls

```json
{ "name": "create_workspace", "arguments": { "name": "lists", "owner": "Gembani", "description": "Mailing lists for lists.gembani.com" } }
```

**Where it goes.** `path` if given, else `<projects directory>/<name>` on the runner it is made on (`runner`, default this machine's: [Checkouts on demand](#checkouts-on-demand)). `get_settings` shows this machine's projects directory and where it comes from (`projectsDirSource`: `env`, `setting` or `default`); `update_settings projectsDir` changes it unless `PANEYARD_PROJECTS_DIR` sets it. A remote runner that registered without one refuses a call without `path`. `name` defaults to the path's directory name and is also the GitHub repository's and the workspace's name. `owner` defaults to the `defaultGithubOwner` setting, else the logged-in `gh` user.

**What it does**, depending on what it finds:

| At the path | On GitHub (`<owner>/<name>`) | Steps |
| --- | --- | --- |
| nothing | nothing | make the directory, `git init` on `main`, first commit, `gh repo create --source <dir> --remote origin` (`visibility`: `private` by default, `public`, `internal`), push `main` |
| nothing | exists | `gh repo clone`, whoever owns it; registered on its default branch |
| a directory, not git | nothing | `git init` on `main`, first commit, create the GitHub repository, push |
| a repository with no commits | nothing, or origin set | first commit (on `main`), create the GitHub repository unless it has an origin, push |
| a repository without origin | nothing | create the GitHub repository, push its default branch |
| a repository whose origin lacks its default branch | -- | push it |
| a repository whose origin has it | -- | nothing; just registered |

The first commit holds only a `README.md` (the name and `description`) and an `AGENTS.md` stub, each kept as it is if the directory already has one. Nothing else already in the directory is committed: the result's `notes` say how many files were left untracked for you to commit. A repository without origin whose name GitHub already has is refused rather than wired up, since their histories may not agree. A directory inside another checkout, or a linked worktree, is refused with a pointer to `register_workspace`.

Then it registers the workspace as `register_workspace` would, on the repository's default branch (`main` for anything it initialized), and returns it as `list_workspaces` shows it, plus `originUrl`, `githubUrl`, `steps` (what it did) and `notes`, so `queue_run` can go straight into it (from another repository's session, without `baseBranch`). It is not a job and needs none: it returns in seconds. To have the work done in stages, queue both jobs into the new workspace and give the later one `after: [the earlier runId]`, so "scaffold it, then build the subscribe page" is `create_workspace`, then two `queue_run`s.

**Checks first.** Nothing is done if anything is wrong: the name is a valid repository and directory name and not taken as a workspace, no workspace has the repository, the parent directory exists and is writable, git has a `user.name` and `user.email` when a commit is needed, `gh` is installed and logged in (`gh auth login`) when GitHub is involved, and a repository to be created has an owner that is you or an organization you are a member of. Every problem comes back with how to fix it, like `register_workspace`'s.

**If a step fails** after that: a directory this call made is removed again, as long as the call did not get as far as making a GitHub repository from it. Otherwise nothing is removed -- not a directory that existed before, not a GitHub repository -- and the error's `remaining` and message say what exists. Every call plans afresh from what it finds, so calling it again with the same arguments carries on from where the last one stopped (the message also gives the commands to finish by hand). A sandbox instance never calls GitHub.

### 6. First run

Queue it from herdr with the plugin's **queue** action in a pane of the repository: give it a task, a base branch (the pane's branch by default), and a driver and model (by default the agent running in that pane, on the model it is using now). Or queue it over MCP (below). Within a few seconds `RunDispatchJob` claims it, and herdr opens a workspace for the run's new worktree with the agent in it, plus whatever tabs and panes that workspace's layout defines.

It worked when the session calls `report_idle` and the report action shows its checkpoint. Ask it to commit and push, and `git -C ~/code/my-app ls-remote origin 'paneyard/*'` then lists the branch.

If the launch fails, the runs action shows the error. The common ones:

| Error | Cause |
| --- | --- |
| "Base branch `x`: there is no local branch `x`" | The base branch was deleted or renamed after the run was queued ([step 2](#2-branches-and-git-requirements)). |
| "herdr could not create the worktree" | herdr refused `worktree.create`, for example because something already exists at the path it chose for the branch. |
| herdr unreachable | herdr isn't running, or `HERDR_SOCKET_PATH` points at the wrong socket. |
| "never became ready" | The agent CLI is missing from your login shell's `PATH`, isn't signed in, or rejected the model. Paneyard keeps the agent pane's last screen in the run record. |
| "claude stopped at its folder-trust prompt" | Open `claude` once in the repository and trust it; its worktrees count as the same project. |

## Workspace layouts

The plugin's `paneyard.layout` action opens the primary **Layout** editor inside Herdr: an interactive builder for the tabs and panes its runs open with. It redraws a tree preview while you add or edit panes, choose the earlier pane each splits from, set right/down and an optional ratio, delete leaf panes, or reset to the default. Raw YAML is available as an advanced option. Until you change anything, the workspace uses the default layout: the agent alone. The layout is stored as YAML (`workspaces.layout`), in this shape:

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
      - name: test-log
        command: tail -f log/test.log
        split: { of: dev-log, direction: down }
```

Have as many tabs as you like, each with as many splits as you like. The agent pane is the only one that is required, and it is always the first pane of the first tab, which is the tab a run opens on. Every other pane is split off an earlier pane in its own tab, `right` or `down`; `ratio` is the share the pane being split keeps. A `command` is typed into the pane's own shell in the run's worktree; every pane is your normal login shell, with no environment of Paneyard's. A pane with no command is a plain shell. The panes are only set up when the session starts. The orchestrator never watches or restarts them, and Close session, or the agent pane going away, closes all of them. See [workspace-layouts.md](./workspace-layouts.md) for the design.

## How a run works

1. **Queue it.** Creating a run starts nothing. It waits for a slot. The cap is global across every workspace: `PANEYARD_MAX_CONCURRENT_RUNS`, default 4.
2. **Dispatch.** `RunDispatchJob` claims the oldest queued run that is not waiting on another. `StartRunSessionJob` has herdr create its worktree from the run's base branch and open it as a herdr workspace, and starts one interactive session in it, with the task as its first prompt.
3. **Work.** The session owns the job. It explores, edits, and runs the repository's own commands, then leaves its changes uncommitted for you to try. Ask it to commit, push, or merge back into its base branch when you're happy; each is a separate request, and it does only the one you ask for. Watch and steer it in your herdr client.
4. **Report.** The session calls the `report_idle` MCP tool (`done`, `blocked`, or `failed`) each time it stops working. This does not end the run: the pane stays open and the slot stays held. Each report is a checkpoint covering the interval since the last one, written as a full Markdown report, and the runs/report actions list them in order.
5. **Decide.** Read the reports, then either send more work or **Close session**, which quits the CLI, closes the herdr workspace, and frees the slot. An unreviewed run keeps holding its slot, so it blocks the queue. Pull requests are yours to open from a pushed branch.
6. **Clean up.** `WorktreeJanitor` has herdr remove the worktree on Close session if its work is saved (in its base branch, or pushed; see [Branches and git requirements](#2-branches-and-git-requirements)), and otherwise keeps it until you push, merge, or remove it.
7. **Reopen, if need be.** A closed run is not necessarily final. **Reopen session** (`o` on a run's screen in the plugin's runs popup, or `reopen_session`) queues it again, ahead of runs queued after it first was, and `StartRunSessionJob` gives it a new session on its own branch when a slot is free (`Orchestrator::SessionReopen`): in its worktree if that was kept, or in one herdr makes again on the existing branch, as it is, if it was removed. The new session resumes the previous one's CLI conversation (`claude --resume`, `codex resume`) when the worktree is back at the same path, which it normally is since herdr names it after the branch; otherwise, or if the resumed CLI does not come up, it starts a fresh conversation in the same pane, with the task and the newest report. Either way it is told to report where the run stands and wait. A run whose branch has been deleted as well cannot be reopened.

### Moving a run to another runner

With a second machine registered as a runner (`register_runner`, which the plugin does in remote mode with `PANEYARD_RUNNER_URL`), a run can move between machines: `m` on its screen in the plugin's runs popup (**Move to** a runner), or `move_run` on `/mcp/admin` (`workspace`, `runId`, `toRunner`, optional `force`). `get_run` lists the runners it can move to as `moveTo`. `Orchestrator::RunMove` does it in this order:

1. **Check.** The destination is another registered runner with a checkout of the workspace, or a projects directory to clone one into first ([Checkouts on demand](#checkouts-on-demand)). The run has a branch, and it is not queued or starting. A session still working is refused unless `force` is passed, which closes it mid-turn. The destination is asked which of the run's base commits it has before anything changes. It runs `git fetch origin` there if any is missing; that only reads from origin. So a runner that doesn't answer refuses the move with nothing touched.
2. **Close.** A live session goes through **Close session**, which also saves its transcripts. The worktree is removed only if its work was already saved, as usual.
3. **Export** on the runner it leaves. Git bundles the branch's commits; the bundle leaves out the base commits the destination already has, and carries the whole branch if it has none. The worktree's state crosses as binary diffs of its staged and unstaged changes and a tar of its untracked, non-ignored files. A fingerprint goes with them: HEAD, the index's tree and the tree of the whole worktree, so the two sides can be compared by object id. The run's saved transcripts go too. The orchestrator relays all of it, so the runners never talk to each other.
4. **Import** on the destination. The bundle is fetched into a local branch of the same name. That branch is created, or fast-forwarded if it is behind. A branch of that name that has diverged is refused. The worktree is provisioned on the branch, the changes applied (staged ones staged again), and the result checked against the fingerprint. If any step fails, the import undoes itself there: it removes the worktree and branch it made, which are copies of work still on the source. A worktree the run left on this machine when it moved away is reused, after being reset, only while its fingerprint is still the one it left with. If anything in it changed since, the move is refused. The transcripts go where that machine's CLI looks for the new worktree's conversations, with their recorded `cwd` rewritten. For claude that is `~/.claude/projects/<encoded path>/`; for codex, `sessions/YYYY/MM/DD/`.
5. **Switch and reopen.** The run's runner and worktree become the destination's, and the move is recorded (`RunMoveRecord`; `get_run`'s `moves`: from, to, what crossed, the worktree left behind and its state). Then the run is reopened through **Reopen session**. The new session tries to resume the conversation. That was confirmed live for claude, from macOS to Linux and back (once the transcripts went into every claude config directory, `Transcripts.claude_config_dirs`); codex has not been tried across machines. If it doesn't come up, the session starts fresh with the task, the newest report, and a note that the run moved.
6. **The worktree left behind** is released by the usual rule: removed only if it is clean and its HEAD is in the base branch or pushed. Usually it is kept, since it is dirty or unpushed. `WorktreeJanitor` keeps sweeping it on that runner, so it goes once its work is saved there, and it is never force-removed.

Paneyard still never commits, pushes or merges: the bundle carries only commits the session made, and the uncommitted state lands uncommitted. Nothing is lost if a step fails. Until step 5 the run is still on the runner it was on, with its worktree as it was, and the error says so. A session closed in step 2 stays closed: reopen it where it was, or try the move again. Files git ignores don't move, so dependencies and build output have to be set up again on the other machine. A sandbox moves runs only within its root. It fetches only from an origin inside the root, and writes transcripts only into a CLI config inside it; otherwise it keeps just the runtime copy.

**Runs queued after other runs.** `queue_run`'s `after` takes the runIds of runs in the same workspace and base branch whose work this one builds on. It stays queued, holding no slot, and the dispatcher passes over it until every one of them has its work merged into that base branch (`Orchestrator::RunDependencies`). Only then does it get its worktree, from the base branch including that work. "Merged" is read from git: the dependency's branch has commits beyond the commit it started from, and its tip is in the base branch, by a merge or a fast-forward. Nothing in Paneyard records a merge, and a run's status cannot tell you either way. A squash or rebase merge is not detected. While it waits, `list_runs` and `get_run` show `after` and `dependencies` (`state` `waiting` or `blocked`, `reason`, and each dependency's status and whether it is merged), and the plugin's jobs list shows it as `queued/waiting` or `queued/blocked`. It is **blocked** when a dependency failed or stopped with its work not merged. Reopening that dependency makes it wait again. Otherwise release it with `s` on its screen in the plugin's jobs popup, or `update_run_dependencies` with an empty `after` (or point it at other runs). It then starts from the base branch as it is. Or give up on it: `x` on its screen, or `cancel_run`, cancels it (below). Dependencies only gate a run's first launch.

**Cancelling a queued run.** A run that is queued and has no session yet can be taken out of the queue with `x` on its screen in the plugin's jobs popup, or `cancel_run` (`Orchestrator::RunCancel`). It becomes `stopped` and never launches, `get_run` shows `stopReason` ("Cancelled by the operator before it started."), and a run queued after it shows as blocked. A run that is launching, running or awaiting review is refused: end its session with **Close session** instead. Cancelling and the dispatcher claiming a run are the same conditional update on `queued`, so a run is either launched or cancelled, never both. **Reopen session** queues a cancelled run again.

**Queued behind.** `queue_run` and `reopen_session` answer with `queuedBehind`: how many older queued runs, in any workspace, the dispatcher would start first (`Orchestrator::RunQueue`, the same rules `RunDispatchJob` uses). A run waiting or blocked on its own `after` is not counted, since it will not delay this one.

**Unattended jobs.** `queue_run` on `/mcp/admin` can also give a job:

- its own prompt `instructions`;
- `finishPolicy: local_handoff`: it commits locally and ends itself with `job_finished`, saving artifacts and optionally queuing a successor from its candidate commit, with no push or merge;
- `mode: headless`: its session runs in a named herdr session you can attach to later with `herdr session attach <name>`;
- `timeoutMinutes`.

See [Unattended jobs](./unattended-jobs.md).

If a session dies without reporting (pane closed, CLI crashed), `RunSessionReconcileJob` notices within about 30 seconds and frees the slot.

There is no cost or token accounting for sessions: they are real interactive terminal UIs, not structured-output batch jobs.


Only when the operator explicitly asks to **end the job/session**, the agent completes every requested action and calls the run-session-only `job_finished` tool with a final Markdown `summary`. For example: "merge into main, then end the job" or "push the branch, create a PR, then end the job." A push, PR creation or merge alone is not permission to end: the agent reports through `report_idle` and keeps the pane open. This is the narrow exception allowing an agent to close its own session. Paneyard verifies the actual local branch tip and worktree HEAD are in the run's own base branch, or that the clean worktree HEAD matches the branch tip at its actual configured push destination. Push verification queries the remote directly; stale remote-tracking refs do not count. It uses the branch's configured upstream remote/ref, or `origin` and the run's branch name when no upstream is configured. Failed verification before shutdown leaves the session open; a cleanup failure after shutdown keeps the worktree for retry.

Paneyard never commits, pushes, merges or creates PRs, and never force-removes dirty or unsaved work. Commit, push, merge and PR creation remain user-authorized actions performed by the agent. When a PR was requested, create it successfully before calling `job_finished` and include its URL in the summary; Paneyard verifies Git preservation, not GitHub PR state. A PR may remain open for review after its session and disposable worktree are removed; its branch remains. Ordinary pauses, blockers and completion awaiting review use `report_idle`, which keeps the session and slot open; operator **Close session** retains its existing behavior.

`job_finished` records one final checkpoint and a durable request, returns an acknowledgment, and arms shutdown when the HTTP response body closes, with a five-second grace period. Shutdown uses the existing session-close and janitor paths; the branch, checkpoints, run history and operator checkout are preserved. The concurrency slot is released on session close and dependent jobs still use Git merge checks. Cleanup failures are recorded in `get_run`'s session finalization fields and retried by the queue and recurring reconciler; worktree cleanup also retains its periodic sweep. A later edit, branch change or remote verification failure can prevent shutdown on revalidation; inspect the error and correct it or use operator Close session, which preserves unsaved work.

Repeated calls while the capability is live acknowledge the same request without adding checkpoints. If the response was interrupted before its body closed, retry with the same live capability to arm shutdown. Once the session ends, its capability is revoked and retries return HTTP 401: use the operator's `/mcp/admin` `get_run` to inspect completion and cleanup errors instead. Reopening a session supersedes old cleanup requests so they cannot close the new session or remove its worktree.

If `finalizationRequestedAt` is set but `finalizationReadyAt` is absent, shutdown has not been armed. This can also happen with older versions when the client's `job_finished` request included `_meta`. After installing the fix and restarting, retry `job_finished` from that still-live session; it acknowledges the existing request without adding a checkpoint and arms shutdown when the new response closes. Restart recovery only retries requests with `finalizationReadyAt`: it cannot infer acknowledgment delivery from acceptance alone. Git preservation is rechecked before shutdown, so later edits or an unavailable push destination keep the session open with a finalization error.

## Command sessions

A command session is a run with no agent: Paneyard runs a command you give it in a checkout of the workspace at a commit, keeps its log, and stops it, with the same lifecycle and visibility as a job (`Orchestrator::CommandSession`, `Runner::Command`, `script/command_session`). It is what Lab and the factory client use for anything that is "run this in the repository at that commit": checks and tests, benchmarks, `serve: true` checks, and previews of a pull request. They map their own names onto it: Lab's `$FACTORY_OUT` is the session's `$PANEYARD_OUT` (pass it on in the command, `FACTORY_OUT="$PANEYARD_OUT" bin/check`), and a preview is a command with `port: true`.

- **Queue it** with `queue_run` on `/mcp/admin` and `kind: "command"`, `workspace`, `command` (a shell string, run as given with `sh -c`; resolving a named check into a command is the caller's job), and optionally `ref`, `env` (an object of names to strings), `port: true`, `longLived: true`, `timeoutMinutes`, `runner`, `after`, `clientKey` and `task` (a label; default the command). It needs no driver or model, and those are refused, as is everything else that is an agent's (instructions, finishPolicy, mode, backend). From a terminal: `paneyard command [--workspace NAME] [--ref REF] [--port] [--long-lived] [--timeout MINUTES] [--env NAME=VALUE]... [--runner NAME] [--attach] -- COMMAND...`, in the workspace your directory is in unless `--workspace` names one. Only the operator queues one: `/mcp/run` refuses it, since it runs whatever it is given on the runner.
- **Checkout.** A `git clone --shared` of the runner's checkout, detached at `ref`: a branch, tag or commit the repository has, else a ref fetched from its origin into the clone, such as a pull request's `refs/pull/N/head`. Default: the run's base branch. The commit is `get_run`'s `command.commit`. It is the session's own, in `<runtime root>/command-sessions/<key>/checkout`: nothing in the repository changes, there is no branch and no worktree, nothing merges back when it ends, and there is no handoff. The checkout is removed when the session ends.
- **Process.** `script/command_session` runs it in a process group of its own, detached, so it outlives a restart of Paneyard, with stdout and stderr together in `output.log`. The command gets `$PANEYARD_OUT`, an empty directory for result files, and with `port: true` a free port in `$PORT` (`get_run` shows it as `command.port`). Its environment is the runner's own, as an agent session's is, plus `env`. It needs no herdr, so it works on any runner, a laptop's local one included; the runner must report the `command_sessions` capability.
- **Ending.** It ends by itself with its exit status: `0` is `completed`, anything else `failed`, with the tail of its log as the session's `lastScreen` and in `get_run`'s `command.logTail`. At its timeout (`timeoutMinutes`, default 60) it gets SIGTERM, then SIGKILL ten seconds later, and is `failed`. A server-like command (`port: true` or `longLived: true`) is up until it is cancelled or its timeout, which defaults to a day (at most a week). `cancel_run` (or Close session, or `x` on its screen in the plugin's jobs popup) stops a queued or running one: SIGTERM to its whole process group, SIGKILL to what is left after fifteen seconds, and the run is `stopped`. Whenever it ends, whatever it left running in its group is killed. It cannot be reopened: queue it again.
- **Seeing it.** `list_runs` and `get_run` mark it `kind: "command"` (driver `command`); the plugin's jobs list shows `command` in the driver column, and its screen the command, ref, state, exit status, port, out files and log tail. `get_run`'s `command` has `state` (`queued`, `starting`, `up` or `ended`), `exitStatus`, `commit`, `port`, `logTail`, `outDir` and `outFiles` (each `path` and `bytes`); `outFile: "<path>"` returns one out file's content (up to 1 MB; base64 if it is not text), and `transcriptFrom` reads the log by line from a position, as for a process-backend agent. `paneyard attach <run>` follows the log live until the command ends, then prints its exit status; it sends nothing (a command takes no input) and ctrl+c detaches. After it ends, its log and out files stay readable through `get_run` from `<runtime root>/command-sessions/<key>`.
- **Several repositories.** In a workspace with several, the checkout holds each repository at `<checkout>/<name>` and the command starts in `<checkout>`. `ref` may be `{ name: ref }`, and `get_run`'s `command.repositories` lists each one's ref and commit ([multi-repository.md](./multi-repository.md)).
- **Slots.** A command session never takes an agent slot (`PANEYARD_MAX_CONCURRENT_RUNS` counts agents only). Commands have their own cap, per runner: `PANEYARD_MAX_CONCURRENT_COMMANDS`, default 4. A long-lived one takes no slot at all, so a preview held for a day never blocks an agent job or a check.

## The lobby

A workspace's lobby is your own agent session on the repository's checkout, where you integrate: hand off jobs, read their reports, and merge their branches. Open it with the plugin's **open the lobby** action (`o` in the menu), which lists every workspace and defaults to the repository your pane is in, or have an agent call `open_lobby` on `/mcp/admin`. Paneyard opens a herdr workspace on the checkout, laid out like a job's, and starts claude or codex in it, already connected to `/mcp/admin`. Nothing is typed into it: you speak first.

- **Branch.** It opens on whatever the checkout has checked out, switching nothing, unless you name another branch. In the plugin, `#123` means pull request 123's head branch, which `gh` looks up; a pull request from a fork can't be opened. A branch only origin has is fetched and checked out tracking origin.
- **One at a time.** It is the checkout itself, so it is on one branch at a time. Opening it on another branch switches the checkout, and only when tracked files have no uncommitted changes; git's own refusals stand too, such as a branch checked out in a job's worktree. While a lobby is live on one branch, opening it on another is refused. Opening it on the branch it is on takes you to it.
- **Not a job.** It takes no slot, never reports, and Paneyard never closes it. Quit its agent or close its herdr workspace when you're done. The next open closes whatever is left of it and starts a new one.

## MCP endpoints

- **`/mcp/run`** is what each session talks to, authenticated by a per-session bearer token that dies with the session. It has `report_idle`, `job_finished`, and the shared tools below. From a run, `send_session_message` reaches only the other runs of the same workspace, never the run itself. The orchestrator wires it into each CLI automatically, so you don't configure anything.
- **`/mcp/admin`** is **unauthenticated** and lets your own MCP clients queue and inspect runs. Keep it on loopback (see [SECURITY.md](../SECURITY.md)). Its tools are `queue_run` (task, `workspace` name, optional `baseBranch`, `driver`, `model` and `after`, see [Runs queued after other runs](#how-a-run-works); or `kind: "command"`, see [Command sessions](#command-sessions)), `list_models` (`driver`: the model ids that driver's CLI offers, and the default), `list_runs`, `get_run`, `list_workspaces` (each workspace's name, repository path on this machine or null, `originUrl`, the runners it can run on with its checkout on each or `checkedOut: false`, default base branch, layout, active-run count, and which one `list_runs` and `get_run` default to when `workspace` is omitted), `register_workspace` (`path`, optional `name`, `defaultBaseBranch` and `runner`, the machine the path is on; checks everything first and creates nothing if anything is wrong, see [step 5](#5-register-the-workspace)), `create_workspace` (`name` and/or `path`, optional `owner`, `visibility`, `description` and `runner`; gets a new, local-only or GitHub-only project ready and registers it, see [Starting a new project](#starting-a-new-project)), `get_settings` and `update_settings` (`projectsDir`, this machine's projects directory, and `defaultGithubOwner`; applied at once, an empty string clears one), `update_workspace_layout` (`workspace`, complete layout YAML; empty resets it to the default), `close_session` (`runId`, `workspace`; the herdr plugin's close action uses it), `reopen_session` (`runId`, `workspace`; queues a closed run again for a new session, see [How a run works](#how-a-run-works)), `register_runner` and `list_runners` (the machines runs happen on, each with its `projectsDir`; `queue_run` takes an optional `runner`, which may be one with no checkout yet), `move_run` (`runId`, `workspace`, `toRunner`, optional `force`; see [Moving a run to another runner](#moving-a-run-to-another-runner)), `cancel_run` (`runId`, `workspace`; stops a queued run that has not started, see [Cancelling a queued run](#how-a-run-works), or a command session queued or running, see [Command sessions](#command-sessions)), `update_run_dependencies` (`runId`, `workspace`, `after`; re-points or, with an empty list, releases a queued run waiting on others), `open_lobby` (`workspace`, optional `branch`, `driver` and `model`; see [The lobby](#the-lobby)), `send_session_message` (`runId`, `workspace`, `message`; also on `/mcp/run`), and `ping`. `send_session_message` is for when you ask an agent to pass something on to a running job ("send run X this finding"): it types the message, after a `[Paneyard: message relayed from ...]` line, into that job's live session through herdr, as if you had typed it there. It is refused when the run has no live session, is still starting, its pane or CLI is gone, herdr does not answer, or the agent is waiting at a permission prompt (so the message cannot answer it). A busy agent gets it as input typed while it works. `submitted: true` means herdr accepted the input, not that the agent has read it. `list_workspaces` also gives each workspace's open `lobby`, with its branch and whether its agent is still `live`. `list_runs` and `get_run` give a follow-up -- a run whose base branch is another run's branch -- that run as `parentRunId`, and `get_run` lists a run's `followUpRunIds` and says whether it is `reopenable` (and if not, `reopenProblem`), which runners it can move to (`moveTo`) and where it has moved (`moves`). The plugin's `paneyard.layout` action builds and validates the layout inside a Herdr popup. Its `paneyard.setup` action detects Claude Code and Codex, asks before changing their user configuration, and registers the plugin's own URL. Manual equivalents are:

  ```sh
  claude mcp add --transport http -s user paneyard http://127.0.0.1:7263/mcp/admin
  codex mcp add paneyard --url http://127.0.0.1:7263/mcp/admin
  ```

  From here `queue_run` always needs `workspace`: it never falls back to a default, so a job can't land in an unrelated workspace because the repository you are in isn't registered. The endpoint's server instructions, which Claude Code reads, spell out the flow: `list_workspaces`, match `repositoryPath` against the repository (its main checkout, from a linked worktree), `register_workspace` if nothing matches (or `create_workspace` when you ask for a new project, or one not set up yet), then `queue_run`. So in a repository that isn't registered, "queue a job to …" registers it first, and "queue a job from this branch" passes the branch the agent is on as `baseBranch`.

See AGENTS.md's "MCP Boundary" for the design rules behind both.

### Subscription usage

The read-only admin tool `get_subscription_usage` takes `driver: "claude"` or
`driver: "codex"` and reports the daemon machine's account windows. Each window
has an ID, a used fraction, a duration in seconds and a UTC reset timestamp.
A zero-usage window can have a null reset when it has yet to begin. Incomplete
or unavailable provider readings never become estimated usage.

Claude uses the signed-in Claude Code profile and Anthropic's account-usage
endpoint. If a custom `CLAUDE_CONFIG_DIR` is set in your shell, set the same
path in the daemon's environment. Paneyard reads current credentials without
refreshing or writing them. Codex uses the installed CLI's App Server account
RPC. Reads are cached for 90 seconds, and the response keeps the original
observation time. No agent session or model call is needed.

[Codex App Server protocol](https://learn.chatgpt.com/docs/app-server)

## The sandbox

`bin/sandbox` runs this checkout's code as a complete, isolated instance, useful both for trying the orchestrator out and for testing changes to it:

```sh
bin/sandbox start [--real-herdr]                # boot tmp/sandbox, seed a scratch workspace, print its URL
bin/sandbox status
bin/sandbox stop
bin/sandbox reset                               # stop and delete tmp/sandbox
bin/sandbox verify [--keep]                     # boot a fresh instance and drive a run through it end to end
```

It runs real Puma and Solid Queue with the real recurring schedule on a free `127.0.0.1` port, with its own SQLite files, pid and log under `tmp/sandbox/`, beside a **fake herdr** whose "agents" are scripted processes that never call a model. Put a `[fake-agent: done|blocked|failed|dirty|crash|manual|working]` directive in a task to choose what the fake agent does (default `done`). While `PANEYARD_SANDBOX=1`, `Orchestrator::Sandbox` refuses your real herdr socket and any repository or process outside the sandbox. Its scratch repository has a second branch, `feature/sandbox`, to queue a run from something other than `main`. It never touches `storage/production*.sqlite3`, `tmp/pids/production.pid` or the production port.

- `--real-herdr` opens the sandbox's runs in your own herdr (workspaces labelled `[sandbox] ...`) running the real agent CLI, which **spends real model usage**, on throwaway tasks in the scratch repository.

## Smoke-testing unattended jobs: `script/smoke_jobs`

`script/smoke_jobs` checks what [unattended jobs](./unattended-jobs.md) and the [process backend](./process-backend.md) do, end to end, through isolated instances of this checkout. Each case queues a short job with a tiny task (append one line to `NOTES.md`, write `env` to a file) and checks the result from outside: `get_run`, the branch and its origin, the saved prompt and artifacts, herdr's own session list, notifications, and the daemon's files and processes.

| Group | What it checks |
|---|---|
| 1 local_handoff | A `local_handoff` job commits, ends itself with `job_finished`, frees its slot (a job queued behind it starts), and nothing is pushed or merged. The same task under the default policy is refused until pushed and stays open. |
| 2 headless | A headless job in its own named herdr session; two jobs sharing one `herdrSession`, where one ending closes only its workspace; `timeoutMinutes 1`; one notice to your herdr for a blocked job. Needs the `herdr` binary, and is skipped (and the run marked incomplete) without it. |
| 3 instructions | Caller `instructions` reach the prompt file, declared `artifacts` are saved, and `successors: 1` with two `job_finished` calls queues exactly one follow-up, from the candidate commit. |
| 4 process | `claude -p` and `codex exec` jobs complete with no herdr involved; herdr-only options on a process-backend job are refused. |
| 5 without herdr | With no herdr binary or socket, `get_settings` says the default is process and why, `open_lobby` and layouts refuse, and a job naming no backend completes on process. With herdr, the default stays herdr. |
| 6 daemon | `paneyard service install` writes the user unit; the unit's own `ExecStart` starts Paneyard with no herdr; `paneyard setup` finds it; a job completes; `ExecStop` and `service uninstall` leave nothing running or installed. |
| 7 environment | A process-backend and a headless job's environment has none of Paneyard's own variables (Bundler, Ruby, Rails, `PANEYARD_*`, the daemon's). |

```sh
script/smoke_jobs [DIR]                        # dry: scripted stand-in agents, no model (about 5 minutes)
script/smoke_jobs --groups 1,3 [DIR]           # some groups only
script/smoke_jobs --estimate                   # what a paid run would cost
script/smoke_jobs --paid [--max-usd 10] [DIR]  # the real claude and codex CLIs: spends money
script/smoke_jobs --calibrate DIR              # dry, careful vs careless stand-ins: can the checks fail?
```

It prints PASS or FAIL for each check and exits non-zero on any failure. With an output directory it also writes `summary.json` (`status` `complete` or `incomplete`, each check with its evidence), `provenance.json`, `runs.json` (`get_run` of every job) and `logs/` (instance and daemon logs, process sessions' streams).

**Dry**, the default, puts stand-ins on the instances' `PATH` as `claude` and `codex`. They are `script/smoke_claude` in a herdr pane and `script/fake_agent` as `claude -p` or `codex exec`, and they follow the steps the smoke test appends to each task (`PaneyardSandbox::SmokePlayer`). `--careless` swaps those steps for what a sloppy agent does: forgets to commit, pushes, ignores instructions, does not wait or ask. The checks must fail it, and `--calibrate` runs both and writes `calibration.json`.

**Paid** (`--paid`) gives the real CLIs the same task text, without the steps. It uses claude's `haiku` (`PANEYARD_SMOKE_CLAUDE_MODEL`) and, for codex, the last small-tier model (`mini`, `nano`, `luna`, `lite`) that `codex debug models` lists, or `PANEYARD_SMOKE_CODEX_MODEL`, which it refuses before starting unless codex offers it. It runs 15 claude sessions and 1 codex session. It prints its estimate first (about $4.75 at most, roughly half that typical) and refuses to start above `--max-usd` (default 10). Without `--paid` nothing calls a model.

Isolation: everything lives in one scratch directory, removed at the end, pass or fail. Every XDG directory points there, so herdr's sessions, config and worktrees, the instances' databases and runtime files, and the daemon's state and service unit are all scratch. `systemctl` is a recorder, so your user systemd manager never loads the unit; the smoke test runs the unit's `ExecStart` and `ExecStop` itself, with the unit's environment. Notifications go to a recorder, never to your herdr. Dry mode's `HOME` is scratch too, and its claude stand-in, like claude, sits at a folder-trust prompt in a folder Paneyard did not mark trusted. Paid mode keeps your `HOME` (and any `CLAUDE_CONFIG_DIR`/`CODEX_HOME`) so the CLIs are logged in. As a result, the scratch worktrees are marked trusted in claude's config, and the sessions use your claude and codex settings.

It is also the Lab experiment `local-handoff-self-finish` in `lab.toml`.

## Smoke-testing a job's cleanup: `script/smoke_cleanup`

`script/smoke_cleanup` queues one unattended job (process backend, isolated instance, no herdr) that commits a line, leaves a preview server running and is told to delete its throwaway files, in a repository whose claude settings make it ask before `kill` or `rm`. It checks that the job still ends itself with `job_finished` instead of waiting at the denied cleanup, that its `TMPDIR` was its own scratch folder, that Paneyard stopped the server when it ended (and said so in the run), and that the folder was removed. Dry by default; `--calibrate` shows a scripted job that waits at the denial fails. `--paid` runs the real claude on haiku as the job (about a cent a run, capped by `--max-usd`), `--insist` asks for the cleanup outright, and `--app-root DIR` runs it against another checkout's code, such as main's. It is the Lab experiment `denied-cleanup-does-not-hang-job`.

## Smoke-testing multi-repository jobs: `script/smoke_multi_repo`

`script/smoke_multi_repo` asks an `/mcp/admin` agent for one change that needs edits in two repositories of a project (lib's `hello` becomes `greet`, and app's call to it changes too). It then checks from outside that the agent queued one job, that the job had a worktree of both, and that both repositories got a candidate commit with the change. The jobs run on the process backend in an isolated instance with no herdr. Dry, the default, uses scripted players; `--calibrate` shows that a careless one (a job per repository) fails the checks. `--paid` runs the real claude on haiku as both the admin agent and the job's session: about $0.01 to $0.02 a run, capped by `--max-usd`. `--app-root DIR` runs it against another checkout's code, such as main's, where the project can only be two workspaces. It is the Lab experiment `admin-agent-multi-repo-change`.
