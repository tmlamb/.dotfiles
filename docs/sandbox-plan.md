# Repository sandbox for Pi and Zipline

**Current milestone: Phase 4C - hardening, upgrades and reinstall recovery.** Managed Pi, the running broker and the extension SDK target are synchronized at 1.11.0. Manual Steps 1–11 passed. Step 12 (OAuth refresh) awaits natural token expiry with the restarted broker. The initial Zipline picker defaults to Restricted. All modes edit live files. See the [usage guide](sandbox.md) for setup, commands and limitations.

| Phase | Implementation | Remaining acceptance |
| --- | --- | --- |
| 1 / 1B: Bubblewrap and Zipline grants | Implemented | Covered by later integration checks |
| 2 / 2B / 2C / 2D: inference, profiles, notifications and Pi launches | Implemented | Live inference passed; [Step 12](#manual-acceptance-checklist) awaits natural OAuth expiry |
| 3: cgroup limits and seccomp | Implemented | No VM or disposable checkout workflow planned |
| 4: workspace isolation, networking and mode picker | Implemented | Manual acceptance passed |
| 4B: personal editor, shell and clipboard | Implemented | Manual Steps 6–8 passed |
| 4C: hardening, upgrades and reinstall recovery | In progress; Ansible and Pi version sync tested locally | Managed runtime advisory, OAuth, release checks and clean Arch rehearsal |
| 5: development toolchains and dependency installation | Corepack/pnpm CLI implemented | Tool inventory, reusable grants, diagnostics and pnpm prefetch |
| 6: browser and emulator access | Not started | Explicit grants only |
| 7: host Git management | Deferred | Inventory integrations, narrow privileges and verify compatibility |

**Verification:** All 17 checks in `bash tests/verify-sandbox.sh` passed on this host. The suite uses temporary repositories, private tmux servers, a headless Wayland compositor, mocked registry traffic and a fake inference provider. Passing it does not establish live service or desktop compatibility.

<details>
<summary>Historical Phase 1 specification (not an outstanding task list)</summary>

Later phases supersede the standalone-only restriction, login flow and assumptions about profile sharing.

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

</details>

## Phase 1B - Zipline integration

Status: implemented. See Phase 4 for picker defaults. `bash tests/zipline-sandbox.sh` passed with disposable worktrees and a private tmux server, including context selection, ambiguous membership, read-only Git, invalid grant rejection and pane restart. The tmux checks substitute Bash for Pi; authenticated Pi remains a manual check. This phase supersedes the original standalone-only restriction above.

- Make Zipline the scope selector. Keep `ZIPLINE_AGENT=pi` as the executable/window name. For direct commands outside the picker, default `ZIPLINE_SANDBOX=false`; when enabled default `ZIPLINE_SANDBOX_NETWORK=none` and require explicit `host` for unrestricted networking. In agent-only mode replace just the agent pane. Use direct argument vectors and leave failed launches visible without falling back to host Pi.
- Support Zipline's direct-child linked worktrees. Validate the gitfile, common directory and reverse registration without invoking host Git in the sandbox launcher. Expose the selected worktree read-write, its gitfile and administrative data read-only, plus shared objects and refs for history. Do not expose sibling checkouts, their indexes, shared hooks or remote config. Stage and commit in the host shell.
- For one matching context or an explicitly selected context, validate the host-managed manifest and each repository/worktree pair under `ZIPLINE_WORKSPACES`. Pass explicit grants to the launcher, mount only the two context files read-only and start there. With zero or multiple matches, use just the selected worktree. Reject invalid or empty grants.
- Key context state by path and membership; reuse it across entry points, not across changes in access. Do not copy personal logins or expose the tmux socket. See Phases 2 and 2B for inference, profile sharing and unread notifications.
- Exercise real bare repositories, read-only Git operations, context isolation, invalid metadata, configuration and agent startup in a private tmux server. Existing sessions retain their original grants; recreate them to change policy.

## Phase 2 — Local model broker

Status: local broker implemented. Replaces the original per-scope login and need for host networking. Host `ModelRuntime` handles chat inference; client extension and tools run inside Bubblewrap. HTTP over one user-only Unix socket, activated by systemd. No TCP listener, remote transport, protocol negotiation or per-client policy. Remote access is a design consideration only.

- Verified local catalog discovery with the host's Codex account. Exercise fake-provider streaming, tool results, request filtering, failure sanitization and cancellation with `node --test tests/pi-broker.mjs`. Real provider inference passed in Restricted mode. Live OAuth refresh remains a manual check.
- Treat the socket as a grant to use all available host chat models and send data to their providers. It is not a general URL proxy. Spending controls and per-session revocation are not implemented.
- Phase 4 adds a separate, explicit npm prefetch path. There is no general domain allowlist. `--network host` grants full networking, including localhost and LAN.

## Phase 2B — Host Pi preferences and Zipline notifications

Status: implemented. Configure Pi on the host, then restart the agent pane. Existing scopes pick up changes on launch; `/reload` alone cannot add mounts.

- Merge allowlisted model defaults (`defaultProvider`, `defaultModel`, `defaultThinkingLevel`), display and interaction preferences (including `tuiMode`, theme and thinking visibility) **inside** Bubblewrap. Host preferences win on each launch. Keep trust, credentials, sessions and writable runtime state separate. Never mount the whole host agent directory.
- Mount global instructions, keybindings, extensions, themes, prompts, skills (including `~/.agents/skills`) and installed npm Pi packages read-only. Resolve matching Stow links without exposing the dotfiles tree. Git packages and arbitrary local resource paths aren't imported. Shared files are readable by project code; keep secrets out of them. Extensions run inside the sandbox.
- Show `🔒 Restricted` or `🌐 Networked` in the broker extension's footer when tmux does not supply the indicator. The network label describes direct network access, not whether inference is available.
- Restore Zipline's **●** for unseen responses and interactive prompts. A private FIFO accepts only mark/clear signals. The host owns the tmux target and focus hook; the sandbox can affect its own indicator but cannot send tmux commands. Clear on focus, prompt dismissal or exit. The host `zipline.ts` extension also shows `🔴 Host` for ordinary interactive Pi when tmux does not supply it. Indicators are advisory, not proof of containment.
- Verified regular TUI startup, global instructions, skills and the `mentor`, `plan-mode` and `zipline.ts` extensions. The broker suite uses a fake provider and private tmux server to check completion and focus clearing. Phase 2C extends this to prompt dismissal, cancellation, simultaneous panes and crash recovery.

## Phase 2C - Verification and hardening

Status: automated suite implemented and passing. Run `bash tests/verify-sandbox.sh` from the repository root. It stops on the first failure. No live provider or external network access is needed.

- [x] Bash syntax checks, ShellCheck across the launcher, Zipline modules and shell tests, and TypeScript validation for Pi extensions.
- [x] `tests/sandbox.sh`: isolate nested mounts, a missing runtime and namespace denial in an outer Bubblewrap environment. Require the expected rejection and verify the command never ran. Check a background descendant releases its lock on exit, and test network policy against loopback.
- [x] `tests/zipline-sandbox.sh`: verify interactive shell resize, Ctrl-C, normal exit, restart and release of a process lock after pane closure. Keep `--new-session`; give interactive Bash a private PTY instead of relying on the host's foreground process group.
- [x] `tests/pi-broker.mjs`: verify Pi receives terminal resize events, interrupted requests don't mark the pane, prompts mark and clear, simultaneous panes stay independent, and a crash cleans up the unread flag and FIFO before restart. Check credential isolation, overlapping requests, cancellation and a dropped broker connection with a fake provider.

### Manual acceptance checklist

Use disposable checkouts with no secrets. Only the first two checks require a real model account; a live turn may incur charges.

- [x] Live Restricted Pi turn and Bash tool call succeeded in `activity-log-tracker/main`. Verified the expected worktree, `/home/agent`, clean `git status --short`, broker socket present and host Pi `auth.json` absent.
- [ ] After normal OAuth expiry, confirm a new turn succeeds without signing in again. Do not edit or print token files to force expiry.
- [x] Manual Restricted network isolation passed: direct HTTPS by hostname and IP from the shell and Pi's Bash tool, plus host loopback isolation from the shell. Pi could still report results via the broker.
- [x] Manual Step 11: verified DNS and TLS in a Networked workspace while the host filesystem and broker remained inaccessible to the shell.
- [x] Manual Step 4: resumed the named Pi conversation after relaunch and workspace recreation, and verified it was not available in an unrelated scope.
- [x] Manual Step 5: launched independent Pi windows with `prefix Ctrl-p`. Confirmed unseen responses mark the workspace, reading one leaves the other unread, and reading both clears the dot.
- [ ] Resize and switch windows during output, check for rendering corruption, and verify unread behavior for an interactive prompt.

## Phase 2D - Context-aware manual Pi launches

Status: implemented. The Zsh `pi` wrapper below applies to agent-only sessions with host shells. In workspace sessions the shell intentionally cannot launch broker-enabled Pi.

- [x] Pin selected worktree, context membership and network policy in a session-local tmux option. Revalidate the same grants for manual `pi` launches and automatic agent respawns. Reject changed membership or an out-of-scope physical working directory.
- [x] Preserve working directory and literal Pi arguments. Share scope state, broker, preferences and per-pane notifications. Include context instructions from member directories. Leave ordinary host launches alone.
- [x] Check context selection, sibling and symlink rejection, host passthrough and named session creation/resumption with a fake broker in `tests/verify-sandbox.sh`.

- [x] In either sandbox mode, `prefix Ctrl-p` launches a separate Pi window through host tmux with revalidated session grants. Use `/resume` for saved conversations. Test the binding with a real tmux client and fake broker. No split shortcut or argument prompt requested.

## Phase 3 - Stronger isolation for untrusted work

Status: implemented with Bubblewrap. No VM backend. See the [usage guide](sandbox.md#limits) for constraints.

- [x] Run each workload in its own systemd user scope (400% CPU, 8 GiB memory, 512 tasks). Verify the cgroup controls before launch and fail closed if unavailable.
- [x] Install a narrow libseccomp denylist through Bubblewrap. Exercise Bash, Git, Node, npm, Python and Pi with the policy enabled. The kernel and terminal are still shared. Disk quotas and further terminal isolation are separate follow-ups.

## Phase 4 - Workspace-wide sandboxing

Status: implemented for new Zipline worktree and context sessions. The host tmux server is trusted. Explicit commands can bypass its session default; this is not a sandbox around tmux itself.

### Rollout and grants

- [x] Start every initial picker in **Restricted** (workspace, no host network). Tab cycles **Networked** (workspace, host network), **Host** (unsandboxed), then Restricted. Preserve the query, keep Tab for multi-select in context submenus, and label existing sessions. Enter on an existing session switches directly without changing its mode. Reject conflicting modes on directory launches. Test the cycle and cross-mode navigation with real fzf and an attached tmux client.
- [x] Direct commands bypass the picker and retain configured `false` (default), `true` / `agent` (agent only) or `workspace`. Use pinned grants and a sandboxed tmux default command for ordinary workspace windows, splits and restarts.
- [x] Run Zsh, Neovim and descendants with live worktrees, read-only Git metadata and the profiles described in Phase 4B. Keep their home and caches separate from Pi. Skip automatic workspace sync and document the host Git workflow.
- [x] Keep the inference broker and unread pipe out of shell/editor panes. Pi-launched tools still inherit these grants; use the workspace shell for installs.
- [x] Default to isolated networking. Provide explicit npm lockfile prefetch and a per-pane, host-loopback-only TCP bridge. See [offline dependencies and development servers](sandbox.md#offline-dependencies-and-development-servers).

### Acceptance checks

- [x] Test local npm lifecycle scripts from Pi and the workspace shell, Neovim subprocess isolation, host canaries and blocked host networking.
- [x] Exercise both window layouts, pane creation/restart, changed membership, private caches, loopback forwarding and cleanup, and mocked public registry downloads followed by a real offline install.
- [x] Document persistent edits, readable checkout secrets, host execution risks and limits on shared-kernel protection.
- [x] Manual: Restricted workspace startup, new window inheritance and Git status passed. The shell could not see the six probed host paths and sockets, including Pi's broker.
- [x] Manual Step 9: confirmed pnpm version and store location, prefetched a public npm package, installed and ran it offline, and verified the shell remained Restricted. Full pnpm dependency installation remains in Phase 5.
- [x] Manual Step 10: verified host-browser access to a Restricted dev server over loopback port 3001, live file updates, continued outbound isolation and listener cleanup. Port 3000 was occupied; the launcher now reports port conflicts explicitly.
- [x] Manual Step 11: verified Networked and Host selection, switching between existing sessions without changing their policies, and the persistent error on a conflicting directory launch.

## Phase 4B - Personal development environment inheritance

- [x] Share reviewed Neovim, Lazy, Mason, Zsh and Powerlevel10k resources read-only, following expected Stow links. Separate host secrets and writable state. Keep minimal defaults for missing installations.
- [x] Use native tmux copy mode and a bounded write-only Neovim text clipboard provider, not general display access. Document overwrite risks and terminal paste.
- [x] Test real profiles, tool discovery, tmux copying, clipboard write and blocked read on a private Wayland compositor.
- [x] Regression checks from manual validation: real TypeScript diagnostics, completion and live Neovim writes; Zsh history across relaunch and scope changes; Networked workspace canaries; HTTP edits through a forwarded port with outbound host loopback still blocked.
- [x] Standardize picker, Neovim, Zsh, Pi and tmux labels: 🔒 Restricted / 🌐 Networked / 🔴 Host. In a Restricted workspace, manually confirmed the synthetic home, workspace mode, `none` network policy and empty tmux, SSH agent and Wayland variables.
- [x] Prefer a single active-pane tmux indicator. Register the launcher's network policy per invocation, clear it on exit and retain application fallbacks without a configured status bar. Keep direct launcher diagnostics. Test a Networked command in a host pane of a Restricted session, including cleanup on interruption.
- [x] Manual Step 6: verified Neovim file search, TypeScript LSP, completion, diagnostics, formatting, subprocess isolation and live edits.
- [x] Manual Step 7: verified Zsh prompt, aliases, tools, completions, history persistence and isolation, Ctrl-D protection, normal subprocess EOF and dynamic tmux window names.
- [x] Manual Step 8: verified tmux copy and paste, Ghostty text paste, Neovim yanks including after relaunch in the editor pane, and blocked programmatic clipboard reads.

### Risks and follow-ups, not approved new phases

- **Network changes do not reset trust.** State is keyed by checkout or context membership, not networking. Scripts, dependencies or caches modified offline can run later with host networking. Review before switching; consider splitting mutable caches by policy. Live files would still be shared.
- **Host execution remains possible.** Host Git management, custom tmux commands and later execution of edited files are outside containment. A writable context permits cross-repository edits and access to ignored secrets. Per-invocation cgroups do not limit disk use or eliminate shared-kernel risk.
- **Clipboard:** the original editor pane retains write-only access through `:q` and `vim .`, including any commands run in its shell. Ordinary shell panes and splits have no bridge. Image paste, narrower outbound grants and any additional integrations require separate review.

## Phase 4C - Hardening, upgrades and reinstall recovery

Start before expanding tool access. An upgrade must either preserve the effective policy or refuse the launch, never silently choose Host. See the [rebuild and audit guide](sandbox-recovery.md). Keep testing against the installed applications as well as synthetic fixtures.

### Implemented and checked on this host

- [x] Inventory the live Stow links and systemd units against Git. No separate local sandbox implementation or broker drop-ins found. Record machine-only prerequisites and private state separately. Add Git exclusions and exercise Stow exclusions for Pi account files and state.
- [x] Reproduce a fresh `stow --no-folding` layout and repeat the install in a temporary home using Git-listed files. Fix broken nested links for Neovim and the Pi mentor extension. Test read-only installed leaves, unstowed files, unrelated links and rejection before command execution. Synthetic runtimes do **not** prove a clean OS install.
- [x] Compare user, mount, PID, IPC, UTS and network namespaces with the host; assert empty capability sets with procfs and libcap, no-new-privileges, active seccomp and read-only mounts. Exercise systemd unit verification in the standard suite. Record the initial broker exposure review separately from sandbox results.
- [x] Preserve the existing regression coverage: real TypeScript diagnostics/completion/write, interactive history separation, clipboard, per-pane status, offline npm lifecycle containment, forwarded HTTP live updates, occupied ports and Networked filesystem canaries. This is not an external security audit.

### Priority 1 - Security invariants and pressure testing

- [x] First host broker hardening pass: restrict home, code mounts, environment, devices, IPC, namespaces, capabilities, syscall ABI and socket families. Verify activation, socket ownership and mode, fake credential writes and locking, read-only runtime, interrupted stream, shutdown and reactivation with isolated user units. Installed service returned a nonempty model catalog; PID namespace, capabilities, no-new-privileges and seccomp confirmed. Exposure estimate on systemd 262: 8.6 → 1.9.
- [x] Post-hardening manual check: authenticated inference returned `BROKER OK` in a fresh Restricted workspace.
- [ ] Confirm inference continues after natural OAuth expiry without a new login or broker restart (Step 12).
- [x] Investigate a read-only agent directory with one shared credential file and lock. The [isolated prototype](sandbox-recovery.md#broker-credential-directory-prototype) passed with the installed SDK and temporary systemd units. The shipped unit and live account are unchanged.
- [ ] Before adopting the prototype, verify host login, logout, refresh and model configuration with a disposable account. Review a reversible migration and backup handling, repeat after SDK/systemd updates and get approval before moving credentials. Keep Step 12 separate.
- [x] Exercise the [permission matrix](sandbox.md#permission-matrix) from Pi tools, Restricted and Networked workspace shells, Neovim, post-editor Zsh and the fixed npm prefetch path. Check effective namespaces, capabilities, mount destinations, socket grants, credential canaries and state writes. Prove an extra read-only grant fails the audit. Separate tests cover loopback forwarding, profile metadata, changed links and symlinked state.
- [x] Exercise missing/unbounded cgroup controls, missing libseccomp, unresolved syscall, failed Bubblewrap exec and missing policy helper in temporary launchers. No workload marker or fallback. Existing namespace tests cover missing runtimes. Verify that a stale broker socket and unknown pinned network policy block manual Pi, and malformed or previous-PID registrations never show Restricted.
- [x] Test six simultaneous first launches, private atomic state markers, mismatched grants, marker symlinks/FIFOs and unsafe directory modes. Kill the owning Bubblewrap process during a live forwarded connection and verify disconnect, descendant lock release, socket cleanup and port reuse. Interrupt the forwarding and clipboard helpers with SIGTERM and test clipboard owner death with a pending client.
- [x] Extend the matrix to directory classes and protected children in a synthetic home, a two-repository context, a forwarded pane and concurrent sibling, and Networked Pi with a private fake provider. Check descriptors on a direct payload and in child processes. Test same-policy reuse, separation after changing one directory permission, dangling cache links, and offline rejection and recovery of a corrupted npm tarball.
- [x] Run bounded workloads through a disposable launcher with reduced systemd limits. `tests/sandbox-lifecycle.py` verified CPU throttling (25%), task refusal (12 tasks), memory pressure above `memory.high` (24 MiB), zero OOM events and scope cleanup. Checked `memory.max` (96 MiB) without forcing an OOM kill. Production limits are unchanged.
- [ ] Evaluate disk quotas separately.
- [x] Run `node --test --test-name-pattern='broker pressure' tests/pi-broker.mjs` against a private socket and fake provider. Verified malformed input rejection, chunked uploads at 32 MiB and one byte over, disconnects during upload and before the first frame, sanitized provider failures, and slow-reader backpressure with concurrent inference, resume and cancellation. This tests the broker's consumption of an async iterator, not buffering inside a live provider SDK.
- [x] `tests/workspace-clipboard.sh` verified a 1 MiB UTF-8 yank, sender and listener size checks, rejection of empty, NUL-containing, malformed and unfinished writes without replacing the headless clipboard, sibling shell isolation and a successful later yank. `tests/sandbox-lifecycle.py` checks clipboard cleanup on termination and owner death. `tests/pi-broker.mjs` verified private mode 0600 notification FIFOs, ignored bytes, single-byte mark/clear isolation, queued signal disposal after a crash, restart and FIFO removal on tmux shutdown.
- [x] Route Zipline Git management through per-command hook and filesystem monitor overrides. Tested a local clone, worktree creation, fetch and fast-forward with hook canaries and an ordinary Git positive control. Tested literal shell-like names through the real fzf mode picker and excluded control characters from picker paths. Host Git configuration, filters, transports and helpers still require trust; see the [usage guide](sandbox.md).
- [x] Pilot [offline release checks](sandbox-recovery.md#offline-release-checks) with isolated scanners, synthetic controls, triage guidance and optional Ansible `release_tools` provisioning. Gitleaks passed on staged changes and local history; Semgrep passed on 11 indexed sources. OSV-Scanner detected a synthetic advisory.
- [x] Refreshed the public npm database separately and ran the offline check on the indexed Pi lockfile. Two of 121 packages had advisories, both via `@earendil-works/pi-coding-agent@1.10.0`: `minimatch@11.0.9` (GHSA-3924-r96c-gp9w, low, fixed in 11.0.10) and `semver@7.8.5` (GHSA-rfgr-cjwv-66j6, moderate, fixed in 7.8.6).
- [x] Tested npm overrides scoped to `@earendil-works/pi-coding-agent@1.10.0` in a disposable extension checkout: `minimatch@11.0.10` and `semver@7.8.6` changed only those two resolved packages. Clean install with lifecycle scripts disabled, type checking, four extension tests, CLI version, and both isolated broker layouts passed. Offline OSV: 0 of 121 affected. Not applied to the checkout or managed install.
- [x] Synced the extension SDK to 1.11.0 and regenerated the lockfile. Only `semver@7.8.6` needs an override, scoped to `@earendil-works/pi-coding-agent@1.11.0`. Type checking and four extension tests passed. A temporary index including the updated dependency files passed Gitleaks, Semgrep and OSV (0 of 121 affected). The actual index was not changed. Repeat release checks on the final index and history.
- [x] Independently scanned the managed 1.11.0 lockfile. It resolves the previous `minimatch` and `ws` findings (including high-severity GHSA-37g9-w4hg-h9qr) but still has `semver@7.8.5` (GHSA-rfgr-cjwv-66j6, moderate). The extension override does not patch managed Pi.
- [ ] Recheck the managed runtime advisory after the next official Pi update and review the scoped override for removal. Do not patch installed SDK files or assume a clean extension scan covers the broker.
- [ ] Confirm `release_tools` on a clean Arch install; the existing host passed check mode and apply with zero changes.

### Priority 2 - Upgrade and recovery gates

- [x] Add [sandbox doctor](sandbox.md#host-preflight) for user namespaces and seccomp, systemd/cgroup delegation, runtime paths, Stow targets, socket activation and required tool features. Distinguish blockers from optional missing profiles. Report versions and actionable errors without connecting to the broker, printing credentials or executing project commands.
- [x] Add a [reviewed Arch manifest](../arch/sandbox.packages) and preview-first `./install`. Test package arguments with isolated stand-ins, the actual Stow entry point, a synthetic `/home/second-user`, missing profiles, conflicts, partial setup and reruns. Remove hardcoded home paths. Use plain Zsh until the optional prompt is regenerated. Report skipped pnpm fixtures explicitly.
- [x] Make Ansible the [primary workstation installer](sandbox-recovery.md#reinstall-order-on-arch). Ansible installs the packages reported by `./install --list-packages`, prepares Node and Corepack using [shared pnpm pins](../arch/pnpm.versions), and delegates links to `./stowdirs --apply`. Dotfiles own Git and shell configuration. Broker activation is opt-in (`--tags sandbox`); `--tags doctor` checks without activating it. Keep standalone installation for recovery.
- [x] Pass Ansible syntax and targeted check-mode validation plus `bash tests/dotfiles.sh` in `~/ansible`. The disposable home covered preview, conflict refusal, apply and a zero-change rerun, not package installation or service activation. Host preview identified one pending link: `~/.local/lib/sandbox/doctor.py`.
- [x] Add [pi-update and pi-update --sync](sandbox.md#updating-pi) and read-only SDK drift warnings in `sandbox doctor`. Tested official update dispatch with a stand-in, dirty dependency guards, busy/idle/inactive broker decisions and isolated service version markers. Ran real `--sync` after the manual 1.11.0 upgrade: restarted the stale idle broker, verified its loaded version, then repeated without another restart or install. Doctor reported 0 failures and 0 warnings. All 17 sandbox checks passed, no pnpm skips.
- [ ] Exercise the complete `pi-update` path on the next upstream release. After upgrades, verify the managed Pi SDK layout, Node/npm, Corepack pins, editor parsers, Mason, shell plugins and fzf/tmux behavior. Record version changes and any skipped fixtures.
- [ ] Publish the reviewed dotfiles revision first, then the matching Ansible revision. Rehearse from committed clones on a fresh Arch account with no profiles, then on a clean machine. Use Ansible to install packages and links, prepare runtimes and enable the broker after managed Pi is installed. Run `sandbox doctor` and the full suite before restoring private data. Record recovery of worktrees, Git metadata and selected sessions separately. Exercise the actual installation entry point, not just Stow. Document rollback of broken updates without weakening security.
- [ ] Separate portable checks suitable for unprivileged CI from installed-host tests. Never run untrusted PRs on a personal runner. Record local before/after results with sanitized versions; run the full suite after upgrades and periodically repeat concurrent tests. Turn every incident into a regression fixture.

**Exit:** a fresh setup and an upgraded setup pass the security and workflow gates, intentional failures block safely, release contents are reviewed, and remaining manual checks or accepted exceptions are recorded. No automatic upgrades, public log uploads or new host grants as part of verification.

## Phase 5 - Development toolchains and dependency installation

Goal: make supported host tools available across projects without exposing entire home directories, credentials or mutable host stores. Phase 4B covers the interactive profiles; this phase covers the runtimes those profiles and projects call.

- [x] Mount Corepack shims and cached stable pnpm releases read-only. Check project pins (10.20.0 and 12.14.0) and offline installs with dependency-free fixtures. This does not validate a real project install.
- [ ] Inventory required tools, their runtimes and missing dependencies across Pi, workspace shells and editor jobs. Distinguish system packages from user-installed tools and SDKs.
- [ ] Define reusable, host-controlled read-only grants for approved executables and runtime directories. Discover supported versions automatically, validate paths and links, reject unexpected mounts, and keep writable state isolated. Do not import the host PATH or let projects expand grants.
- [x] Add `sandbox doctor --project DIR` for exact npm/pnpm package-manager pins and cached Corepack releases, without executing project code or printing project metadata beyond the parsed version.
- [ ] Extend the preflight to additional approved toolchains and project dependency cache readiness.
- [ ] Design pnpm lockfile prefetch for public registry packages with integrity verification, no lifecycle scripts during download, no host credentials and no general network access for the checkout. Keep the existing npm path working.
- [ ] Verify a representative pnpm workspace with `pnpm install --offline --frozen-lockfile`, cache isolation, lifecycle containment, version upgrades and clear failures for missing or unsupported dependencies. Document setup and limitations.

## Phase 6 - Browser and emulator capabilities

- Add explicit, session-scoped `--allow browser` and `--allow android` grants. Start services outside the coding sandbox and expose only their dedicated endpoints. Use CLI or MCP adapters as clients, not security boundaries.
- Browser: isolated process or container, disposable profile, no personal cookies or host file access, restricted network and explicit upload/download paths. Android: dedicated disposable emulator and ADB server, no physical devices or general host ADB access. Consider a remote simulator behind the same grant model for iOS.
- Verify revocation, cross-project separation and cleanup after crashes. Do not expose desktop sockets, `/dev/kvm` or an unrestricted host automation service to Pi.

## Phase 7 - Host Git management

Build on Phase 4C's hook suppression and picker checks. Keep ordinary host Git unchanged. Do not assume that Restricted workspace networking also limits Zipline's host-side Git operations.

- [ ] Inventory the configuration and integrations actually used by Zipline: filters and Git LFS, remote transports, SSH settings, credential and remote helpers, external diff and merge tools. Inspect settings offline without running configured programs, printing secrets or contacting remotes.
- [ ] Map which operations need network access, authentication or external programs. Distinguish trusted host metadata from checkout-controlled inputs such as `.gitattributes` and `.gitmodules`.
- [ ] Evaluate narrower per-operation permissions for discovery, clone, worktree and context management, sync and cleanup. Preserve required private repository and large-file workflows; refuse unsupported operations explicitly rather than silently fetching or leaving incomplete files.
- [ ] Test with disposable local remotes, fake helpers and credential canaries. Verify intended program calls, network boundaries, dirty-worktree safeguards and unchanged ordinary Git behavior. Document trust requirements, opt-ins and rollback.
