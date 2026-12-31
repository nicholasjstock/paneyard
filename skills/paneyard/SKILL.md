---
name: paneyard
description: Hand work off to Paneyard, a job queue that runs each task as its own coding-agent session in a separate git worktree. Use when the user asks to queue, hand off, delegate, parallelise or split work into jobs, to check on queued jobs, or to start a new project (or set one up) and queue work in it, and Paneyard's MCP tools (queue_run, list_runs, get_run, list_workspaces, create_workspace) are available.
---

# Queueing work with Paneyard

Each job gets its own worktree, branch and agent session, and starts when a slot frees. It shares none of your context.

## Queue it in the right place

1. `list_workspaces`, and pick the one whose `repositoryPath` is this repository (its main checkout, if you are in a linked worktree). If none is, `register_workspace` with the repository's path, follow any fix it returns, and try again. If the user asks for a new project, or one that is only local or only on GitHub, `create_workspace` with its name or path (and `owner`, if they say) does whatever is missing and registers it; if it says no projects directory is set, ask the user where projects go and save it with `update_settings`. Queue into it without `baseBranch`.

   `create_workspace` is not a job: it returns in seconds with the workspace ready. Never queue a job to create a project. Call `create_workspace` first, then queue the jobs into the new workspace. If the work comes in stages (for example, scaffold the app, then build the feature), queue both there and give the later one `after: [the earlier runId]`, so it starts from the merged scaffold.
2. Pass `baseBranch` as the branch you have checked out (`git branch --show-current`) unless the user names another. The job starts from it and merges back into it.
3. Pass `driver` (the agent CLI you are: `claude` or `codex`) and `model` (the model you are running on, if you know it) unless the user wants different ones.

## The job sees only committed work

The job branches from the base branch's last commit. Uncommitted changes in the checkout, whether staged or unstaged, are not in it. Run `git status` before you queue. If there are changes the job needs, explain which required changes will be missing from its starting state.

## Write a self-contained brief

The job's agent knows only what the task says. Include:

- **Goal**: what should be true when it is finished, and why.
- **Constraints**: what must not change, conventions to follow, and anything already decided.
- **Where**: the files, modules or commands that matter.
- **Done when**: how to tell it worked, and the exact test command to run.

## Split work well

- Put changes that edit the same code in one job. Parallel jobs on the same files mean merge conflicts.
- If job B builds on job A's result, queue B with `after: [A's runId]`. B waits, holding no slot, until A's commits are merged into the shared base branch, and then branches from that. Don't ask the user to remember to merge in order. Use `after` only for real order dependencies, never to serialise jobs that just touch the same files.
- If a dependency fails or is stopped, the dependent job waits as `blocked` and says why. The user can reopen the dependency, or release the job.
- When parallel jobs touch shared files (lockfiles, routes, schema, changelogs), say that merging them will probably conflict.

## Check, don't guess

A job you queue from inside a run has the ordinary tools; you cannot give it a smaller set or choose its extra MCP servers (`sessionTools`, `extraMcpServers` are the operator's, over `/mcp/admin`). A job queued with `sessionTools: "report"` has no queue_run, list_runs, get_run, list_workspaces or send_session_message in its own session.

Use `list_runs` (what's queued or running now) and `get_run` (one job's state, why it is waiting, and its reports) to answer questions about progress. A job's reports are in `get_run`'s checkpoints, not in its terminal. Tell the user the runId of each job you queue.
