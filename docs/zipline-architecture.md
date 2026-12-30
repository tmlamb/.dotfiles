# Zipline architecture

See [the operator guide](sandbox.md) for commands, [recovery](sandbox-recovery.md) for reinstall and data loss, and [the VM qualification log](workspace-vm-plan.md) for historical measurements. The implementation lives in `bin/.local/lib/zipline/` unless otherwise noted.

## Entry points and trust boundaries

`bin/.local/scripts/zipline` resolves its Stow target and runs `cli.mts` with the managed Node 24.2+ runtime, not the project's Node. The `.mts` modules use erasable TypeScript, no compilation step or runtime TypeScript dependency. `cli.mts` handles command validation, help and listing. It replaces itself with Bash for interactive host commands or locked disk operations. This avoids a proxy process for terminal signals and binary exports.

`bridge.mts` is the private adapter for shell callers, not a second public command set. It loads only the requested domain module. TypeScript modules call each other directly. `shared/process.mts` separates bounded metadata queries from inherited terminal I/O, streaming producers and process replacement. Commands use absolute executable paths and argv, not shell interpolation. Expected cancellation is distinct from execution failure.

- **Host interaction:** `host.sh` loads trusted shell configuration and hooks. `shared/config.mts` validates settings and port bounds. `host/picker.mts` associates fzf selections with typed items and distinguishes selection, refresh and cancellation. `host/network-menu.mts` keeps the same per-boot socket across prompts. `picker.sh` handles frequent fzf callbacks without starting Node on cursor movement.
- **Membership:** `shared/workspace.mts` parses manifests and indexes contexts. `host/paths.mts` checks canonical paths, ownership, mounts and both sides of Git registrations without running project Git. `host/context.mts` stages instructions and membership from one validated snapshot. `context.sh` holds the directory lock, rejects stale selections and publishes membership last, rolling back instructions if publication fails.
- **Host Git:** `host/git.mts` manages clones, branch bases, worktrees, sync plans and cleanup eligibility. `host/git-command.mts` applies `host/git-policy.mts` and sanitizes the child environment. It calls Git directly, including for streamed VM imports. `host/check-checkout.sh` streams NUL-delimited index and attribute checks using native pipelines without starting Node. The shell rechecks live tmux use before modifying a checkout.
- **Session ownership:** `tmux.sh` creates an inert VM session and rolls back only the numeric ID it created. `host/sessions.mts` derives the scope. `host/tmux.mts` checks reuse and switches clients before closing. `host/windows.mts` installs restrictive defaults, pins the scope, starts the VM and launches windows. `sandbox-agent.sh` checks the original pin before revalidating scope for each guest pane. No failed VM path retries with a host shell.
- **VM lifetime:** `host/preflight.mts` checks the entire scope, Git sources, disk state and import readiness under lock. `vm.sh` holds the lock across prompts, profile preparation and transient service startup. `vm-owner.sh` watches the tmux server, numeric session ID, random launch nonce, scope and VM ID independently of the Node event loop. Maintenance VMs also get a visible owner. No warm pool or shared daemon.
- **Controller:** `request.mts` parses explicit `base`, `profile`, `prepare`, `recovery` or `workspace` requests. `vm.mts` coordinates the guest, shutdown and publication. Docker, workspace and Pi initialization overlap. Readiness is published only after all have succeeded and the owning session still matches.
- **Guest code:** files in `guest/` are read as data by the host controller and executed only in the VM. `profile/` contains the offline build recipe and guest launchers. Never execute an imported repository's scripts, Git configuration or disk contents on the host.

## Identity and storage

A scope describes what may be imported. The disk key describes which persistent disk owns the work. The original source identities record the host directory identities, branches and approved GitHub repositories. Current network grants are separate. A launch nonce identifies just one running instance.

The key is the SHA-256 of the original compact, sorted JSON projection with its trailing newline. A context and a selected member share one key. Membership and directory agent policy affect identity; port forwarding and network grants do not. The compatibility test compares the typed implementation to the original `jq` encoding, including legacy directory policy fields. Do not change this encoding without planning an explicit disk migration.

`storage/state.mts` classifies disk, metadata, pending publication and import files. `storage/inventory.mts` uses the same snapshot for display and batches service discovery. The list is not authority to mutate a disk: `vm-disks.sh` takes a directory lock and checks the exact systemd unit again. `storage/disks.mts` performs verified backup, restore, profile changes and reset under that lock. Retention is advisory. The reset token includes device, inode and ctime, rechecked after confirmation and again after any backup. Guest Git summaries are warnings only.

- `.importing` is disposable. A synced `.initializing` with matching metadata can be published on the next open. An unexplained pending disk is retained.
- A missing disk with retained metadata is never automatically replaced. Verified restore can archive the metadata with explicit interactive confirmation. Restore does not transfer old grants or overwrite an existing disk.
- Backups copy fixed paths and compare independently calculated source and copy checksums before publication. The manifest never chooses which host files to read. Recovery runs only on a disposable copy with networking disabled.

## Software and permissions

`runtime.json` owns the pinned Gondolin build, compatibility generation, disk sizes, base guest packages and resource limits. The base image, offline software bundle and prepared template are published separately. `bundle.mts` caches the bundle digest against its filesystem identity under the build lock. A cache miss rehashes the bundle. Installation always hashes the bundle, not the cache. `vm-software.mts` handles installation and preference refresh. Managed personal files are a snapshot, not a cumulative overlay. Removed aliases and Lua modules must not survive a refresh. Failed validation leaves the prior active configuration intact.

`vm-network.mts` proposes and commits grants. `vm-gondolin.mts` owns version-specific SDK access. Native DNS expansion must be acknowledged before a broader grant becomes usable or persistent. Revocation restricts access before the native update. If the native policy cannot be confirmed the service terminates. `vm-control.mts` handles the private per-boot control socket. `vm-ingress.mts` owns host-controlled routes and active connections. GitHub authentication, desktop bridges and the inference broker have separate, narrowly scoped implementations. All guest processes share any enabled guest capability.

## Verification and performance

```bash
bash tests/verify-sandbox.sh --portable
node tests/zipline-bench.mjs
# Installed host, real KVM and network fixtures:
bash tests/verify-sandbox.sh --host
```

Portable checks use the existing TypeScript installation under `pi/node_modules`, test key compatibility, VM request validation, session plans, storage, grant failure semantics and profile builds, and syntax-check guest scripts. The benchmark reports medians with Node startup included for inventory, context and picker discovery, guarded Git status, worktree reuse and a local fetch plus sync plan. Its disposable repository has no network remote. It creates no VMs and does not inspect real workspace disks. Small collections can be dominated by process startup, so compare multiple sizes.

To measure a real boot, use `ZIPLINE_TRACE=1 zipline DIRECTORY` on a stopped workspace. Inspect `journalctl --user -u 'zipline-vm-*.service' -n 60` for creation, Docker, workspace and Pi timings. Parallel timings overlap; do not add them together. The trace contains phase names and durations, not command input, model data or URL paths.
