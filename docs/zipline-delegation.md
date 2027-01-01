# Delegated Zipline tasks

## Intended workflow

Press Ctrl-Q to enter a persistent orchestrator sandbox, describe the change, then return to the previous session with Ctrl-Q. The orchestrator matches the request against an explicitly allowed repository inventory, clarifies ambiguity and submits a task. The host starts a detached, normal Zipline sandbox without switching clients. Ctrl-F opens that same interactive Pi session for inspection, revisions and manual branch updates. No review/comment monitoring, automatic rebases, CI remediation or merge automation.

## Delivery plan

1. Managed tasks: host CLI, durable private registry, unique task branches from fresh remote defaults, one worktree or a single multi-repository context, background startup, prompt as data, visible failure and recovery state. Never reuse an existing checkout as disposable. Track partial provisioning instead of guessing what is safe to remove.
2. Orchestration: persistent isolated workspace, Ctrl-Q toggle, scoped list/create/status interface, worker instructions, repository allowlist and concurrency limits. Only this sandbox may request tasks. No guest-selected host paths, commands, tmux targets, grants or arbitrary Git operations. Keep credentials and registry on the host. Treat all processes in a capable VM as having its capabilities.
3. Publishing: dedicated GitHub App installed on selected repositories only, metadata read, contents and pull requests write. Host-only signing key and short-lived tokens. Restrict each worker to its exact new branch and origin, no force pushes or deletes, fixed PR base and head. Test and report limitations before publishing. One PR per changed repository. Protect base branches and audit CI secret exposure before enabling unattended pushes. No privileged workflow access or merge operation.
4. Cleanup: a host timer checks recorded PRs independently of Pi, including after restart. Require verified merge for every published member and account for unchanged members. Stop and flag closed/unmerged PRs, identity drift, manual intervention, attached users or uncertain unpublished work for review. Revalidate ownership under locks before removing only task-owned sessions, disks, grants, context, worktrees and branches. Retry interrupted cleanup idempotently; retain minimal history. Do not infer ownership from a branch prefix, guest report or session name.

## Verification

Use disposable repositories and isolated tmux servers to test single and multi-repo creation, collisions, stale inputs, prompt quoting, failed startup and recovery. Test capability separation, malformed requests, limits and credential isolation before enabling the broker. Exercise publication and cleanup on dedicated fixtures before using real repositories; never use personal workspaces as destructive test fixtures.
