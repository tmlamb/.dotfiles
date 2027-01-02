# Delegated Zipline tasks

## Intended workflow

Press Ctrl-Q to enter a persistent orchestrator sandbox, describe the change, then return to the previous session with Ctrl-Q. The orchestrator matches the request against an explicitly allowed repository inventory, clarifies ambiguity and submits a task. The host starts a detached, normal Zipline sandbox without switching clients. Ctrl-F opens that same interactive Pi session for inspection, revisions and manual branch updates. No review/comment monitoring, automatic rebases, CI remediation or merge automation.

## Using the implementation

Re-stow `bin` and `tmux` from this checkout (`stow --no-folding bin tmux`) and reload tmux with prefix r. Use an installed Zipline host with an existing workspace VM template, working Pi broker and noninteractive Git fetch. No repositories are eligible by default. Create `~/.config/zipline/delegates` on the host with one direct Zipline repository name per line, for example:

```text
probable-pitcher
```

This is authorization to import those repositories and start agents without further confirmation. Review the local repository and its Git configuration and origin first. Do not grant infrastructure repositories or repositories containing secrets. A multi-repository task shares all member capabilities. The broker enforces a maximum of three outstanding records, including failed launches; this is not an inference or spending limit. Use only a trusted, dedicated orchestrator VM: **any process in it can delegate**. Never reuse a previously untrusted directory VM as an orchestrator.

Press Ctrl-Q or run `zipline orchestrator`. Approve the first import of the empty `~/workspaces/zipline-orchestrator` directory. Pi resumes the last conversation there and uses `/run/tasks/task` for `repos`, `create` and `list`. A host-side reader accepts only these bounded requests on that VM's private Gondolin connection. The initial managed Pi pane starts the reader. If you close that pane, close and reopen the orchestrator session with Ctrl-Q. The first Ctrl-Q opens a temporary host window during launch, not a worker client. Ctrl-Q from the orchestrator returns to the last tmux session. In Lab, use the host picker instead of guest shortcuts.

Host alternatives:

```bash
zipline task repos
printf '%s\n' 'Change the primary text color to #123456' | zipline task create probable-pitcher
# Related repositories: one shared branch, one context, one Pi
zipline task create client server < request.txt
zipline task list
zipline task check                  # status only
zipline task cleanup                # same checks and removal as the timer
zipline task cleanup TASK_ID        # after reviewing a previously visited worker
zipline task retire TASK_ID         # forget an active slot, not a deletion command
```

`create` waits for detached VM startup, not implementation. Each worker starts on `agent/<id>` from remote HEAD, not local unpublished work. No fetch fallback. Use Ctrl-F to inspect the interactive Pi pane and its usual unread indicator. After a VM restart, resume the previous Pi conversation manually. `list` is a registry, not a liveness or completion probe. Check `~/.local/state/zipline/tasks/<id>.json` for paths, session ID and disk key, and `broker.log` there for launch errors. Prompts are staged privately until the worker reads them and may be visible in process arguments and Pi history. Do not include secrets. Failed or interrupted provisioning may leave worktrees or a disk; inspect before retrying.

### Optional autonomous publishing

Without App configuration, ordinary GitHub grants remain off by default. Grant manually with Ctrl-E and ask Pi to push, then create the PR yourself. For unattended publishing:

1. Create a dedicated GitHub App without webhooks. Give it repository metadata read, contents write and pull requests write only. Install it only on reviewed repositories. Do not grant workflow permissions or ruleset bypasses. **Enforce no force pushes on `agent/**` and protect default branches on GitHub**: smart HTTP checks the exact ref and rejects deletes but cannot prove ancestry. Audit same-repo CI secrets, deployment triggers and self-hosted runners before proceeding.
2. Store its private key outside this checkout in `~/.config/zipline/task-app.pem`, owned by you, mode 0600. Store numeric App and installation IDs (not the client ID) in `~/.config/zipline/task-app.json`:

```json
{"appId":123456,"installations":{"owner/probable-pitcher":987654}}
```

3. Start a **new** task. Only fresh managed imports with all origins explicitly mapped get session Git grants and the `task-pr OWNER/REPO 'Title'` helper (description on stdin). The host injects installation credentials only for approved Git routes and the fixed PR API request. The App can push arbitrary content to that branch. Ctrl-E revokes the session grant. On later restarts there is no automatic re-grant; standard manual GitHub grants use your host login. Avoid persistent personal grants for these VMs.
4. `zipline task check` refreshes the status of PRs created via the helper without removing anything. A missed API response or manually opened PR can leave missing records. Check timestamps; failed lookups retain previous observations. No review or CI monitoring.

### Automatic cleanup after merge

Opt in with `systemctl --user daemon-reload` and `systemctl --user enable --now zipline-task-check.timer`. **The timer runs `zipline task cleanup` every five minutes, including deletion.** Disable with `systemctl --user disable --now zipline-task-check.timer`. Cleanup is host-only and limited to currently allowlisted managed tasks with ownership metadata from their first import. Never store unrelated data in a disposable task VM. Its Pi history, tools and files outside the workspace disappear with the disk.

- At least one helper PR must exist. Verify every recorded PR is merged, with the expected repository, head and base. A guest HEAD must be the merged PR head or an ancestor. Members without PRs must still be at the imported commit with no remote task branch.
- Check the original tmux owner, idle panes, Neovim buffers, source identities, host worktrees and guest state. Attached or previously visited workers, dirty or ignored files, stashes, unexpected refs and uncertain checks block unattended cleanup. After verifying a previously visited session, detach and run `zipline task cleanup TASK_ID` on the host. This does not override active clients, identity mismatches or unpublished changes.
- Under the VM and context locks, stop only the verified session. Boot a clean network-isolated inspection VM with a disposable copy of the stopped disk as a secondary drive. Recheck each repository independently before deleting anything persistent. A failed audit can leave the worker stopped but its disk intact.
- Delete remote task refs using an exact merged-head lease, remove clean host worktrees and their original local refs, remove the generated context, reset the disk and revoke grants. Retain a small retired record and free the slot. Cleanup across GitHub and local resources is not atomic. Missing remote refs are safe to retry; inspect interrupted local removal manually rather than deleting by name.

Use `zipline task list` and `journalctl --user -u zipline-task-check.service` for blocked tasks. Preserve unpublished work before manual cleanup. `retire` only frees a slot; it does not stop a VM, revoke access or remove checkouts.

## Delivery plan

1. Managed tasks: host CLI, durable private registry, unique task branches from fresh remote defaults, one worktree or a single multi-repository context, background startup, prompt as data, visible failure and recovery state. Never reuse an existing checkout as disposable. Track partial provisioning instead of guessing what is safe to remove.
2. Orchestration: persistent isolated workspace, Ctrl-Q toggle, scoped list/create/status interface, worker instructions, repository allowlist and concurrency limits. Only this sandbox may request tasks. No guest-selected host paths, commands, tmux targets, grants or arbitrary Git operations. Keep credentials and registry on the host. Treat all processes in a capable VM as having its capabilities.
3. Publishing: dedicated GitHub App installed on selected repositories only, metadata read, contents and pull requests write. Host-only signing key and short-lived tokens. Restrict each worker to its exact new branch and origin, no force pushes or deletes, fixed PR base and head. Test and report limitations before publishing. One PR per changed repository. Protect base branches and audit CI secret exposure before enabling unattended pushes. No privileged workflow access or merge operation.
4. Cleanup: a host timer checks recorded PRs independently of Pi, including after restart. Require verified merge for every published member and account for unchanged members. Stop and flag closed/unmerged PRs, identity drift, manual intervention, attached users or uncertain unpublished work for review. Revalidate ownership under locks before removing only task-owned sessions, disks, grants, context, worktrees and branches. Retry interrupted cleanup idempotently; retain minimal history. Do not infer ownership from a branch prefix, guest report or session name.

## Verification

Use disposable repositories and isolated tmux servers to test single and multi-repo creation, collisions, stale inputs, prompt quoting, failed startup and recovery. Test capability separation, malformed requests, limits and credential isolation before enabling the broker. Exercise publication and cleanup on dedicated fixtures before using real repositories; never use personal workspaces as destructive test fixtures.
