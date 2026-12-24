# Repository sandbox

`sandbox` runs a command and its children inside Bubblewrap. All development modes edit **live files**. Start with a temporary test repository, **not this live dotfiles repository**: modifying Stow-managed files can change the host shell and launcher.

## Zipline (recommended)

Run `zipline` or `zl` for the initial workspace picker. On a session row, the footer shows that session’s mode and **Tab** does nothing. On a directory row, **Tab** cycles the new-session mode without clearing the search or moving the selection:

1. **Restricted** (green, default): workspace sandbox, no host network.
2. **Networked** (yellow): workspace sandbox with unrestricted host networking, including LAN and localhost.
3. **Host** (red): unsandboxed. Use only for trusted projects.

Each new picker starts Restricted, regardless of previous choices or the direct-command defaults below. Ordinary directories use the selected mode too, without requiring Git or switching to Host. The selected mode applies through the worktree and context submenus. Tab still selects multiple repositories in the context submenu. Port forwarding applies only to Restricted. Enter on an existing session row switches directly to that session in its displayed mode, regardless of Tab. Selecting a directory instead requests a launch and rejects a conflicting existing session. Save work and recreate the session to change its mode.

**Changing network policy does not reset the workspace.** Restricted and Networked use the same live files. Worktree and context sessions also reuse the same per-scope state, including caches. Ordinary directory sessions use separate state for each network, file access and agent combination. A dependency or startup file modified while offline could run with network access later. Review changes and installed dependencies before switching. Recreating the tmux session alone does not clean that state.

For direct commands such as `zl worktree` or `zl ./path`, configure `~/.config/zipline/config` (create the directory/file if absent):

```bash
ZIPLINE_AGENT=pi
ZIPLINE_SANDBOX=workspace    # false (default), agent (or true), workspace
ZIPLINE_SANDBOX_NETWORK=none # recommended; models still work via the broker
# ZIPLINE_SANDBOX_FORWARD=3000  # optional: main shell only, offline mode
```

`agent` isolates automatic and manual Pi launches only. `workspace` additionally isolates the editor and interactive shells. Zipline itself, tmux and Git management remain trusted host programs. Only use trusted Zipline workspace metadata. The agent must be a single executable name available in the sandbox. Existing tmux sessions are **not** retrofitted; save work and recreate them to apply config or scope-selection changes. Use `respawn-pane` on a retained dead pane, or open a new window for another workspace shell. A failed launch never retries outside the sandbox.

- **Ordinary directory:** only the selected tree is granted, not its parent or siblings. Top-level `.git` metadata stays read-only. Press **Enter** for the [directory defaults](#ordinary-directory-checks) or **Ctrl-O** to choose file and agent permissions.
- **Worktree, zero or multiple matching contexts:** access only to that worktree. Open a context explicitly to grant a wider scope.
- **Exactly one match or explicit context:** start in the context directory with read-only `.zipline.json` and `AGENTS.md`, plus writable access to the listed worktrees. Recreate the Zipline session after membership changes. Removing a member cannot revoke an already running process's mounts.
- **Git:** Zipline's `ROOT/.bare` + `ROOT/branch` layout with absolute gitfiles is required. Metadata is read-only. Use `git status`, `diff` and `log` inside; stage, commit and push from your host shell. Shared objects and refs expose repository history across branches, not sibling working files. Shared Git config, hooks and sibling indexes aren't mounted. Submodules and nonstandard layouts may not work.
- **Login:** use `/login` in **host Pi** only. Sandboxed Pi connects to the broker automatically. Opening the same context from a member shares session state; changing the member set selects different state. Direct `sandbox` invocations print the state directory; its `repository` marker lists the granted paths. Interactive Zipline launches omit the routine checkout and state banner, not errors or forwarding notices. Returning to a previous set of paths reuses its state.
- **Pi status:** install `stow --no-folding pi` and enable `focus-events on` in tmux. Relaunch the Zipline agent pane after updating; `/reload` alone can't add a mount. **○** means Pi is working. An unseen response or interactive prompt takes precedence (**●**). Focusing the Pi pane clears only the filled dot. Zipline gives each sandboxed Pi pane a private FIFO at `/run/agent/zipline-unread`. A host listener accepts only working (`2`), unread (`1`), and idle (`0`) bytes for that pane. Any process in the sandbox can change its own indicator, but the channel accepts no commands or targets. The tmux socket stays on the host.

### Ordinary directory checks

Zipline checks a directory before creating a tmux session and the launcher checks it again for each new pane. A rejection stays visible until you press Enter. Select a narrower directory instead. If another session has the same name but a different scope, select its session row to reconnect or save your work and close it with Ctrl-X. Existing panes keep their old mounts until closed.

For ordinary directories, **Tab** chooses isolation. In Restricted or Networked mode, **Ctrl-O** chooses read-only or read-write access and agent on or off for this launch. **Enter** uses these defaults:

| Directory | Restricted | Networked |
| --- | --- | --- |
| Development directories below `~/workspaces/` or `~/go/src/` | Read-write, agent on | Read-write, agent on |
| Unknown directories, personal data and host configuration | Read-only, agent off; confirm to allow writes or an agent | Read-only, agent off; always confirm |
| `~/go` and the `~/go/pkg` cache | Read-only, agent off by default; no writes | Read-only, confirm first |
| Known credential and browser profiles such as `.ssh`, `.gnupg`, `.pulumi`, `.expo`, `.zen` and `.config/gh` | Confirm first; read-only, agent off only | Denied |
| Sandbox state and reserved runtimes | Denied | Denied |

A directory name without a leading dot or the presence of `.git` is not sufficient to enable writes or model access. `Downloads`, `Dropbox`, `pictures`, `screenshots` and `Calibre Library` are personal data. Unrecognized visible and hidden directories get the same conservative defaults. Existing credential subdirectories are covered by empty read-only mounts when you open their parent, so opening `~/.config` does not expose `~/.config/gh`. Similarly, `~/go/bin` is hidden when opening `~/go` and cannot be granted directly. Choose a source project instead of the Go root to edit code.

**Agent on can send file contents to a model even in Restricted mode.** Agent off omits the agent pane, blocks manual and additional Pi launches, and gives the editor and shell no Pi runtime or broker. It does not prevent ordinary network clients in Networked mode. Credential sessions also omit the editor clipboard bridge. Sensitive directories cannot use forwarding or npm prefetch. Host mode bypasses these protections.

`sandbox --check-directory "$HOME/path"` prints the effective policy and whether approval is required, without running a command or creating state. Pass the same options when launching. `--approve-sensitive` is explicit approval for that invocation, not a way to override a denial. For example:

```bash
sandbox --directory "$HOME/project" --access read-only --agent off --workspace bash
sandbox --check-directory "$HOME/.ssh"
sandbox --directory "$HOME/.ssh" --approve-sensitive --workspace bash
```

- Use a canonical, user-owned directory below home. The launcher checks common relocated profiles, its own installation and host tools. A configuration tree containing the launcher can only be inspected read-only; choose a narrower path to edit unrelated files.
- A directory grant cannot include a mount point, nested `.git`, `.bare`, `.zipline.json`, hard-linked files, sockets, FIFOs or devices. Select a single project or use the worktree or context picker instead. The scan does not follow symlinks or grant access to their targets.
- These are launch-time checks, not continuous monitoring or secret detection. Ordinary files, including ignored credentials, remain readable. Review the selected tree and avoid changing its layout from the host while it is in use. The checks do not apply to Host mode or replace the separate checkout and context policies.

## Additional Pi windows

If the agent is enabled, in both `agent` and `workspace` modes, press **tmux prefix then `Ctrl-p`**. The tmux server launches a new Pi window at the same directory, worktree or context root as the automatic agent, revalidating the original grants and network policy. The shell gets no broker access. Type `/resume` in Pi for the session picker (Tab includes other directories in the same scope). `prefix p` selects the previous window in every session. Uppercase `P` is unchanged.

### Workspace mode

Use `stow --no-folding bin tmux pi-broker` and reload the tmux configuration (`prefix r` with these dotfiles) before opening a new session. An ordinary directory or linked worktree opens editor and shell windows, plus an agent window when enabled. A context opens the agent, one editor per member and a shell at the context root. Use `cd` to enter a member worktree. Quitting a startup editor with `:q` opens a fresh sandboxed Zsh in that editor's original worktree, even after `:cd`. Context windows keep their repository names. Use `vim .` or `nvim .` in that same pane to reopen Neovim with its write-only clipboard bridge. Zipline Zsh windows and splits ignore accidental Ctrl-D at an empty prompt; type `exit` to close them. Neovim keeps Ctrl-D scrolling. Both startup Pi panes and additional `prefix Ctrl-p` windows ask for confirmation before forwarding Ctrl-D (including for editing); `n` cancels, `y` forwards it. Ordinary new windows, splits and their respawns use the pinned sandbox policy. If context membership changes, recreate the whole session.

- The shell is Zsh and the editor defaults to Neovim (`ZIPLINE_EDITOR=nvim` or `vim`). Install these dotfiles' `nvim`, `zsh` and `personal` packages and set up your plugins on the host. New panes inherit the host installations read-only. Vim does not use the Neovim profile.
- Editor jobs, terminals, formatters and language servers inherit the sandbox. Shell/editor panes share private home and cache directories under the scope's `workspace/`, separate from Pi. Use the **agent window** for Pi: `pi` in the workspace shell intentionally cannot reach the broker. Prefer the workspace shell for third-party installs: Pi-launched scripts still inherit Pi's capabilities.
- **One indicator per active pane:** the launcher registers the actual invocation's network mode with host tmux, including direct interactive `sandbox` commands. The status bar shows green `🔒 Restricted` or yellow `🌐 Networked` for a registered foreground `bwrap`, red `🔴 Host` otherwise. Registration includes the tmux pane PID and a per-launch token. Malformed registrations and old PIDs fall back to Host. A watcher removes its own registration on launcher exit. Only the focused pane is represented. This is a visual hint, not proof of containment.
- Pi, Zsh and Neovim keep their local badges when the configured tmux status bar is unavailable at launch, including outside tmux. Sandboxed programs receive a display hint, never a tmux socket. Reload tmux (`prefix r`) and recreate old sessions after upgrading; restart apps if you toggle the bar later. The picker still shows session modes.
- Zipline's picker is host-side. Explicit tmux commands, custom key bindings and other terminals can still launch host programs. This is not a restriction on the host tmux server. Do not use host commands to execute project code. Close workspace editors before archiving or deleting: their RPC sockets aren't visible to host buffer checks.
- Zipline's own Git commands disable file hooks, configured hooks for checkout, merge, index and ref updates, and filesystem monitoring. This applies in all modes, not to Git you run yourself. If a project relies on a checkout hook, review its setup before running it manually. Git management is still on the host and trusts repository configuration, filters, remotes and helpers. Picker lists omit paths containing control characters such as tabs and newlines.
- Workspace startup skips automatic host sync. Use a separate trusted host terminal for `zipline sync`, staging, signing and pushing. Review the working diff, Git configuration, hooks, attributes, filters and submodules first. Run `git diff --no-ext-diff --no-textconv` inside the sandbox before using host Git. Sandbox edits persist, including changes to scripts you might later run on the host. Ignored secrets in the checkout remain readable.

### Personal configuration and clipboard

- Neovim loads `init.lua`, `lua`, `plugin`, `after`, `snippets`, `lsp` and the lockfile when present, with installed Lazy plugins, parsers and Mason tools. Update those on the host, not in the sandbox. Project Lazy specs, automatic plugin downloads, Tree-sitter installs, modelines and `exrc` are disabled. Credentials, host tmux bindings, remote services and tools outside the mounted paths aren't automatically available.
- Zsh loads the workspace branch of `.zshrc`, the personal `alias` file, selected Oh My Zsh files (Git and autosuggestions), FZF, Powerlevel10k, its configuration and cached gitstatus binary. It skips `.zsh_profile`, personal `env`, host history and cloud SDK initialization. Without the installed profiles, the launcher keeps minimal defaults.
- **Keep secrets out of all shared files.** Project processes can read these resources, including comments and skipped branches. The launcher validates Stow targets, rejects special files and masks Git metadata and common credential files inside mounted directories. That is not a complete secret filter. Writable history, undo, marks and caches belong to the workspace, not the host profile.
- **Copy:** `prefix [` then `v`, select, `y` uses tmux's own buffer and terminal clipboard support (Ghostty). No `xclip` needed. In the dedicated Neovim pane, `<leader>y` and `<leader>Y` use a private write-only bridge to host `wl-copy` when Wayland is available. It accepts nonempty UTF-8 text up to 1 MiB. **Any process in the original editor pane, including shell commands after `:q`, can overwrite the clipboard.** Check pasted commands before executing them. Ordinary shell panes, new windows and splits do not receive the bridge; use tmux copy mode there.
- **Paste:** use Ghostty `Ctrl+Shift+V` for text in the shell, Pi or Neovim (insert mode), or `prefix ]` for the tmux buffer. `"+p` cannot read host clipboard data. No Wayland socket or general application OSC 52 permission is granted. Image paste is not covered.

### Offline dependencies and development servers

**pnpm:** Pi and workspace tools inherit the Corepack pnpm shims and cached stable releases under `~/.cache/node/corepack/v1/pnpm` read-only. Corepack selects the project's pinned version inside Bubblewrap. Install missing versions on the trusted host first, then open a new pane. The sandbox has its own package store. `pnpm install --offline` needs the dependencies already present there; `--prefetch-npm` does not support `pnpm-lock.yaml`. Installing the CLI does not grant registry access.

From a **host** terminal in the project, run `sandbox --prefetch-npm`. This opt-in downloader shares host networking in a separate sandbox with **only** the lockfile, workspace cache and runtimes, not the live project, user profile or Pi. It reads `package-lock.json` v2/v3, only requests public HTTPS npm registry tarballs, rejects redirects and checks SHA-512 integrity. Review the lockfile first: package names are sent to the registry. No lifecycle scripts run during prefetch. Then use `npm ci --offline` in the workspace shell. Private registries, Git dependencies and packages that fetch binaries during installation need a different workflow. For a multi-repo context select the same grants, e.g. from a member root:

```sh
sandbox --context "$HOME/workspaces/pair" --worktree "$HOME/workspaces/api/topic" \
  --worktree "$HOME/workspaces/web/topic" --keep-cwd --prefetch-npm
```

Each offline pane has its own loopback namespace. `ZIPLINE_SANDBOX_FORWARD=3000` explicitly exposes **only** the primary shell's `127.0.0.1:3000` on the same host loopback port. Run your server there, then open `http://127.0.0.1:3000` on the host. Other panes and LAN hosts do not get the listener. Any local client, including a browser, can reach the forwarded service; treat its content as untrusted. The bridge closes with the pane. Ports must be 1024–65535 and unused. A direct alternative is `sandbox --workspace --forward 3000 npm run dev`. Avoid `--network host`: it shares all host networking and cannot be combined with forwarding.

### Manual Pi from the shell window (agent-only mode)

With the `bin` and `zsh` Stow packages installed, open a **new** sandbox-enabled Zipline worktree or context session. Older sessions lack the `@zipline-sandbox` tmux option and behave like ordinary host sessions. `type pi` should report a shell function. Run `pi`, `pi --continue`, `pi --resume`, `pi --session-id foo`, `pi --session foo` or `pi -p 'Explain this project'` normally. The wrapper passes arguments as separate values after the launcher's `--`; Pi interprets them inside Bubblewrap.

The calling pane's session determines access, not the current directory. The launcher preserves the physical working directory within a granted worktree or at the context root. In a member directory it appends the context's `AGENTS.md` unless context files are disabled. Outside the scope or after membership changes, launch fails without falling back to host Pi. The scope shares sandbox state but Pi still groups sessions by working directory. `--session-id foo` creates or opens an ID; `--session foo` looks up an existing ID or path. Use `--resume` and Tab to include other directories in the same sandbox.

Outside marked sessions, `pi` still calls host Pi. This is a convenience for interactive Zsh, not shell isolation: other shells, scripts and direct executable paths can bypass it.

### Pi preferences and extensions

Configure Pi on the host, then relaunch the Zipline agent pane. Each direct `sandbox pi` or `sandbox --broker pi` launch refreshes the profile, including for existing workspaces. Other commands (including `sandbox bash`) don't mount it.

- The launcher uses `jq` to inherit `defaultProvider`, `defaultModel`, `defaultThinkingLevel` and display and interaction preferences such as `tuiMode`, theme, editor padding and thinking visibility. The merge runs **inside** Bubblewrap. Changing these in a sandbox lasts until relaunch; removing a host preference restores Pi's default. These are startup defaults, not forced overrides of explicit model arguments or resumed conversations. Trust, sessions, credentials, proxy and shell configuration stay separate.
- Global instructions, keybindings, themes, prompts, extensions and skills (including `~/.agents/skills`) are linked to read-only mounts. Standard Stow links into the matching `~/.dotfiles/pi` and `~/.dotfiles/agents` paths work. If a sandbox already has a local resource at one of these paths, back it up and move it aside; the launcher won't overwrite it.
- Install npm Pi packages on the host. The sandbox uses the installed `npm/node_modules` tree, npm declarations and resource filters. Git packages, arbitrary local paths and nonstandard resource roots aren't imported. Install standalone extensions in `~/.pi/agent/extensions/` with their dependencies. Extensions run inside the sandbox, not in the broker.
- Treat shared resource directories as public to the sandbox, including supporting files. Keep tokens, sockets and private data out of them. Read-only mounts prevent edits through those paths, not reads or changes through a separately writable checkout.

## Manual use

```sh
cd ~/src/example
sandbox bash                     # offline shell; exit to return to the host
sandbox npm test                 # offline, if dependencies are present
sandbox --broker pi              # host models, no general network
sandbox --repo ~/src/example --broker pi --continue
```

With no `--repo`, the launcher walks physical parents to the nearest `.git` and keeps the current directory. `--repo DIR` requires a checkout root and starts there. Standalone Git checkouts and Zipline-style linked worktrees below `/home/USER` are supported. Manual invocation does not automatically widen the grant to a matching context. Check the printed writable path before working. There is no confirmation or rollback.

## Updating Pi

Run from a **trusted host terminal** with no active broker turns. The `bin` Stow package provides both commands. They use the managed host CLI and the Pi development project in this dotfiles checkout, not the caller's working directory.

```sh
pi-update         # official pi update, then sync if the managed version changed
pi-update --sync  # instead, reconcile an already installed release
sandbox doctor    # check managed, broker and extension target versions
```

The ordinary `pi update` command remains unchanged. There is no background watcher. The updater reads the active service's loaded SDK version from its process title. A stale or unmarked service gets `try-restart` without restarting its socket. An inactive broker stays inactive. If `ss` sees connected clients, the updater defers the restart and returns nonzero. This is a best-effort check, not a lock: avoid new turns until it finishes. **Reopen existing sandboxed Pi panes** to mount the new release.

The updater refuses to start an upgrade or rewrite dependencies if `pi/package.json` or `pi/package-lock.json` has staged or unstaged edits. Review and commit or stash them first. On target drift it uses npm to install the exact SDK as a development dependency with install scripts disabled. It verifies the target, lock and installed version, then runs the extension type check and tests. `--sync` repeats validation even when versions match. It skips the Pi upgrade but npm may need registry access if the target changed.

Review `git diff -- pi/package.json pi/package-lock.json` and any obsolete version-specific overrides. Nothing is automatically committed, rolled back or applied to the managed SDK's dependencies. If one step fails, another may already have succeeded. Resolve reported issues, then rerun `pi-update --sync` when idle. Run the [release checks](sandbox-recovery.md#offline-release-checks) separately after staging the reviewed files.

## Host preflight

```sh
sandbox doctor                     # host only, from any directory
sandbox doctor --project .         # also check package.json's packageManager pin
```

Run this after installation or an upgrade. It reports **FAIL** for missing prerequisites of the full Zipline and Pi setup, **WARN** for optional profiles and unavailable optional checks, and **PASS** with versions where available. Exit status is `0` with no failures (including warnings), `1` with failures, and `2` for invalid usage. A broker failure affects Pi, not broker-free shells.

The command uses a clean environment, checks the merged `/usr` layout, state parents, Stow targets, tool features and installed runtimes, and runs a minimal Bubblewrap probe with the launcher's seccomp filter. Node's version is queried inside isolation. It inspects the user manager's delegated cgroup v2 controllers, unit state and socket ownership and mode. It does **not** connect to the broker, activate services, create per-project state, change configuration or run project commands. It doesn't prove effective scope limits or live inference. Use `bash tests/verify-sandbox.sh` for launch-time checks.

Only `--project DIR` reads project metadata. It accepts a regular, non-symlink `package.json` up to 1 MiB. Exact npm and pnpm versions are compared with the installed npm and cached Corepack pnpm releases. An unavailable pin fails; an absent or unsupported pin warns. This checks the package manager, not the contents of a project's dependency cache. No packages are installed or downloaded.

## Setup

For a fresh machine, upgrade checks or public release, start with the [recovery and security checklist](sandbox-recovery.md). Stow alone does not install the runtimes, plugins or user service activation.

From the trusted dotfiles root, after installing the host runtimes below, preview the links and socket activation. The default selection includes the development profiles; for only the launchers and broker set `STOW_FOLDERS=bin,pi-broker` for both commands. The broker needs no separate npm install.

```sh
./install --enable-broker
./install --apply --enable-broker
# After unit changes, when no inference is running:
systemctl --user try-restart pi-broker.service
sandbox doctor
# From a disposable checkout:
sandbox --broker pi --list-models
```

Put `~/.local/scripts` on `PATH`. This first version targets this machine's Arch-style merged `/usr`, Bash, GNU coreutils, util-linux, Bubblewrap 0.13.1 with unprivileged user namespaces, and these host-managed runtimes:

- Pi: `~/.pi/agent/install/current-version` and `releases/<version>` beneath the same install directory
- Node: `~/.local/bin/node`
- npm and npx: `~/.local/lib/node_modules/npm`

Launching a workload requires those runtimes, Python 3.11+, libseccomp, systemd-run with `--expand-environment=no`, a running systemd user manager and delegated cgroup v2 CPU, memory and pids controllers. Update them outside the sandbox. Interactive Pi and Bash use Python 3 inside the sandbox to relay terminal size changes across `--new-session`. A bare interactive `sandbox bash` also uses util-linux `script` for a private controlling terminal, so Ctrl-C interrupts the foreground job without killing the pane. No terminal transcript is saved.

### Verification

Run `bash tests/verify-sandbox.sh` from the dotfiles root. Install the `pi` Stow package for the notification tests and the development dependencies in `pi/` for type checking. The suite also requires curl, GNU Stow, tar, diffutils (`cmp`), libcap (`capsh`), systemd-analyze, ShellCheck, jq, tmux, Git, Python 3, Zsh, Neovim, ripgrep, the configured personal profiles (including Mason gopls and typescript-language-server), `wl-clipboard` and Sway. Clipboard tests use a separate headless compositor. It uses disposable checkouts, private tmux servers, a loopback listener and a fake broker, not the live model account. It also checks the systemd unit files and runs the real installer against a synthetic second home with fake runtimes. Package transactions are tested with stand-ins for pacman and sudo, not by installing system packages. This catches broken nested profile links without mounting the whole dotfiles tree. See the [phase plan](sandbox-plan.md) for pending manual checks and Phase 4C hardening.

If namespaces are denied, check the host's Bubblewrap/user namespace policy; don't run as root. Unexpected mounts under `/usr`, the checkout, state or runtime directories can block startup by design.

### Permission matrix

`bash tests/verify-sandbox.sh` runs a shared probe (`tests/permission-matrix.py`) inside the following workloads. These are test expectations, not additional runtime enforcement.

| Workload under test | Project access | Persistent writable state besides checkout | Host networking | Host endpoints under `/run/agent` |
| --- | --- | --- | --- | --- |
| Restricted Pi tool | Live checkout | Pi home, cache and agent data | No | Fake broker; unread FIFO only when enabled |
| Networked Pi tool | Same checkout | Same Pi state | Yes | Private fake broker |
| Restricted workspace Zsh | Live checkout, read-only Git | Workspace home and cache | No | None |
| Startup Neovim and relaunch | Live checkout, read-only Git | Workspace home and cache | No | Write-only clipboard bridge |
| Zsh after `:q` in that pane | Live checkout, read-only Git | Workspace home and cache | No | Same clipboard bridge |
| Networked workspace Zsh | Live checkout, read-only Git | Same workspace home and cache | Yes | None |
| Two-repository context | Both worktrees writable, Git and two context files read-only | Context home and cache | No | None |
| Forwarded pane / concurrent sibling | Live checkout, read-only Git | Shared workspace home and cache | No | Forward socket in first pane only |
| Synthetic development directory | Writable | Per-policy home and cache | No | None |
| Synthetic unknown, personal, credential, Go and configuration directories | Read-only; protected children masked | Per-policy home and cache | No | None |
| Synthetic Networked configuration directory | Read-only; credentials masked | Separate home and cache | Yes | None |
| npm prefetch | Read-only lockfile only | Workspace cache | Yes | None |

The editor cases use headless Wayland. Neovim's local RPC socket lives in the private runtime directory; it isn't a host grant. The probe compares host and child namespace identities, capability sets, no-new-privileges, seccomp mode, environment canaries, mount destinations and state markers. It checks writable mounts individually and allows variable read-only leaves under approved profile prefixes. The initial Python payload and child probes reject open descriptors above standard I/O. A negative control checks that the probe notices deliberately inherited descriptors. This does not inspect every file inside a permitted directory or audit what flows through standard I/O.

The Networked Pi turn uses an isolated fake provider and verifies the host network namespace without contacting an external service. For ordinary directories the suite changes access, networking and agent permissions one at a time and checks that home and cache markers do not cross policies. The npm fixture corrupts a cached tarball, expects offline installation to fail, then removes the bad content and verifies recovery after a fresh, integrity-checked refill.

The prefetch test instruments a temporary copy of the fixed helper with an empty lockfile. A negative control deliberately adds a read-only mount of an empty fixture file and requires the specific audit failure. No test command override is available in the installed launcher. Review any new grant before changing the expected matrix, including after system upgrades.

## Credentials and state

Zipline grants `--broker` only to sandboxed `pi`. For manual invocations request it explicitly. No broker socket is mounted for ordinary `sandbox bash` or `sandbox npm test`. A previously configured `ZIPLINE_SANDBOX_NETWORK=host` still grants full networking; remove it or set `none` and recreate the tmux session. Existing sandbox login files are not deleted; sign out of any old sandbox credentials separately.

The systemd user socket (`%t/pi-broker.sock`, mode 0600) activates the broker on demand. `--broker` checks for a listening local socket before launching Pi, even for `--version`. The check sends no data but may activate the service. It is not a provider health check. `pi-broker/.local/lib/pi-broker/` contains the host startup (`main.mjs`), inference policy (`broker.mjs`), HTTP handling (`server.mjs`) and the only broker file mounted into Pi (`extension.ts`). The extension uses HTTP over the socket, not TCP. `GET /models` returns filtered chat model metadata. `POST /stream` accepts a provider/model ID, transcript and limited generation options. Responses are newline-delimited Pi events. Tool calls return to the sandbox; the host does not run an agent or load project extensions. The host's managed Pi SDK handles authentication and refresh. The catalog includes available SDK chat models, not providers added by host extensions, classifiers or image-generation models.

The broker requires systemd user-service support for `PrivatePIDs=yes` and unprivileged mount namespaces. It refuses to initialize the SDK outside its private PID namespace. The unit starts Node with a minimal environment, not user-manager API keys, proxy settings, custom CA variables or `NODE_OPTIONS`. Use host Pi login and the managed SDK. The service inherits its Unix listener but cannot open new Unix sockets. It still has IP networking for DNS, HTTPS and OAuth; this is **not** a destination allowlist. If your resolver requires Unix IPC or a provider relies on environment-only credentials, verify compatibility before relying on it.

`ProtectHome=tmpfs` hides the normal home and user runtime sockets. Node, the broker modules and the managed SDK are read-only. **The broker remains trusted:** `~/.pi/agent` is writable for host-shared credential locking and updates. Existing sessions, extensions, skills and npm directories are masked, but other files there, including settings and credentials, remain accessible. The service is not a file-level authentication vault. Keep unrelated secrets out of that directory. `bash tests/sandbox-broker-unit.sh` exercises the unit pair under temporary names and a synthetic account, not the live socket.

After host `/login`, `/logout` or model configuration changes, wait for active turns to finish, run `systemctl --user restart pi-broker.service` and restart sandboxed Pi. For upgrades, use [pi-update](#updating-pi). Use `systemctl --user status pi-broker.{socket,service}` for diagnosis. To disable access stop both units and disable the socket; restart sandbox sessions after replacing the socket. `node --test tests/pi-broker.mjs` tests an isolated fake provider with the real Pi CLI and the installed Zipline extension in a private tmux server, without external requests. `PI_OFFLINE=1` suppresses Pi startup checks; Bubblewrap, not that variable, isolates networking.

For a single checkout, the private home, Pi agent directory and cache persist by canonical checkout path. To locate them on the **host**, use the same absolute root printed at startup:

```sh
repo=$(realpath ~/src/example)
key=$(printf %s "$repo" | sha256sum | cut -d' ' -f1)
state="$HOME/.local/state/sandbox/projects/$key"
printf '%s\n' "$state"
head -n 1 "$state/repository"
```

The launcher publishes each `repository` marker atomically and verifies its ownership, mode (`0600`), type and granted paths on reuse. Context member order does not matter. A marker error blocks launch; [investigate the scope before restoring it](sandbox-recovery.md#failed-launch-or-interrupted-session). This does not validate the contents of writable caches or sessions.

Moving a checkout creates fresh state; reusing its path **reuses the previous credentials and sessions**. Before replacing a checkout, stop its sessions, revoke any dedicated credentials, verify the marker, and remove or archive just that project's state. Never source files from it on the host. Removal does not undo checkout edits.

## Limits

- Each launched workload has its own systemd scope: 400% aggregate CPU (four cores), 8 GiB memory and 512 tasks including threads. Missing controls or filter setup errors stop the launch. Limits are per invocation, not global, and do not cover disk space. The seccomp policy in `bin/.local/lib/sandbox/policy.py` denies selected kernel interfaces (including keyrings, BPF, perf, userfaultfd and module loading). This is defense in depth, not syscall allowlisting.
- Working files are writable, including ignored files and secrets. Standalone checkouts grant writable `.git` and hooks unless using `--workspace`, unlike Zipline's linked worktrees. Existing hard links, sockets or tools that run changed files outside the sandbox can cross this boundary. Review changes before running anything on the host. Project-local Pi extensions and npm scripts can read the project's persisted credentials, even offline.
- `/usr` is visible read-only except for a masked `/usr/local`. The Pi release, Node and npm are read-only. The sandbox uses synthetic `/etc` files, private `/tmp` and `/run`, a PID namespace and a minimal `/dev`. Online mode additionally shares resolver configuration and CA certificates.
- **Every process in a broker-enabled sandbox can consume your provider quota and send data via inference**, even with `--network none`. No per-client budget is enforced. Credentials stay on the host; the broker sees the transcript. Do not expose this socket to untrusted accounts or the network.
- `--network host` is **unfiltered host networking**, including localhost, LAN services and internet access. It is not limited to the model provider. No SSH agent, browser or desktop sockets are intentionally passed through.
- This assumes a trusted host, runtime, terminal and stable mount paths during setup. It shares the host kernel, standard streams and resources. It is not a VM or a boundary for hostile builds.

See [the phased plan](sandbox-plan.md) for remaining verification and later capabilities.
