# Developing Zipline and dotfiles inside the sandbox

**Goal:** do everyday editing and testing in a workspace VM, then review and test the result on the host without replacing the working Zipline installation. A broken development version must not strand the user or damage the VM containing the work.

**Status:** proposed. Section 1 uses [existing VM features](sandbox.md#one-vm-per-workspace). `zl vm-diff`, `zl vm-promote` and `zl-dev` are proposed interfaces, not installed commands. This plan complements the [workspace VM plan](workspace-vm-plan.md).

## 1. Start now: use a feature branch, not the installed checkout

Keep three environments separate:

| Environment | Role |
| --- | --- |
| `~/.dotfiles` | Stable, Stow-linked installation. Update only after review and integration testing. |
| Separate host development worktree | Review changes and run host integration tests. Never Stow it into the real home. |
| Persistent Zipline workspace VM | Edit, run Pi, test and commit. Its disk is independent of both host checkouts. |

- [ ] Audit committed files and reachable history for secrets before importing the repository. Use a clean, registered Zipline worktree on a dedicated branch such as `zipline-dev`. Do not repurpose the live Stow checkout.
- [ ] Launch that worktree in Sandbox mode. Edit and commit inside the guest. Verify which scripts and configuration files tests actually load: the managed guest profile comes from the host, not the guest's edited dotfiles checkout.
- [ ] For transfer today, enable the repository's GitHub grant with Ctrl-E and push the feature branch. The permitted push destination follows the registered host branch at launch, not a later guest branch switch. Keep `main` protected and review what branch pushes can trigger in CI.
- [ ] On the host, fetch and inspect the proposed commit before running it. Fast-forward the separate development worktree to the reviewed commit. **No merge to `main` is needed to test.** Check for hardcoded installed paths before assuming a checkout-local invocation tests the new code.
- [ ] Repeat on the feature branch. Merge only after the appropriate tests pass, then update the stable checkout deliberately. Keep a known-good revision and a host terminal available for rollback.

Reopening a VM does not reimport host changes. `zipline sync` acts on host checkouts only. Bring upstream changes into the guest with Git. Keep the workspace registered and back up guest-only work before deleting or rebuilding its disk.

## 2. Make the fast test loop work inside the VM

- [ ] Inventory existing checks, starting with `tests/verify-sandbox.sh`, `tests/workspace-sandbox.sh` and `tests/zipline-vm.sh`. Document dependencies and give each tier a single entry point. Report missing prerequisites explicitly rather than counting skipped checks as passes.
- [ ] Extract real fzf and tmux interaction tests from suites that require a provisioned host. Run them against the checkout with a temporary home, a private tmux socket, fixture repositories and simulated VM operations. Include the required tools in the development profile or a reproducible test setup.
- [ ] Test shell and editor configuration from the checkout with isolated startup files. Verify the loaded paths so the installed profile cannot accidentally make a test pass.

| Tier | What it should prove |
| --- | --- |
| Portable, inside the Alpine guest | ShellCheck, script and policy logic, Git worktrees and contexts, picker keybindings, nested prompts, session switching and cancellation. No host sockets, credentials or KVM required. |
| Host integration, after review | Arch tools, Stow layout in a temporary home, actual tmux configuration, systemd user services, desktop shortcuts and host-specific paths. |
| VM integration, from the host | Real boot and shutdown, owner loss, disk persistence, network enforcement, isolation, backup, recovery and deletion using disposable workspaces. |

**First acceptance test:** reproduce the Shift-Tab isolation toggle through Ctrl-G and nested Ctrl-N, preserve Tab repository selections, and verify Ctrl-Alt-X returns a real tmux client to its previous session with a simulated deletion. Separately verify the same return path after real VM deletion on the host.

## 3. Replace the GitHub round trip with reviewed local promotion

**Highest-priority new capability.** Transfer a proposed change, not a writable mount or a guest repository. Start with one repository and committed changes. Leave publication, signing and merging to the host.

- [ ] `zl vm-diff NAME`: identify the VM and repository, show the trusted host-recorded base and destination, capture a bounded candidate change set, and display a host-computed diff. Clearly identify any excluded uncommitted or untracked work. Treat guest claims about history and cleanliness as untrusted.
- [ ] `zl vm-promote NAME`: stage the candidate in private host storage and require explicit approval of the exact reviewed bytes, base and destination. Never refetch mutable guest content after approval. If there is no matching review, show a fresh diff first.
- [ ] Initially support regular text files only. Reject unsafe paths, Git metadata, symlink traversal, special files, unsupported changes and oversized input. Show deletions and sensitive changes such as startup scripts and CI configuration explicitly. Render untrusted names and content safely.
- [ ] Use a clean, separate development worktree. Refuse the installed checkout, dirty or diverged destinations and stale reviews. Recheck the destination before applying. Do not run guest hooks, filters, installers or tests as part of transfer. Leave the result uncommitted for host inspection.
- [ ] Define repeat promotion: record the last accepted snapshot on the host, show only subsequent changes, and stop for reconciliation if either side diverges. Never silently overwrite host edits or push host changes back into the guest.
- [ ] Test cancellation, interrupted transfer, concurrent edits, malicious paths, stale candidates and repeat promotion. A failed operation must leave the destination unchanged or provide a verified rollback.

**Done when:** two successive changes can be reviewed and transferred offline without granting GitHub access, touching `~/.dotfiles`, trusting guest `.git` data or executing guest code. `vm-export` remains a recovery tool, not a synchronization protocol.

## 4. Run a separate development instance on the host

- [ ] Add a clearly labeled `zl-dev` launcher for a **reviewed** checkout. Audit all installed-path references, including child processes, tmux bindings, VM helpers, profile builders and service entry points. Show the active source path and revision.
- [ ] Give it a private tmux server, temporary home and configuration, separate state, runtime sockets, caches, disk inventory, backups and systemd unit names. Use disposable repositories and no production credentials or grants by default.
- [ ] Make every destructive operation verify development ownership. Never fall back to production paths, sockets or sessions when a development resource is missing. Provide scoped cleanup and preserve diagnostics on failure.
- [ ] Run development and stable instances concurrently. Exercise failed startup, Ctrl-X, Ctrl-Alt-X, client fallback and recovery. Verify the stable client, owner sessions, disks, configuration and source checkout remain unchanged.

**Boundary:** a separate tmux server and state directories prevent accidental interference, not malicious host code execution. Review first. Run untrusted changes only in a disposable environment. Never grant the development guest the host tmux socket, systemd manager, Docker socket, SSH agent or arbitrary host command execution.

## 5. Arch development workstation

- [x] [Zipline Lab](zipline-lab.md) runs an independent headless Arch installation with Stow, guest sudo, systemd and brokered Pi inference. `zl lab` opens Pi directly. `zl lab test` uses a disposable clone and a fake provider.
- [x] Verify nested KVM, Gondolin and a real agent-off Zipline workspace without requiring nested virtualization for ordinary workspaces.
- [ ] Keep real-host checks for desktop, hardware, external networking and isolation behavior the offline Lab cannot reproduce. The Lab optionally publishes dotfiles and Ansible through an attachment-only GitHub App bridge. Review and merge on GitHub; pull manually on the host.

**Target workflow:** edit and test in Sandbox, review a local diff, promote to an isolated host worktree, run the relevant integration tier, then merge and deploy intentionally. Keep the feature-branch workflow available as a fallback throughout.
