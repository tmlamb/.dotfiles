# Repository sandbox for Pi and Zipline

**Current scope:** Phases 1–2D are implemented. `ZIPLINE_SANDBOX=true` isolates the agent pane, manual Zsh `pi` launches and their descendants, **not** the editor or shell. See the [usage guide](sandbox.md) for current commands. Phases 3–5 are planned; Phase 5 extends protection to project code launched outside Pi.

**Verification:** `bash tests/verify-sandbox.sh` passed on this host. Phase 2C below lists the remaining manual checks. Automated coverage uses disposable repositories, private tmux servers and a fake inference provider.

The Phase 1 checklist records the original specification, not test results. Later phases supersede its standalone-only restriction, login flow and assumptions about profile sharing.

## Phase 1 — One writable checkout, no general access to home

**Boundary:** Run Pi itself, its extensions, shell commands and descendants inside Bubblewrap. Give them one explicitly selected checkout, project-specific state, a small system runtime and temporary storage. No host home, sibling checkouts, agent sockets or ambient credentials. The host kernel, terminal, launcher, runtime and selected system files are trusted.

**Not covered:** network isolation in online mode, protection of credentials given to Pi, hiding secrets already in the checkout, preventing malicious edits, or resource exhaustion. A writable checkout includes `.git`, ignored files and any `.env` files. Changes are live; exiting does not roll them back. Never use the live Stow dotfiles checkout as the first test: edits there can change host startup files and the launcher itself.

### 1. Add the launcher and define its interface

- [ ] Add `bin/.local/scripts/sandbox` (executable Bash, matching the existing `bin` Stow package), `tests/sandbox.sh` (outside the Stow package), and `docs/sandbox.md` for usage and troubleshooting. Link the usage guide from `README.md`. No Pi extension, daemon or config language.
- [ ] Use `sandbox [--repo DIR] [--network none|host] [--] COMMAND [ARG...]`. Require a command. Default to `--network none`; require explicit `host` for general network access. Phase 2 adds `--broker` for inference without general networking. Support `--help`. Stop parsing at the command, preserving every subsequent argument literally.

```sh
sandbox bash                         # inspect the isolated environment
sandbox npm test                     # offline; project scripts still run
sandbox --broker pi                  # inference via host broker, no general network
sandbox --repo ~/src/foo --broker pi --continue
```

- [ ] Without `--repo`, find the nearest checkout by walking physical parent directories from the current directory. Preserve the original working directory inside it. With `--repo`, require the checkout root and start there. Print the resolved writable path and network mode to stderr before launch. Do not change the ordinary `pi` command.
- [ ] Use `/usr/bin/bash -p` as the interpreter, `set -euo pipefail`, `umask 077`, trusted host `PATH=/usr/bin`, Bash arrays and `exec /usr/bin/bwrap ... -- "$@"`. No `eval`, command strings, sourcing project files or host-side execution of project tooling. Return nonzero on unknown options, missing requirements or isolation failure. Never retry outside the sandbox.

### 2. Validate the grant before mounting anything

- [ ] Resolve paths physically with `realpath -e`; reject control characters, missing paths, `/`, `$HOME`, home ancestors, system roots, anything outside the user's home for v1, and overlap in either direction with sandbox state or runtime sources. Require a user-owned checkout with a real `.git` directory, not a symlink or gitfile. Reject bare repos, linked worktrees and external Git metadata rather than silently granting a parent checkout. Do not run Git against an untrusted checkout on the host. Check `git rev-parse --show-toplevel` inside the sandbox during verification.
- [ ] Reject nested host mounts under the checkout and persistent state using the host mount table (including bind mounts; handle escaped paths). Flag sockets, hard-linked files and secrets in the usage guide: a bind mount exposes entries already present, not just tracked content. Do not follow project symlinks to add mounts. Assume no hostile host process racing setup.
- [ ] Require non-root execution, working unprivileged user namespaces and Bubblewrap with `--disable-userns`. Use an actual minimal namespace launch as the installation check, not just a version check. This machine has Bubblewrap 0.13.1 and passed a basic namespace smoke test.

### 3. Provision private per-checkout state

- [ ] Key state by the full SHA-256 of the canonical checkout path (no trailing newline). Use `~/.local/state/sandbox/projects/<key>/` with `home/`, `agent/` and `cache/` below it. Create private directories mode `0700`; reject symlinked, foreign-owned or group/world-writable state paths. Keep the parent and other project keys out of the sandbox. Record the path in a host-only marker for manual cleanup.
- [ ] Mount those three directories separately at `/home/agent`, `/var/lib/pi-agent` and `/var/cache/agent`. Set `HOME`, `PI_CODING_AGENT_DIR` and `XDG_CACHE_HOME` accordingly. Keep `XDG_CONFIG_HOME`, `XDG_DATA_HOME` and `XDG_STATE_HOME` under the synthetic home. Keep the checkout at its **original absolute path**, creating empty parents only. Reject destination collisions, including a host home named `/home/agent`.
- [ ] Treat all three writable directories as untrusted. Never source them on the host or bind runtime files into paths controlled by them. Document persistence: moving a checkout yields fresh state; reusing its path reuses credentials and sessions. Before replacing a checkout, stop all sessions and archive or remove its state. Do not add an automatic deletion command in v1.

### 4. Assemble the filesystem and process boundary

- [ ] Build from Bubblewrap's empty root. Use `--unshare-all`, `--disable-userns`, `--cap-drop ALL`, `--die-with-parent`, `--new-session`, `--clearenv`. Add `--share-net` **only** for explicit host mode. Use a fresh `/proc`, minimal `--dev /dev`, private tmpfs for `/tmp` and `/run`, and a private mode `0700` runtime directory under `/run`. No host `/proc`, `/sys`, `/dev`, `/run`, `/tmp`, `/var` or `/home` mounts. Remount the synthetic root read-only after setup; leave only intended writable mounts and virtual filesystems.
- [ ] Bind `/usr` read-only as the trusted system toolchain, masking `/usr/local` with an empty read-only mount. Audit `/usr` for private installations or nested mounts before adopting this policy. Reproduce this host's `/bin → usr/bin`, `/sbin → usr/bin`, `/lib → usr/lib`, `/lib64 → usr/lib` symlinks. Fail clearly on unsupported layouts. Never bind `/` even read-only.
- [ ] Generate minimal `/etc/passwd` and `/etc/group` for the actual sandbox UID/GID with home `/home/agent` and shell `/bin/bash`; use synthetic `hosts` and `nsswitch.conf`. Supply these as read-only data, not writable host files. In host mode supply resolver configuration and the resolved CA bundle read-only at standard paths, recreating required aliases. On this machine `/etc/ssl/cert.pem` and `/etc/ssl/certs/ca-certificates.crt` are symlinks; verify the targets inside the sandbox. No blanket `/etc` mount.
- [ ] Bind the checkout read-write and the three state directories as above. Set `--chdir` explicitly. Pass only standard I/O and any setup descriptors consumed by Bubblewrap; verify no extra host descriptors survive. No SSH/GPG agents, desktop bus, display sockets, container sockets, host Git configuration or credential helpers.
- [ ] Set a fixed `PATH=/opt/pi/bin:/opt/node/bin:/usr/bin`, `USER=agent`, `LOGNAME=agent`, `SHELL=/bin/bash`, `LANG=C.UTF-8`, `TMPDIR=/tmp`, `XDG_RUNTIME_DIR`, and the state variables above. Pass validated `TERM` and `COLORTERM` if present. Do not inherit `NODE_OPTIONS`, `BASH_ENV`, `GIT_*`, proxies, API keys or host `PATH`. Verify terminal rendering, resize, Ctrl-C and exit behaviour with `--new-session`; do not silently drop isolation flags to fix TUI issues.

### 5. Mount only the required Pi and Node runtimes

- [ ] For this managed installation, read `~/.pi/agent/install/current-version` on the host, validate it as a single safe version component, and require the resolved release to be within `install/releases/`. Bind only that release read-only at `/opt/pi/release`. Create `/opt/pi/bin/pi` pointing to `/opt/pi/release/node_modules/.bin/pi`. Verify its target is contained in the mounted release. This bypasses the host wrapper, which otherwise expects the entire managed layout.
- [ ] Bind `~/.local/bin/node` read-only at `/opt/node/bin/node`, and `~/.local/lib/node_modules/npm` read-only at `/opt/node/lib/node_modules/npm`. Recreate the relative `npm` and `npx` links in `/opt/node/bin`. Do not mount all of `~/.local` or any global user package directory. Use system Bash, Git and ripgrep. Add other toolchains only when a concrete project requires them.
- [ ] Set `PI_OFFLINE=1` to suppress startup update/catalog requests, **not** as a security control. Perform Pi updates on the host between sessions. Verify `pi --version`, model availability, and that sessions, trust decisions, settings and auth land in the private agent directory. Phase 2B describes which host resources Pi now inherits. Review project-local extensions before trusting them.
- [ ] Verify inference via `sandbox --broker pi` after `/login` in **host Pi only**. Never mount personal `auth.json`. Any legacy credentials saved inside the sandbox remain readable by processes sharing that state, even offline. Explicit host networking permits localhost, LAN access and outbound uploads.

### 6. Verify the boundary before using a real project

- [ ] Run `bash -n` and ShellCheck if available. Build integration tests with two disposable repositories, a sibling sentinel, a fake host secret, spaces in paths and a symlink from repo A to the sentinel. Never use real secrets as probes. Clean up only test-owned paths.
- [ ] **Positive:** verify working directory and argument quoting, `git status`, editing and deleting a fixture, `node`, `npm`, `npx`, `rg`, `pi --version`, offline `npm test` on a dependency-free fixture, persistent project state and expected subprocess exit codes.
- [ ] **Negative:** direct paths, `..`, symlink traversal and `/proc/1/root` must not expose the sentinel, repo B, host home, Pi auth or host temporary files. Assert host environment canaries, arbitrary inherited file descriptors, sockets and host processes are absent. Verify system and runtime mounts reject writes using safe fixtures or mount flags, never by modifying host binaries. Confirm `/tmp` resets on restart and project B cannot see A's private home, cache or agent marker.
- [ ] **Policy failures:** invalid roots, linked worktrees, symlinked state, nested mounts, missing runtime, unknown flags and failed namespace setup must abort before the requested command runs. Use a controlled local listener to show that default mode cannot connect and explicit host mode can. Test DNS/TLS separately in host mode without transmitting secrets.
- [ ] **Manual Pi smoke test:** start in a disposable repo, run a shell command and a built-in file read against the same sentinel, edit a tracked file, inspect the host diff, resume the session, then verify a second repo has no session history from the first. Check interactive exit, interruption and orphan cleanup. Record failures or skipped checks; do not claim coverage for untested cases.

**Phase 1 exit criterion:** the automated suite passes, interactive Pi works via the broker, the user can explain exactly which paths and network access were granted, and no test needs personal files or changes to normal Pi usage. Rollback is to stop using the launcher, revoke any legacy sandbox credentials and remove only the reviewed per-project state. Review checkout edits separately.

## Phase 1B — Zipline integration

Status: implemented, opt-in. `bash tests/zipline-sandbox.sh` passed with disposable worktrees and a private tmux server, including context selection, ambiguous membership, read-only Git, invalid grant rejection and pane restart. The tmux checks substitute Bash for Pi; authenticated Pi remains a manual check. This phase supersedes the original standalone-only restriction above.

- Make Zipline the scope selector. Keep `ZIPLINE_AGENT=pi` as the executable/window name. Default `ZIPLINE_SANDBOX=false`; when enabled default `ZIPLINE_SANDBOX_NETWORK=none` and require explicit `host` for unrestricted networking. In agent-only mode replace just the agent pane. Use direct argument vectors and leave failed launches visible without falling back to host Pi.
- Support Zipline's direct-child linked worktrees. Validate the gitfile, common directory and reverse registration without invoking host Git in the sandbox launcher. Expose the selected worktree read-write, its gitfile and administrative data read-only, plus shared objects and refs for history. Do not expose sibling checkouts, their indexes, shared hooks or remote config. Stage and commit in the host shell.
- For one matching context or an explicitly selected context, validate the host-managed manifest and each repository/worktree pair under `ZIPLINE_WORKSPACES`. Pass explicit grants to the launcher, mount only the two context files read-only and start there. With zero or multiple matches, use just the selected worktree. Reject invalid or empty grants.
- Key context state by path and membership; reuse it across entry points, not across changes in access. Do not copy personal logins or expose the tmux socket. See Phases 2 and 2B for inference, profile sharing and unread notifications.
- Exercise real bare repositories, read-only Git operations, context isolation, invalid metadata, configuration and agent startup in a private tmux server. Document how to opt in and restart existing sessions. Do not enable automatically.

## Phase 2 — Local model broker

Status: local broker implemented. Replaces the original per-scope login and need for host networking. Host `ModelRuntime` handles chat inference; client extension and tools run inside Bubblewrap. HTTP over one user-only Unix socket, activated by systemd. No TCP listener, remote transport, protocol negotiation or per-client policy. Remote access is a design consideration only.

- Verified local catalog discovery with the host's Codex account. Exercise fake-provider streaming, tool results, request filtering, failure sanitization and cancellation with `node --test tests/pi-broker.mjs`. Live OAuth refresh and real provider inference remain manual checks.
- Treat the socket as a grant to use all available host chat models and send data to their providers. It is not a general URL proxy. Spending controls and per-session revocation are not implemented.
- Future: make dependency downloads a separate opt-in grant. Retain explicit host networking only as a documented escape hatch. Verify direct outbound and localhost access fail, credentials are absent and grants expire on exit.

## Phase 2B — Host Pi preferences and Zipline notifications

Status: implemented. Configure Pi on the host, then restart the agent pane. Existing scopes pick up changes on launch; `/reload` alone cannot add mounts.

- Merge allowlisted display and interaction preferences (including `tuiMode`, theme and thinking visibility) **inside** Bubblewrap. Host preferences win on each launch. Keep model selection, trust, credentials, sessions and writable runtime state separate. Never mount the whole host agent directory.
- Mount global instructions, keybindings, extensions, themes, prompts, skills (including `~/.agents/skills`) and installed npm Pi packages read-only. Resolve matching Stow links without exposing the dotfiles tree. Git packages and arbitrary local resource paths aren't imported. Shared files are readable by project code; keep secrets out of them. Extensions run inside the sandbox.
- Show `🔒 Sandbox · Network: none|host` in the broker extension's footer. The network label describes direct network access, not whether inference is available.
- Restore Zipline's **●** for unseen responses and interactive prompts. A private FIFO accepts only mark/clear signals. The host owns the tmux target and focus hook; the sandbox can affect its own indicator but cannot send tmux commands. Clear on focus, prompt dismissal or exit. Leave ordinary host Pi behavior unchanged.
- Verified regular TUI startup, global instructions, skills and the `mentor`, `plan-mode` and `zipline.ts` extensions. The broker suite uses a fake provider and private tmux server to check completion and focus clearing. Phase 2C extends this to prompt dismissal, cancellation, simultaneous panes and crash recovery.

## Phase 2C - Verification and hardening

Status: automated suite implemented and passing. Run `bash tests/verify-sandbox.sh` from the repository root. It stops on the first failure. No live provider or external network access is needed.

- [x] Bash syntax checks, ShellCheck across the launcher, Zipline modules and shell tests, and TypeScript validation for Pi extensions.
- [x] `tests/sandbox.sh`: isolate nested mounts, a missing runtime and namespace denial in an outer Bubblewrap environment. Require the expected rejection and verify the command never ran. Check a background descendant releases its lock on exit, and test network policy against loopback.
- [x] `tests/zipline-sandbox.sh`: verify interactive shell resize, Ctrl-C, normal exit, restart and release of a process lock after pane closure. Keep `--new-session`; give interactive Bash a private PTY instead of relying on the host's foreground process group.
- [x] `tests/pi-broker.mjs`: verify Pi receives terminal resize events, interrupted requests don't mark the pane, prompts mark and clear, simultaneous panes stay independent, and a crash cleans up the unread flag and FIFO before restart. Check credential isolation, overlapping requests, cancellation and a dropped broker connection with a fake provider.

### Manual acceptance checklist

Use disposable checkouts with no secrets. Only the first two checks require a real model account; a live turn may incur charges.

- [ ] Start `sandbox --broker pi` with the host logged in. Confirm a short turn succeeds in `Network: none` mode without a sandbox login.
- [ ] After normal OAuth expiry, confirm a new turn succeeds without signing in again. Do not edit or print token files to force expiry.
- [ ] Run `sandbox curl -qIsS --max-time 10 https://example.com/` and confirm it cannot connect. Repeat with `sandbox --network host curl -qIsS --max-time 10 https://example.com/` and confirm DNS and TLS succeed. Host mode permits LAN and localhost access too.
- [ ] Resume a disposable session with `sandbox --broker pi --continue`; verify the conversation persists only in its scope.
- [ ] In actual Zipline, resize and switch windows during output, check for rendering corruption, and confirm the picker dot appears for an unseen response or prompt and clears on focus.

## Phase 2D - Context-aware manual Pi launches

Status: implemented for new Zipline worktree and context sessions using the Zsh integration. The shell itself remains on the host.

- [x] Pin selected worktree, context membership and network policy in a session-local tmux option. Revalidate the same grants for manual `pi` launches and automatic agent respawns. Reject changed membership or an out-of-scope physical working directory.
- [x] Preserve working directory and literal Pi arguments. Share scope state, broker, preferences and per-pane notifications. Include context instructions from member directories. Leave ordinary host launches alone.
- [x] Check context selection, sibling and symlink rejection, host passthrough and named session creation/resumption with a fake broker in `tests/verify-sandbox.sh`.

## Phase 3 — Browser and emulator capabilities

- Add explicit, session-scoped `--allow browser` and `--allow android` grants. Start services outside the coding sandbox and expose only their dedicated endpoints. Use CLI or MCP adapters as clients, not security boundaries.
- Browser: isolated process or container, disposable profile, no personal cookies or host file access, restricted network and explicit upload/download paths. Android: dedicated disposable emulator and ADB server, no physical devices or general host ADB access. Consider a remote simulator behind the same grant model for iOS.
- Verify revocation, cross-project separation and cleanup after crashes. Do not expose desktop sockets, `/dev/kvm` or an unrestricted host automation service to Pi.

## Phase 4 — Stronger isolation for untrusted work

- Add a disposable checkout mode with host-side diff review and explicit application of selected changes. Avoid shared Git metadata, hard links and host hooks. Review ignored files and executable changes separately.
- Add systemd user scopes for CPU, memory and process limits; evaluate seccomp against actual toolchains. Address storage quotas and terminal exposure separately.
- For hostile builds or kernel-level threats, evaluate a VM backend behind the same launcher and grants. Reuse the boundary tests and measure startup cost, compatibility and cleanup before changing defaults.

## Phase 5 — Opt-in workspace-wide sandboxing

**Goal:** contain project code regardless of whether Pi, the developer or the editor launches it. Today a dependency's `postinstall` runs inside Bubblewrap if Pi invokes npm, but runs directly on the host if invoked from Zipline's ordinary shell. Editor plugins, formatters and language servers can execute project code without an explicit shell command.

### Rollout and grants

- [ ] Preserve `ZIPLINE_SANDBOX=false` (default) and `true` (agent only). Proposed names: `agent` as an alias for `true`, `workspace` for all development panes. Validate mode selection and show the active scope and network policy. Apply changes to newly launched panes; never silently fall back to a host process.
- [ ] Start with the interactive shell and its descendants: package managers, lifecycle scripts, builds, tests and development servers. Keep `sandbox npm test` and `sandbox npm install --offline` available for individual commands. Don't advertise workspace protection until the editor is also covered.
- [ ] Run Neovim and its children inside the boundary, including LSP servers, formatters, linters, plugins and test runners. Cover both worktree and multi-repository context layouts. Ensure new windows, splits and restarted panes follow the policy or are clearly identified as host processes.
- [ ] Reuse validated checkout/context grants and read-only Git metadata. Share working files intentionally, but keep writable shell/editor state and caches separate from Pi's private state. Import only reviewed shell and editor configuration read-only; don't source sandbox-written files on the host.
- [ ] Keep Zipline orchestration, tmux control and Git writes/signing on the host. Design an explicit host workflow for staging, commits and sync; review project-controlled hooks, filters and configuration before invoking host tools. Don't mount SSH/GPG agents, Docker, tmux or host editor RPC sockets.
- [ ] Grant the model broker and unread pipe only to Pi's pane, never to shell/editor panes. **Pi-launched scripts still inherit its grants.** Decide whether dependency installs need a separate broker-free runner. Keep browser/emulator access explicit and scoped.
- [ ] Keep networking off by default. Provide per-scope package caches, a separate opt-in dependency download path and narrowly scoped port forwarding for host-browser access to development servers. Decide how panes reach those servers without sharing host networking. `--network host` grants full outbound, LAN and localhost access; don't make it a prerequisite for normal installs.

### Acceptance checks

- [ ] Exercise a disposable, offline npm dependency with a `postinstall` fixture from both Pi and the interactive shell. Repeat with an editor-launched formatter or language server. Verify intended checkout writes succeed while host canaries, sibling worktrees, credentials, sockets and network listeners remain inaccessible. Verify non-agent processes cannot reach Pi state, broker or notification pipe.
- [ ] Test both layouts, pane creation/restart, context membership changes, cache isolation, editor startup, dev-server forwarding and grant cleanup. Confirm ordinary host and agent-only modes still work, and a failed workspace launch leaves no unsandboxed replacement.
- [ ] Document residual risks: checkout secrets are readable, edits and dependency poisoning persist, and running modified files later on the host can bypass containment. Workspace mode alone doesn't address resource exhaustion or shared-kernel threats; see Phase 4.
