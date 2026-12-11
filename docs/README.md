# Documentation

## Guides

- [getting-started.md](./getting-started.md) — installing the herdr plugin, handing off your first job, menu actions, settings and configuration.
- [operating.md](./operating.md) — running the orchestrator: `bin/dev` and `bin/service`, preparing a repository, git and worktree-cleanup rules, GitHub access, workspace layouts and env vars, MCP endpoints, the sandbox.
- [../CONTRIBUTING.md](../CONTRIBUTING.md) and [../AGENTS.md](../AGENTS.md) — changing the orchestrator itself.

## Design records

These were written while a feature was being designed and built. They explain *why* things are the way they are, including live experiments against herdr and alternatives that were rejected. They are kept for that reasoning, not as current reference: class names, file paths and "open" items in them may have moved on since. Where one disagrees with the guides above or with AGENTS.md, the guides and the code win.

- [process-backend.md](./process-backend.md) — running a job's session without herdr: what herdr does for Paneyard, what replaces each part, and what is not offered (implemented).
- [workspace-layouts.md](./workspace-layouts.md) — per-workspace herdr tab and pane layouts (implemented).
- [demo-recording-plan.md](./demo-recording-plan.md) — plan for a reproducible, recorded demo (Docker, real herdr, live Claude Code, ffmpeg) for the launch README and a conference talk (partly built: `demo/`).

## Images

Screenshots for the README belong in `images/`. `images/demo.gif` is made by `demo/bin/record rehearse` (or `take`); see [demo-recording-plan.md](./demo-recording-plan.md).
