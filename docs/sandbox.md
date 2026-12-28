# Repository sandbox

`sandbox` runs a command and its children inside Bubblewrap. All development modes edit **live files**. Start with a temporary test repository, **not this live dotfiles repository**: modifying Stow-managed files can change the host shell and launcher.

## Zipline (recommended)

Run `zipline` or `zl` for the initial workspace picker. On a session row, the footer shows that session’s mode and **Tab** does nothing. On a directory row, **Tab** cycles the new-session mode without clearing the search or moving the selection:

1. **Restricted** (green, default): workspace sandbox, no host network.
2. **Networked** (yellow): workspace sandbox with [filtered IPv4 internet access](#networked-mode).
3. **Host** (red): unsandboxed. Use only for trusted projects.

Each new picker starts Restricted, regardless of previous choices or the direct-command defaults below. Ordinary directories use the selected mode too, without requiring Git or switching to Host. The selected mode applies through the worktree and context submenus. Tab still selects multiple repositories in the context submenu. Explicit shell port forwarding works in both sandbox modes. [Docker port forwarding](#docker-and-compose) is separate and works in both sandbox modes. Enter on an existing session row switches directly to that session in its displayed mode, regardless of Tab. Selecting a directory instead requests a launch and rejects a conflicting existing session. Save work and recreate the session to change its mode.

**Changing network policy does not reset the workspace.** Restricted and Networked use the same live files. Worktree and context sessions also reuse the same per-scope state, including caches. Ordinary directory sessions use separate state for each network, file access and agent combination. A dependency or startup file modified while offline could run with network access later. Review changes and installed dependencies before switching. Recreating the tmux session alone does not clean that state.

For direct commands such as `zl worktree` or `zl ./path`, configure `~/.config/zipline/config` (create the directory/file if absent):

```bash
ZIPLINE_AGENT=pi
ZIPLINE_SANDBOX=workspace    # false (Host, default) or workspace
ZIPLINE_SANDBOX_NETWORK=none # recommended; models still work via the broker
# ZIPLINE_SANDBOX_FORWARD=3000  # optional: main shell only, either sandbox mode
```

**Upgrading:** replace `ZIPLINE_SANDBOX=agent` or `true` with `ZIPLINE_SANDBOX=workspace`. Direct launches reject those retired values. Close old agent-only sessions before opening new shells: the Zsh `pi` wrapper is gone and `pi` in a host shell runs on the host. Use the workspace agent window or [open another Pi window](#additional-pi-windows).

`workspace` isolates the editor, interactive shells and agent. Zipline itself, tmux and Git management remain trusted host programs. Only use trusted Zipline workspace metadata. The agent must be a single executable name available in the sandbox. Existing tmux sessions are **not** retrofitted; save work and recreate them to apply config or scope-selection changes. Use `respawn-pane` on a retained dead pane, or open a new window for another workspace shell. A failed launch never retries outside the sandbox. A matching tmux name is not enough to reuse a session: Zipline checks the mode, selected path, context membership and directory policy. Startup panes, splits, new shells and respawns read the same session scope and check it against the digest pinned at setup. Their tmux commands specify a role, not a second copy of the grants. A failed setup removes only the session it created. Close and recreate older sessions to adopt these checks.

- **Ordinary directory:** only the selected tree is granted, not its parent or siblings. Top-level `.git` metadata stays read-only. Press **Enter** for the [directory defaults](#ordinary-directory-checks) or **Ctrl-O** to choose file and agent permissions.
- **Worktree, zero or multiple matching active contexts:** access only to that worktree. Open a context explicitly to grant a wider scope. Archived contexts do not count toward automatic selection.
- **Exactly one match or explicit context:** start in the context directory with read-only `.zipline.json` and `AGENTS.md`, plus writable access to the listed worktrees. Recreate the Zipline session after membership changes. Removing a member cannot revoke an already running process's mounts.
- **Git:** Zipline's normal `ROOT/.bare` + `ROOT/branch` linked worktrees have read-only Git metadata. Use `git status`, `diff` and `log` inside; press **prefix g** for a [Host Git window](#host-git-window) to stage, commit and push. Shared objects and refs expose repository history across branches, not sibling working files. Shared Git config, hooks and sibling indexes aren't mounted. Submodules and nonstandard layouts may not work.
- **Login:** use `/login` in **host Pi** only. Sandboxed Pi connects to the broker automatically. Opening the same context from a member shares session state; changing the member set selects different state. Direct `sandbox` invocations print the state directory; its `repository` marker lists the granted paths. Interactive Zipline launches omit the routine checkout and state banner, not errors or forwarding notices. Directory launches also omit the path banner when tmux displays the effective policy. The active pane shows `RO` for read-only access and `No agent` when Pi is disabled, for example `🔒 Restricted · RO · No agent`. Reload tmux with `prefix r` and reopen directory panes after upgrading. Direct commands retain their diagnostics. Returning to a previous set of paths reuses its state.
- **Pi status:** install `stow --no-folding pi` and enable `focus-events on` in tmux. Relaunch the Zipline agent pane after updating; `/reload` alone can't add a mount. **○** means Pi is working. An unseen response or interactive prompt takes precedence (**●**). Focusing the Pi pane clears only the filled dot. Zipline gives each sandboxed Pi pane a private FIFO at `/run/agent/zipline-unread`. A host listener accepts only working (`2`), unread (`1`), and idle (`0`) bytes for that pane. Any process in the sandbox can change its own indicator, but the channel accepts no commands or targets. The tmux socket stays on the host.

### Host Git window

Reload tmux with **prefix r** after updating. In a Restricted or Networked Zipline worktree, press **prefix g** to open a new `HOST Git` window. In a multi-repository context, use the pane for the repository you want, not the context root. The shortcut checks the pinned session scope and worktree registration, then starts interactive host Zsh at the worktree root. It does not run any Git commands. Use your normal Git configuration and authentication, for example:

```bash
git status
git add -p
git diff --cached
git commit
git push
exit
```

**The red Host indicator means unsandboxed, not Git-only.** This window has normal host filesystem, network and credential access even when opened from Restricted. Review changes and trust the host's Git configuration, hooks and shell profile. Do not run untrusted scripts or installs there. Close it with `exit`; switching windows or detaching leaves it running. Other panes and normal new windows and splits keep their sandbox policy. They see the same files and index, with read-only Git metadata. GitHub protections and PR reviews are separate: verify them on each repository, including CI permissions for branch pushes.

### Context management

Zipline uses tmux session IDs for picker actions. A renamed session retains its identity; a replacement with the same name does not inherit the selection. **Ctrl-X** warns before closing a workspace, a multi-pane session or a visible non-shell process. It can warn about Neovim and Docker, but cannot inspect every editor, background job or unsaved change. Confirming discards the session, including private engine state. Save work first. Context deletion has separate, stricter checks.

Contexts require a nonempty, distinct set of repository roots directly under the configured workspace root. Each member must be a physical child of its declared root, with a matching Git registration in `.bare`. Zipline validates the entire snapshot before starting context sync or management. A default branch such as `releases/main` keeps its Git name and is cloned into `releases-main`. Existing nested layouts aren't migrated automatically.

- If validation fails, check the declared paths and `sandbox --check-worktree /absolute/path/to/member` on the host. Restore missing worktrees or the last known-good manifest before retrying. Do not delete the checkout to repair metadata.
- Membership edits reject stale selections and custom `AGENTS.md` files. Keep custom instructions separately. The manifest is published last. An interrupted edit may leave prepared worktrees, temporary files or out-of-date generated instructions; inspect `.zipline.json` as the membership authority. A failed save never rolls back live worktree edits. Archive/restore only changes visibility and automatic selection, not existing mounts.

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

**Agent on can send file contents to a model even in Restricted mode.** Agent off omits the agent pane, blocks additional Pi windows, and gives the editor and shell no Pi runtime or broker. It does not prevent ordinary network clients in Networked mode. Credential sessions also omit the editor clipboard bridge. Sensitive directories cannot use forwarding. Host mode bypasses these protections.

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

In a workspace with the agent enabled, press **tmux prefix then `Ctrl-p`**. The tmux server launches a new Pi window at the same directory, worktree or context root as the automatic agent, revalidating the original grants and network policy. The shell gets no broker access. Type `/resume` in Pi for the session picker (Tab includes other directories in the same scope). `prefix p` selects the previous window in every session. Uppercase `P` is unchanged.

### Workspace mode

Use `stow --no-folding bin tmux pi-broker` and reload the tmux configuration (`prefix r` with these dotfiles) before opening a new session. An ordinary directory or linked worktree opens editor and shell windows, plus an agent window when enabled. A context opens the agent, one editor per member and a shell at the context root. Use `cd` to enter a member worktree. Quitting a startup editor with `:q` opens a fresh sandboxed Zsh in that editor's original worktree, even after `:cd`. Context windows keep their repository names. Use `vim .` or `nvim .` in that same pane to reopen Neovim with its write-only clipboard bridge. Zipline Zsh windows and splits ignore accidental Ctrl-D at an empty prompt; type `exit` to close them. Neovim keeps Ctrl-D scrolling. Both startup Pi panes and additional `prefix Ctrl-p` windows ask for confirmation before forwarding Ctrl-D (including for editing); `n` cancels, `y` forwards it. Ordinary new windows, splits and their respawns use the pinned sandbox policy. If context membership changes, recreate the whole session.

- The shell is Zsh and the editor defaults to Neovim (`ZIPLINE_EDITOR=nvim` or `vim`). Install these dotfiles' `nvim`, `zsh` and `personal` packages and set up your plugins on the host. New panes inherit the host installations read-only. Vim does not use the Neovim profile.
- Editor jobs, terminals, formatters and language servers inherit the sandbox. Shell/editor panes share private home and cache directories under the scope's `workspace/`, separate from Pi. Use the **agent window** for Pi: `pi` in the workspace shell intentionally cannot reach the broker. Prefer the workspace shell for third-party installs: Pi-launched scripts still inherit Pi's capabilities.
- **One indicator per active pane:** the launcher registers the actual invocation's network mode with host tmux, including direct interactive `sandbox` commands. The status bar shows green `🔒 Restricted` or yellow `🌐 Networked` for a registered foreground `bwrap`, red `🔴 Host` otherwise. Registration includes the tmux pane PID and a per-launch token. Malformed registrations and old PIDs fall back to Host. A watcher removes its own registration on launcher exit. Only the focused pane is represented. This is a visual hint, not proof of containment.
- Pi, Zsh and Neovim keep their local badges when the configured tmux status bar is unavailable at launch, including outside tmux. Sandboxed programs receive a display hint, never a tmux socket. Reload tmux (`prefix r`) and recreate old sessions after upgrading; restart apps if you toggle the bar later. The picker still shows session modes.
- Zipline's picker is host-side. Explicit tmux commands, custom key bindings and other terminals can still launch host programs. This is not a restriction on the host tmux server. Do not use host commands to execute project code. Close workspace editors before archiving or deleting: their RPC sockets aren't visible to host buffer checks.
- Picker lists omit paths containing control characters such as tabs and newlines.
- Workspace startup skips automatic host sync. Use a separate trusted host terminal for `zipline sync`, staging, signing and pushing. Review the working diff, Git configuration, hooks, attributes, filters and submodules first. Run `git diff --no-ext-diff --no-textconv` inside the sandbox before using host Git. Sandbox edits persist, including changes to scripts you might later run on the host. Ignored secrets in the checkout remain readable.

### Zipline host Git

**All modes, including Restricted:** Zipline manages repositories on the host. Branch selection, context setup, sync and deletion checks can fetch `origin`. These settings apply to Zipline commands only, not to Git you run yourself.

- **Private repositories:** use an SSH URL and your normal trusted SSH setup. Clone and fetch permit SSH, HTTPS and trusted local repositories, subject to host protocol restrictions. Git credential helpers, Git password prompts and custom transport protocols are disabled. Use public HTTPS without embedded credentials. SSH authentication and GitHub CLI picker authentication are separate and still run on the host.
- **Local operations:** no Git transport, lazy object fetching or recursive submodule fetch. Zipline ignores inherited repository/index locations and replacement refs, skips pagers and optional index refreshes, and suppresses file hooks, configured checkout/merge/index/ref hooks and filesystem monitoring. Use full clones. Review unusual history before sync or cleanup.
- **Checkout and fast-forward:** Zipline checks incoming trees for submodules and filter attributes, including Git LFS without an installed driver. It refuses those checkouts rather than attempting to populate them. A globally configured but unused standard filter is fine. Live configured clean/smudge/process drivers are overridden for checkout checks and writes. Dirty, active or unverifiable checkouts are not automatically advanced. Status and cleanup refuse submodules, unresolved entries and index flags that can hide edits (`assume-unchanged`, `skip-worktree`). A fetch may already have updated remote-tracking refs.
- **If refused:** keep the checkout. Check the warning, `git ls-files -v`, attributes, `.gitmodules` and configuration before using trusted host Git. Save hidden edits before changing index flags. For required filters, submodules, credential helpers or missing objects, perform the operation manually after review. There is no automatic less-restricted retry or global configuration to undo. Reopen an existing checkout without asking Zipline to manage its unsupported operations. If reverting the tooling, restore the reviewed Zipline scripts and libraries together, not the worktree.

This is not process isolation. Trust the Git installation, host environment, repository metadata, includes, remotes and SSH configuration. Other programs (including SSH proxy commands) can access host resources independently of Git's transport policy. Preflight is not atomic with writes: avoid concurrent configuration, ref or checkout changes during management. Do not use Zipline to manage untrusted repositories.

### GitHub browsing

In a **Networked** Zipline worktree's original editor pane, use `:GBrowse` for the current file or `:GBrowse path/to/directory/` for a directory. Use `:GBrowse!` to copy the URL instead. Start a fresh session after changing the remote. Standard GitHub SSH and HTTPS `origin` URLs are supported. The editor sees a generated read-only HTTPS origin, not the host's Git config or credentials.

Any process in that pane, including the shell after `:q`, can ask the host browser to open GitHub file and directory links for the session's repositories. The host checks each URL. Restricted sessions, ordinary shells and agent panes get no browser bridge.

### Personal configuration and clipboard

- Neovim loads `init.lua`, `lua`, `plugin`, `after`, `snippets`, `lsp` and the lockfile when present, with installed Lazy plugins, parsers and Mason tools. Update those on the host, not in the sandbox. Project Lazy specs, automatic plugin downloads, Tree-sitter installs, modelines and `exrc` are disabled. Credentials, host tmux bindings, remote services and tools outside the mounted paths aren't automatically available.
- Zsh loads the workspace branch of `.zshrc`, the personal `alias` file, selected Oh My Zsh files (Git and autosuggestions), FZF, Powerlevel10k, its configuration and cached gitstatus binary. It skips `.zsh_profile`, personal `env`, host history and cloud SDK initialization. Without the installed profiles, the launcher keeps minimal defaults.
- **Keep secrets out of all shared files.** Project processes can read these resources, including comments and skipped branches. The launcher validates Stow targets, rejects special files and masks Git metadata and common credential files inside mounted directories. That is not a complete secret filter. Writable history, undo, marks and caches belong to the workspace, not the host profile.
- **Copy:** `prefix [` then `v`, select, `y` uses tmux's own buffer and terminal clipboard support (Ghostty). No `xclip` needed. In the dedicated Neovim pane, `<leader>y` and `<leader>Y` use a private write-only bridge to host `wl-copy` when Wayland is available. It accepts nonempty UTF-8 text up to 1 MiB. **Any process in the original editor pane, including shell commands after `:q`, can overwrite the clipboard.** Check pasted commands before executing them. Ordinary shell panes, new windows and splits do not receive the bridge; use tmux copy mode there.
- **Paste:** use Ghostty `Ctrl+Shift+V` for text in the shell, Pi or Neovim (insert mode), or `prefix ]` for the tmux buffer. `"+p` cannot read host clipboard data. No Wayland socket or general application OSC 52 permission is granted. Image paste is not covered.

### Networked mode

Use Networked to install dependencies, pull Docker images or contact public services. **Any process in a Networked pane can upload what it can read.** This includes install scripts, editor plugins and Pi tools. Keep secrets outside the checkout. Use Restricted when internet access is unnecessary.

- `--network host` and `ZIPLINE_SANDBOX_NETWORK=host` retain their old spelling for compatibility. They now select filtered internet, **not** the workstation network namespace. Host mode remains unsandboxed.
- Each pane has its own loopback, abstract Unix sockets and network interfaces. The session's Docker engine has its own separate network. Binding `0.0.0.0` does not publish a workstation listener. Use `--workspace --forward 3000` for a shell server or **prefix F** for a Docker port.
- The private gateway allows outbound IPv4 TCP and UDP, including DNS through `10.0.2.3:53` via the host resolver. No IPv6 internet, raw IP or ICMP forwarding. Private, loopback, carrier NAT, link-local and reserved destinations are blocked. The gateway also blocks non-default IPv4 routes present at startup, including local addresses and connected subnets. Specific VPN routes can therefore block public destinations too.
- **Before switching networks or connecting/disconnecting a VPN, save needed Docker data and close the Networked workspace.** Reopen it after routing settles. Each pane takes a route snapshot at launch; Docker takes its own at first use. Detaching or opening a new shell does not refresh a running engine. A previously public IP that becomes local can still be reached from an old pane. Conversely, a removed route can stay blocked. Private ranges stay blocked regardless of changes.
- A VPN using two half-default routes (`0.0.0.0/1` and `128.0.0.0/1`) can block all public IPv4 access. A single default route does not distinguish publicly addressed internal services from the internet. DNS may use private resolvers; an answer does not override the IP filters. Proxies, NAT reflection and externally exposed services can still provide indirect access.
- Requires Python 3.12+, `iproute2`, `nftables`, `slirp4netns`, working TUN and kernel namespace support. No root service, workstation firewall change or login daemon. Startup failure does not fall back to host networking. If a pane loses its network helper, reopen the pane. Docker helper failure ends the engine.

**Upgrade:** restow `bin`, check `sandbox doctor` and recreate old Networked sessions after saving data. Old panes retain their original networking. New shells refuse incompatible Docker leases rather than silently sharing an unfiltered engine.

### Docker and Compose

A system Docker CLI and Compose plugin can run client-only commands such as `docker compose version` and `docker compose config --quiet` inside the workspace. This does **not** grant a Docker engine. Neither Restricted nor Networked mounts the workstation daemon socket or imports the host Docker configuration. Do not bind the host socket, even read-only: that does not make Docker API operations read-only. Networked mode still allows direct connections to reachable network services.

**Automatic in regular Zipline shells** for a single registered sandboxed worktree without a context, once the optional tools are installed. No shortcut or confirmation is needed. Pi, startup editor panes (including the shell after `:q`), directories, contexts, linked tmux windows and standalone sandbox commands do not receive the automatic grant. Applications launched from a Docker-enabled shell, including editors, inherit its access. Host sessions are unchanged. Rootless Docker shares the workstation kernel; this is not VM isolation.

1. After deploying the matching dotfiles, preview `ansible-playbook local.yml --tags sandbox_docker --check` in `~/ansible`. To install the optional packages use `ansible-playbook local.yml --tags sandbox_docker -K`. This tag does not enable a service or grant access to workstation Docker. It expects existing subordinate UID and GID allocations of at least 65,536 each. Networked engines also require working TUN. Reload tmux with **prefix r**.
2. Open a fresh workspace. The shell inherits the workspace network choice. Restricted engines are offline, so use local build inputs or `docker load`; a new engine has no image cache. Networked applies the same filtered internet policy to pulls, builds and containers. There is no automatic forwarding of Compose ports to the workstation.
3. Treat the **live checkout as writable by the engine**. Docker uses the workspace's project mounts at their original paths, including read-only Git metadata. No input list or refresh step is needed. Compose bind mounts see live files; use `:ro` for a particular container's read-only inputs. Writes go straight to disk and may have mapped subordinate ownership. Keep secrets and host sockets out of the worktree: hidden files, hard links and Unix sockets placed there are shared too. `.dockerignore` filters build context, not bind mounts.
4. Run `docker info` or an ordinary Compose command. To check socket access without starting Docker, run `test -S /run/agent/docker.sock && echo available`. Only a lightweight supervisor and waiting tmux client start with the first shell. The first socket connection starts the engine, even if made by a background tool. Shells share one engine per session; any process in those shells can administer it. Other panes can still influence commands by editing shared files.

**Open a Docker service in your browser:** after starting Compose, press **prefix F** in that Zipline session, enter the published TCP port (for example `3000`), then visit `http://127.0.0.1:3000`. For `3000:8080`, enter `3000`, not `8080`. Reload tmux with **prefix r** first. Engines started before forwarding support need a fresh session; save any needed data before closing them.

- A dedicated tmux window forwards one unused workstation port (1024-65535) to the same port on the engine's loopback interface. Any local client can connect. This grants the port, not a specific container: a replacement service on that port is reachable too.
- Switch windows to keep working. **Ctrl-C** in the forwarding window revokes access and disconnects clients without stopping Docker. Detaching keeps the grant; the window counts toward session lifetime. Losing the session, engine or bridge closes the forward. No automatic reconnection.

**Changing workspace access:** save any Docker data you need, close the session and open a new one in the desired mode. On newly created sessions, changing the saved Zipline scope or removing the workspace marker with tmux `set-option` stops the engine, including active clients and forwards. Restoring the old value does not restore the lease. This is a lifecycle safeguard, not protection against a host user who can disable hooks. A session-local `after-set-option` hook shadows the global safeguard and prevents Docker startup.

**Startup and recovery:** the service verifies CPU, memory and task ceilings before offering the socket. A new shell can replace a confirmed inactive or failed lease, without deleting the previous runtime directory. An active engine with an unusable endpoint is not replaced. Automatic attachment can continue without Docker if the lease disappears during validation. Open another shell to retry; an explicit `--docker-session` request still fails on an invalid grant. No fallback to workstation Docker.

**Disposable data:** the temporary Docker store uses RAM and potentially swap as needed, up to a quarter of physical RAM rounded up to GiB (maximum 16 GiB). It is not preallocated. After activation the engine stays running across detach and shell closure. Closing the workspace, losing the tmux server or losing a required helper destroys images, containers and volumes. Save any needed data first. Checkout edits survive. Recreate workspaces using the old 512 MiB profile. After a crash open a new shell; existing panes do not reconnect automatically. See [Phase 5B](sandbox-plan.md#phase-5b---isolated-docker-and-compose) for coverage and remaining limits.

### Offline dependencies and development servers

**pnpm:** Pi and workspace tools inherit the Corepack pnpm shims and cached stable releases under `~/.cache/node/corepack/v1/pnpm` read-only. Corepack selects the project's pinned version inside Bubblewrap. Install missing versions on the trusted host first, then open a new pane. The sandbox has its own package store. `pnpm install --offline` needs the dependencies already present there. Installing the CLI does not grant registry access.

**Cold installs:** review the project and lockfile, then open a **Networked** workspace and run `npm ci` or `pnpm install --frozen-lockfile` in its shell. Unlike the retired `--prefetch-npm` downloader, this gives installers and lifecycle scripts internet access and access to your live files. Use `--ignore-scripts` where appropriate. If those grants are unacceptable, stay Restricted. Nothing switches modes automatically.

For subsequent offline installs in the same worktree or context, reopen in **Restricted** and use `npm ci --offline` or `pnpm install --offline --frozen-lockfile`. Missing cache entries or scripts that require downloads can still fail. Ordinary directory caches are separate by mode.

Each sandboxed pane has its own loopback namespace. `ZIPLINE_SANDBOX_FORWARD=3000` explicitly exposes **only** the primary shell's `127.0.0.1:3000` on the same host loopback port. Run your server there, then open `http://127.0.0.1:3000` on the host. Other panes and LAN hosts do not get the listener. Any local client, including a browser, can reach the forwarded service; treat its content as untrusted. The bridge closes with the pane. Ports must be 1024–65535 and unused. A direct alternative is `sandbox --workspace --forward 3000 npm run dev`. Add `--network host` if the server also needs filtered internet access.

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
sandbox doctor --project .         # check Node requirements and package-manager pin
```

Run this after installation or an upgrade. It reports **FAIL** for missing prerequisites of the full Zipline and Pi setup, **WARN** for optional profiles and unavailable optional checks, and **PASS** with versions where available. Exit status is `0` with no failures (including warnings), `1` with failures, and `2` for invalid usage. A broker failure affects Pi, not broker-free shells.

The command uses a clean environment, checks the merged `/usr` layout, state parents, Stow targets, tool features and installed runtimes, and runs a minimal Bubblewrap probe with the launcher's seccomp filter. Node's version is queried inside isolation. It inspects the user manager's delegated cgroup v2 controllers, unit state and socket ownership and mode. With RootlessKit installed, it also checks the optional Docker helper links, executables, subordinate IDs and opening TUN without starting an engine. Missing Arch Compose or Buildx plugins produce separate warnings; the engine can still run without them. It does **not** connect to the broker, activate services, create per-project state, change configuration or run project commands. It doesn't prove effective scope limits or live inference. Use `bash tests/verify-sandbox.sh` for launch-time checks.

Only `--project DIR` reads project metadata. Run it from a host terminal and point it at the workspace root. It reads a regular, non-symlink `package.json` up to 1 MiB and optionally a regular `.nvmrc` up to 128 bytes. It never sources these files or runs the project's package manager.

- `engines.node`: compares exact versions, `^x.y.z` and `>=x.y.z` with the Node runtime probed inside Bubblewrap, not the host shell's `node`. An incompatible requirement fails the preflight. Other ranges warn for manual review.
- `.nvmrc`: an exact preference such as `v24.22.0` differing from the available patch release warns, even if the engine range is satisfied. The launcher does not automatically switch Node versions.
- `packageManager`: compares exact npm and pnpm versions with installed npm and cached Corepack pnpm releases. An unavailable pin fails; an absent or unsupported pin warns. A cached CLI does not establish that the dependency store is ready. No packages are installed or downloaded.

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
- Optional Corepack: `~/.local/lib/node_modules/corepack` and cached pnpm releases under `~/.cache/node/corepack/v1/pnpm`
- Optional local Neovim: `/usr/local/bin/nvim`, `/usr/local/share/nvim/runtime` and `/usr/local/lib/nvim/parser` when present

After a host upgrade, run `sandbox doctor` and open a new pane. No launcher edit is needed for a version change at the same approved location. Use physical, user-owned paths below home and system-owned paths below `/usr/local`. Keep these paths and checked entry points free of symlinks, group/other write permissions and extra mounts. Each cached pnpm release is checked separately. A damaged release is omitted; other valid pins still work. Corepack downloads stay disabled, so an unavailable exact pin fails rather than silently selecting another version. Invalid Corepack shims or local Neovim installations disable the affected tool with a diagnostic, not the entire shell. The standard sandbox PATH will not silently substitute a system executable for a rejected installation. Repair the installation on the host and open a new pane. Node, npm, profile safety checks and mount pinning remain mandatory. The launcher pins read-only mount sources, not every file in an installation. Keep host installations trusted and avoid updating them during use.

Workspace tools do not require Pi. Agent launches require managed Pi. All workloads require Node, npm, Python 3.11+, libseccomp, systemd-run with `--expand-environment=no`, a running systemd user manager and delegated cgroup v2 CPU, memory and pids controllers. Update them outside the sandbox. Interactive Pi and Bash use Python 3 inside the sandbox to relay terminal size changes across `--new-session`. A bare interactive `sandbox bash` also uses util-linux `script` for a private controlling terminal, so Ctrl-C interrupts the foreground job without killing the pane. No terminal transcript is saved.

### Verification

From the dotfiles root, choose one of these commands:

```bash
bash tests/verify-sandbox.sh --portable  # shell checks, fixtures, extension tests and broker pressure
bash tests/verify-sandbox.sh --host      # only installed-host checks
bash tests/verify-sandbox.sh             # both groups, required for an upgrade or release
```

**Portable:** use an unprivileged disposable Linux runner with Bash, Zsh, ShellCheck, Git, GNU coreutils, sed, patch, Python 3.11+, Node 24 and npm. Install locked test dependencies with `npm --prefix pi ci --ignore-scripts --no-audit --no-fund` first (add `--offline` with a populated cache). Once dependencies are installed, the checkout can be read-only. The checks need writable temporary storage, a temporary home and a local Unix socket. They don't need Stow links, a Pi account, systemd, tmux, desktop access, Bubblewrap or provider access. They run checkout code: the temporary home is not a sandbox. Never run untrusted PRs on a personal runner or provide credentials. A portable pass does not establish host isolation.

**Installed host:** use a trusted checkout with the `pi` Stow package for the notification tests. The suite also requires curl, GNU Stow, tar, diffutils (`cmp`), libcap (`capsh`), systemd-analyze, ShellCheck, jq, tmux, Git, Python 3.12+ for Networked checks, Zsh, Neovim, ripgrep, the configured personal profiles (including Mason gopls and typescript-language-server), `wl-clipboard` and Sway. Clipboard tests use a separate headless compositor. It uses disposable checkouts, private tmux servers, a loopback listener and a fake broker, not the live model account. It also checks the systemd unit files and runs the real installer against a synthetic second home with fake runtimes. Package transactions are tested with stand-ins for pacman and sudo, not by installing system packages. This catches broken nested profile links without mounting the whole dotfiles tree. See [Phase 8](sandbox-plan.md#phase-8---final-acceptance-and-recovery) for remaining acceptance checks.

If namespaces are denied, check the host's Bubblewrap/user namespace policy; don't run as root. Unexpected mounts under `/usr`, the checkout, state or runtime directories can block startup by design.

### Permission matrix

`bash tests/verify-sandbox.sh` runs a shared probe (`tests/permission-matrix.py`) inside the following workloads. These are test expectations, not additional runtime enforcement.

| Workload under test | Project access | Persistent writable state besides checkout | Filtered internet | Host endpoints under `/run/agent` |
| --- | --- | --- | --- | --- |
| Restricted Pi tool | Live checkout | Pi home, cache and agent data | No | Fake broker; unread FIFO only when enabled |
| Networked Pi tool | Same checkout | Same Pi state | Yes | Private fake broker |
| Restricted workspace Zsh | Live checkout, read-only Git | Workspace home and cache | No | None |
| Startup Neovim and relaunch | Live checkout, read-only Git | Workspace home and cache | No | Write-only clipboard bridge; GitHub browsing in Networked worktrees |
| Zsh after `:q` in that pane | Live checkout, read-only Git | Workspace home and cache | No | Same editor bridges |
| Networked workspace Zsh | Live checkout, read-only Git | Same workspace home and cache | Yes | None |
| Two-repository context | Both worktrees writable, Git and two context files read-only | Context home and cache | No | None |
| Forwarded pane / concurrent sibling | Live checkout, read-only Git | Shared workspace home and cache | No | Forward socket in first pane only |
| Synthetic development directory | Writable | Per-policy home and cache | No | None |
| Synthetic unknown, personal, credential, Go and configuration directories | Read-only; protected children masked | Per-policy home and cache | No | None |
| Synthetic Networked configuration directory | Read-only; credentials masked | Separate home and cache | Yes | None |

The editor cases use headless Wayland. Neovim's local RPC socket lives in the private runtime directory; it isn't a host grant. The probe compares host and child namespace identities, capability sets, no-new-privileges, seccomp mode, environment canaries, mount destinations and state markers. It checks writable mounts individually and allows variable read-only leaves under approved profile prefixes. The initial Python payload and child probes reject open descriptors above standard I/O. A negative control checks that the probe notices deliberately inherited descriptors. This does not inspect every file inside a permitted directory or audit what flows through standard I/O.

The Networked Pi turn uses an isolated fake provider and verifies a separate namespace and filtered uplink without contacting an external service. For ordinary directories the suite changes access, networking and agent permissions one at a time and checks that home and cache markers do not cross policies. The npm fixture corrupts a cached tarball, expects offline installation to fail, then removes the bad content and verifies recovery after a fresh, integrity-checked refill.

A shell test modifies a private copy of the launcher to add a read-only mount of an empty fixture file and requires the specific audit failure. No test command override is available in the installed launcher. Review any new grant before changing the expected matrix, including after system upgrades.

## Credentials and state

Zipline grants `--broker` only to sandboxed `pi`. For manual invocations request it explicitly. No broker socket is mounted for ordinary `sandbox bash` or `sandbox npm test`. `ZIPLINE_SANDBOX_NETWORK=host` requests filtered internet in new sessions, not the workstation network namespace. Set `none` and recreate the session to return to Restricted. Existing sandbox login files are not deleted; sign out of any old sandbox credentials separately.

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
- Working files are writable, including ignored files and secrets. Standalone checkouts and Zipline worktrees both protect top-level Git metadata read-only. Standalone `.git` contents, including configuration and hooks, remain readable. Stage, commit and push on the host. Existing hard links, sockets or tools that run changed files outside the sandbox can cross this boundary. Review changes before running anything on the host. Project-local Pi extensions and npm scripts can read the project's persisted credentials, even offline.
- `/usr` is visible read-only except for a masked `/usr/local`. The Pi release, Node and npm are read-only. The sandbox uses synthetic `/etc` files, private `/tmp` and `/run`, a PID namespace and a minimal `/dev`. Networked mode uses synthetic DNS configuration and the host CA bundle.
- **Every process in a broker-enabled sandbox can consume your provider quota and send data via inference**, even with `--network none`. No per-client budget is enforced. Credentials stay on the host; the broker sees the transcript. Do not expose this socket to untrusted accounts or the network.
- [Networked mode](#networked-mode) allows general internet traffic, not just the model provider. No SSH agent, browser or desktop sockets are intentionally passed through.
- This assumes a trusted host, runtime, terminal and stable mount paths during setup. It shares the host kernel, standard streams and resources. It is not a VM or a boundary for hostile builds.

See [the phased plan](sandbox-plan.md) for remaining verification and later capabilities.
