# Multi-repository workspaces

A workspace may hold several repositories: one product split across a service, a library and a client, or a project whose tests need sibling repositories checked out beside it. A job queued in such a workspace gets **one job directory with a worktree of every repository**, so one agent session can make a change that spans them, and finish with a candidate commit in each repository it changed.

A workspace with one repository, which is every workspace registered before this and every one registered the usual way, works exactly as before. The job's worktree is herdr's, there is no job directory, and every field, tool and argument means what it did.

## The list

A workspace's repositories are an ordered list:

- **The primary repository** is the one the workspace was registered with. It is the workspace's own `repositoryPath`, `defaultBaseBranch`, `originUrl` and per-runner checkouts. Its name comes from its checkout's directory, and is fixed once a second repository is added.
- **The others** each have a **name** (a short slug: letters, digits, `.`, `_`, `-`, unique in the workspace; it is the directory `<job directory>/<name>`), a **default base branch**, an **origin** and a **checkout per runner**.

`list_workspaces` shows the whole list as `repositories`, primary first, each with `name`, `primary`, `repositoryPath` (this machine's checkout), `defaultBaseBranch`, `originUrl` and `checkouts` (runner name to path).

These tools change it (all of them on `/mcp/admin` only):

- `update_workspace` takes `addRepository: { path, name?, defaultBaseBranch?, runner? }` and `removeRepository: <name>`. Adding checks the checkout as `register_workspace` checks one: a git checkout, with a local default branch and an `origin`, not already another workspace's. Naming a repository the workspace already has records that repository's checkout on `runner` instead, which is how a repository gets its path on another machine. Removing is refused for the primary repository, and while a queued or running job uses the repository. It only forgets the repository: nothing on disk changes.
- `register_workspace` with `addTo: <workspace>` adds a checkout to an existing workspace instead of registering a new one (`name` is then the repository's name).
- `create_workspace` with `addTo: <workspace>` sets a new project up (directory, git, GitHub, push) and adds it as another repository of that workspace.

## A job

Jobs keep the repositories they were queued with (`runs.repositories`); adding or removing one later does not change them.

- **Base branches.** `queue_run`'s `baseBranch` is still a string for the primary repository. It may instead be an object, `{ "lib": "develop", "app": "main" }`, and each repository it leaves out starts from its own default base branch. Every one is checked before the job is queued.
- **The job directory.** At launch every repository is checked out on the runner first, and each one it lacks is cloned into its projects directory as `<workspace>-<name>`. Then the runner makes one directory beside the primary repository, `<its parent>/.paneyard-jobs/<its directory name>/<branch>`, with a linked worktree of each repository at `<job directory>/<name>`. Each worktree is on the job's `paneyard/<name>` branch, from that repository's own base. herdr cannot put several worktrees side by side, so these are plain `git worktree add` (`Runner::Jobs`), as the process backend's are. The session's herdr workspace is opened on the job directory (`workspace.create`), and the agent starts there. On the process backend there is no herdr workspace, and the CLI runs in the job directory.
- **The brief** lists each repository: its worktree, its base branch and commit, and the operator's checkout. It says that each worktree is its own repository, and that the rules about committing, merging and the operator's checkout hold for each repository in turn, with its own base.
- **`get_run`** shows `repositories`: each one's `worktree`, `branch`, `baseBranch` and `baseSha`. `worktree` is still the primary's.

## Finishing

- **`job_finished` under `local_handoff`** checks every worktree as it checks one: on its branch's tip, with nothing uncommitted. Any uncommitted change in any of them is refused, naming the repository, while the session can still act on it. Artifacts are the primary worktree's. It records a candidate commit for each repository with commits on its job branch, and none for one the agent left untouched. `get_run`'s `candidates` is that list (`name`, `branch`, `commit`). `handoff.commit` and the other single-candidate fields stay the primary repository's, as before. A successor starts each repository from that repository's candidate.
- **Under the default policy**, `job_finished` verifies every repository's branch and worktree against that repository's own base branch, merged or pushed.
- **Merging back** is per repository: each changed repository's job branch into its own base branch, by the session when asked, or by the operator.
- **`after`.** A job queued after a multi-repository job waits until every repository that job changed has its commits in that repository's base branch. Repositories it left untouched are not waited on.

## Command sessions

In a multi-repository workspace a command session gets each repository checked out at `<checkout>/<name>`, and the command starts in `<checkout>`. That lets a check run one repository's tests against another's code. `ref` may be an object `{ name: ref }`; each repository it leaves out is checked out at its base branch. `get_run`'s `command.repositories` lists each one's `ref` and `commit`.

## Cleanup, close, cancel, reopen, move

All of these act on every worktree of the job:

- **Clean up.** The janitor, Close session and the reconciler release each worktree by the usual rule: removed once clean and in its own base branch or pushed, kept otherwise. The job directory goes with its last worktree. The worktrees are git's, so their herdr workspace is closed on Close session either way.
- **Reopen** has the runner make the job directory again on the job's branches. Worktrees that are still there are reused, and the rest are recreated at the same paths.
- **Cancel** stops a queued job, which has no worktrees yet.
- **Take over** (process backend) resumes the conversation in the job directory.
- **`move_run`** carries every repository's branch, uncommitted changes and untracked files to the other runner. That runner clones any repository it lacks first, and the job's worktrees go in its own job directory there. Worktrees left behind on the source are released by the usual rule, each recorded in the move's `transferred.repositories`.

## Not supported yet

- A shared named herdr session (`queue_run`'s `herdrSession`) for a multi-repository job: refused when queuing.
- `move_run` for headless and process-backend jobs, as for any job.

## Trying it

- `spec/integration/multi_repository_spec.rb` runs a two-repository job end to end: both worktrees made, one or two candidates, an uncommitted change refused, merge-back and `after`, reopen, and a command session at two refs.
- `bin/sandbox verify` has a two-repository step.
- `script/smoke_multi_repo` (the Lab probe `admin-agent-multi-repo-change`) asks an `/mcp/admin` agent for one change that needs edits in two repositories, and checks that it queued one job and that both repositories got commits. It runs dry with scripted players by default. `--paid` uses haiku (about a cent or two a run), `--calibrate` shows that a careless player fails the checks, and `--app-root` runs it against another checkout's code, such as main's.
