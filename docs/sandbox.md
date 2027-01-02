# Zipline sandbox

See [architecture and development](zipline-architecture.md) for module boundaries, runtime requirements, timing and testing.

Start with a disposable project. Sandbox changes stay on a private disk, not in the host checkout. Host mode runs directly on the workstation. Never use live Stow-managed dotfiles as a test project.

For Ctrl-Q, detached Pi workers, multi-repo delegation and optional GitHub App publishing, see [delegated tasks](zipline-delegation.md). The repository allowlist is empty by default.

## Zipline (recommended)

Run `zipline` or `zl` for the initial workspace picker. On a session row, the footer shows that session’s mode and **Shift-Tab** does nothing. On a directory row, **Shift-Tab** cycles the new-session mode without clearing the search or moving the selection:

1. **🟢 Sandbox** (default): one workspace VM with the agent enabled. External HTTP(S) is denied except for [grants you enable with Ctrl-E](#live-network-permissions).
2. **🔴 Host**: unsandboxed. Use only for trusted projects.
3. **🔵 [Lab](zipline-lab.md)**: an Arch workspace VM with editable dotfiles, a separate disk and the same GitHub and network permissions as Sandbox.

Inside [Lab](zipline-lab.md#test-zipline-inside-lab), **Ctrl-F** runs the guest's Zipline and **Ctrl-]** opens the workstation picker. Elsewhere, **Ctrl-F** opens Zipline with the current tmux session selected just above the prompt, ahead of unread sessions. Typing ranks results by closest match instead. Clear the query with **Ctrl-U** to return to the current session.

`zl` starts on Sandbox and `zl lab` starts on Lab, regardless of previous choices or the direct-command defaults below. **Shift-Tab** keeps toggling isolation in the worktree, **Ctrl-N** clone and **Ctrl-G** context submenus, including nested clone prompts. The last selection determines where the session opens; cloning itself still runs on the host. In all context menus, use **Tab** to select repositories and **Enter** to confirm. The default [workspace VM](#one-vm-per-workspace) accepts registered worktrees, contexts and writable development directories. Other directory policies are refused. Loopback HTTP forwarding is independent of outbound grants. Enter on an existing session row switches directly to that session in its displayed mode, regardless of the selected launch mode. Selecting a directory instead requests a launch and rejects a conflicting existing session. Save work and recreate the session to change its mode.

**Changing network policy does not reset the workspace.** The VM keeps the same disk, including caches. A dependency or startup file modified while offline could run with network access later. Review changes and installed dependencies before switching. Recreating the tmux session alone does not clean that state.

For direct commands such as `zl worktree` or `zl ./path`, configure `~/.config/zipline/config` (create the directory/file if absent):

```bash
ZIPLINE_AGENT=pi
ZIPLINE_SANDBOX=workspace    # default; false opts direct launches into Host
# ZIPLINE_SANDBOX_FORWARD=3000  # optional: VM HTTP to host loopback
```

**Upgrading:** replace `ZIPLINE_SANDBOX=agent` or `true` with `ZIPLINE_SANDBOX=workspace`. Direct launches reject those retired values. Close old agent-only sessions before opening new shells: the Zsh `pi` wrapper is gone and `pi` in a host shell runs on the host. Use the workspace agent window or [open another Pi window](#additional-pi-windows).

`workspace` isolates the editor, interactive shells and agent. Zipline itself, tmux and Git management remain trusted host programs. Only use trusted Zipline workspace metadata. The agent must be a single executable name available in the sandbox. Existing tmux sessions are **not** retrofitted; save work and recreate them to apply config or scope-selection changes. Use `respawn-pane` on a retained dead pane, or open a new window for another workspace shell. A failed launch never retries outside the sandbox. A matching tmux name is not enough to reuse a session: Zipline checks the mode, selected path, context membership and directory policy. Startup panes, splits, new shells and respawns read the same session scope and check it against the digest pinned at setup. Their tmux commands specify a role, not a second copy of the grants. A failed setup removes only the session it created. Close and recreate older sessions to adopt these checks.

### Context management

Zipline uses tmux session IDs for picker actions. A renamed session retains its identity; a replacement with the same name does not inherit the selection. **Ctrl-X** warns before closing a workspace, a multi-pane session or a visible non-shell process. It cannot inspect every editor, background job or unsaved change. Closing stops the VM but preserves the disk and Docker volumes. Save work first. Context deletion has separate, stricter checks.

Contexts require a nonempty, distinct set of repository roots directly under the configured workspace root. Each member must be a physical child of its declared root, with a matching Git registration in `.bare`. Zipline validates the entire snapshot before starting context sync or management. A default branch such as `releases/main` keeps its Git name and is cloned into `releases-main`. Existing nested layouts aren't migrated automatically.

- If validation fails, check the declared paths and `bash -p ~/.local/lib/zipline/vm-paths.sh worktree /absolute/path/to/member` on the host. Restore missing worktrees or the last known-good manifest before retrying. Do not delete the checkout to repair metadata.
- Membership edits reject stale selections and custom `AGENTS.md` files. Keep custom instructions separately. The manifest is published last. An interrupted edit may leave prepared worktrees, temporary files or out-of-date generated instructions; inspect `.zipline.json` as the membership authority. A failed save never rolls back live worktree edits. Archive/restore only changes visibility and automatic selection, not existing mounts.

### Ordinary directory checks

Use **Enter** for a writable development directory below `~/workspaces/` or `~/go/src/`. This enables the Pi profile and inference broker for the entire guest. Use Enter for registered worktrees and contexts.

For an ordinary directory or standalone Git checkout, `zl --no-agent DIRECTORY` opens a sandbox without the managed Pi resources, agent pane or inference bridge. It refuses Host mode. Agent-on and agent-off are different disk identities: no files, model history or network grants transfer between them. Close a conflicting session first. This flag does not disable other programs installed in the guest.

The launcher rejects unsafe paths, nested repositories, mount points, hard-linked files, sockets, FIFOs and devices. It checks common relocated host profiles and tools. This is not a secret scanner. Inspect hidden files before confirming a plain directory copy. Use committed history for a standalone Git checkout.

## One VM per workspace

Sandbox runs Pi, Neovim, shells, splits, builds and development servers in **one Linux VM with a persistent native ext4 disk**. No host checkout mount, host Docker socket, SSH agent or shared home. The guest is one trust domain. All guest processes can become root, modify tools and history, and use the inference broker when the agent is enabled. The host keeps provider credentials. Treat everything on disk and every export as untrusted, including Git metadata.

### Try it

On Linux x86_64 with KVM, QEMU (`qemu-system-x86` on Arch), the managed Node installation and a systemd user manager, run `bash bin/.local/lib/zipline/vm.sh install` once from these dotfiles. This builds a development image online before any workspace code runs. Reload tmux (`prefix r`), then:

```bash
zipline
```

Choose a **new** session. **Host is still unsandboxed**. Direct launches also default to a sandboxed VM. Remove old backend and network settings from your shell and Zipline configuration. Session rows reconnect in the original mode. A different mode requires closing and recreating the session.

- First open requires a clean Git worktree with at least one commit. Zipline imports the checked-out branch and its reachable history via a local bundle. If you have staged, unstaged or non-ignored untracked files, commit or stash them first, or choose a fresh branch. Zipline never stashes or resets your work. Ignored files and repository-local Git configuration are not copied. Only [selected global Git preferences](#git-in-the-vm) are imported. For registered GitHub worktrees Zipline sets up a credential-free HTTPS `origin`. Secrets in committed files or history are visible to the guest. A plain non-Git development directory is copied once after confirmation, including hidden files: check for secrets first. Zipline refuses nested `.git`, `.ssh`, `.aws`, `.gnupg` and `.kube` metadata, but does not scan for secrets like `.env` values. Ordinary directory mode accepts only writable development directories and enables the agent by default. A context imports its manifest, instructions and member branches.
- Subsequent opens use the disk, **not the host checkout**. There is no automatic synchronization or merge in either direction. `zipline sync` still operates on host checkouts only. Use Git inside the VM. Keep the original host workspace paths registered for reopening. Changing context membership selects a different disk, not a migration. A worktree opened alone and as part of a context can have independent histories. When a fresh import overlaps an existing disk, Zipline lists its ID and asks before creating another. Returning to an existing membership reopens that disk. Branch, origin and source directory identity changes stop an existing disk from reopening silently.
- The VM ships with Alpine, Zsh, Neovim/Vim, Git, Node/npm/pnpm, Go, Python, build tools and Pi. Alpine uses musl; some glibc binaries need alternatives. New disks include Docker Engine, Buildx and Compose inside the guest. Host credentials, host Pi sessions and desktop clipboard reads are not available. The only desktop browser integration is [GitHub navigation](#browser-access).
- Guest localhost is shared across all panes. [Forward a dev server](#browser-access) without enabling outbound web access. Pi's broker is a separate inference channel when enabled.
- One transient `zipline-vm-<key>.service` per disk starts automatically (4 vCPUs, 6 GiB guest RAM, 32 GiB sparse disk). A failed launch never retries on the host. Check `journalctl --user -u 'zipline-vm-*'` for diagnostics.

### Guest development profile

**Open Zipline with Ctrl-F or `zl` to refresh personal dotfiles.** Once per picker opening, Zipline asks each running workspace VM in the launching tmux server to check for changes in the background. No watcher, web grant or restart is needed. New shells and editors use the updated files after the check completes. Existing processes are not restarted or instructed to reload. For Zsh, `exec zsh` starts a fresh shell in place.

Zipline stages changed files in the guest and checks Zsh syntax with `zsh -nf` and Lua syntax with Neovim's `loadfile`. These checks do not catch missing commands, plugin errors or incorrect behavior. A valid configuration replaces the active read-only copy in one switch. On failure the previous copy stays active and the VM row shows a warning. Fix the host files and reopen the picker to retry. For details use `journalctl --user -u 'zipline-vm-ID*' -n 40` with the disk ID from `zl vm-list`.

`bash bin/.local/lib/zipline/vm.sh install` builds the software bundle in a disposable online VM if needed. A separate offline VM installs it on a clean base and expands the filesystem once. New workspaces copy that prepared template, not the online builder. Current personal configuration, Pi resources and project files are applied per workspace, not added to the shared template. Docker, workspace setup and Pi initialization run in parallel; Zipline waits for all required tasks before declaring the VM ready.

The guest tracks separate SHA-256 digests for software and configuration. At boot, dotfile changes replace only the validated configuration, not Node, pnpm, plugins or other software. A missing or changed software installation still triggers offline installation. Older generation-2 workspaces without separate digests do this once on their next boot. No disk reset is needed. To pick up new software or Pi resources, save your work, close the session with **Ctrl-X** and reopen it. Detaching or opening another pane does not reboot the VM.

The runtime keeps `dev-v2.ext4` (clean base), `profile-v2.tar.gz` (offline updates) and `ready-v2.ext4` (preinstalled 32 GiB sparse template). To regenerate just the template from the existing bundle without downloads, run `bash bin/.local/lib/zipline/vm.sh prepare-template`. This replaces the template only after the offline VM has shut down successfully. It never replaces a workspace disk.

Zipline copies current working files from the dotfiles repository, including uncommitted edits: `zsh/.zshrc`, `personal/.config/personal/alias`, the VM Zsh entry point and prompt wrapper, and Neovim's `init.lua` and Lua modules under `lua/` and `lsp/` (except the Copilot module). For Powerlevel10k, Zipline reads `zsh/.p10k.zsh` directly, the Stow source of `~/.p10k.zsh`. A standalone regular file at `~/.p10k.zsh` takes precedence; other symlink targets are never imported. The VM uses that theme, follows local context visibility instead of displaying `root@(none)`, and disables instant prompt and the gitstatus binary download. Keep secrets out of these files: they are visible to guest processes. No home directory mount, host login profile or arbitrary symlink targets. The VM uses the workspace-specific branches of your config. Pi preferences, skills and approved extensions are handled [separately](#pi-in-the-vm).

To force a reinstall for troubleshooting, use a host shell with the workspace stopped:

```bash
zl vm-list                  # close the session and wait for stopped
zl vm-profile ID            # apply on next open; repeat before opening to cancel
```

On each VM launch Zipline checks the software build scripts, Node and pnpm versions, plugin sources and host `lazy-lock.json` pins, `nvim/.config/nvim/parsers.txt` and parser names installed by the host's nvim-treesitter. Changed inputs trigger one shared rebuild before boot, including the first launch after upgrading from a bundle without a fingerprint. Concurrent launches wait for the same build. This can take several minutes and needs network access in the disposable builder. A failed update keeps the previous bundle and retries on the next launch. Ordinary configuration edits don't trigger a build. `bash bin/.local/lib/zipline/vm.sh build-profile` remains available to force a rebuild.

The builder uses **committed** Neovim, Zsh and alias files as its baseline, with current plugin pins and parser names. It compiles and loads the selected parsers using the locked nvim-treesitter metadata. Known plugin sources are listed in `bin/.local/lib/zipline/profile/plugins`; newly locked plugins with standard HTTPS GitHub origins are downloaded in the builder. Copilot and the disabled Mason LSP and workspace diagnostics plugins are excluded. Pinned plugin and theme source can come from local Git objects or the builder's downloads. Neither host plugin working trees nor compiled host binaries are installed. Alpine packages follow the image's distribution repositories. Edit personal configuration **on the host**. Zipline replaces the managed `/opt/workspace` tree without merging guest edits and mounts that guest-local copy read-only for the session. Guest `/root/.zshrc`, `/root/.zshrc.local` and `/root/.config/nvim` are not deleted or sourced. History, caches and projects remain writable. The read-only mount prevents accidental writes even from root shells; it is not a boundary against guest root deliberately changing mounts.

**Neovim clipboard:** Select text and press **Space y**, or use **Space y** followed by a motion or **Space Y** in normal mode. The `+` and `*` registers copy UTF-8 text (up to 1 MiB) to the host Wayland clipboard through a write-only hook. Paste from the host with **Ctrl+Shift+V** in insert mode, not `"+p`. No guest process can read the host clipboard through the hook, but **any process in an attached workspace VM can overwrite it**. Review pasted commands before running them. Close and reopen older sessions once to enable copying.

The guest includes Powerlevel10k, Git aliases, autosuggestions, fzf and persistent shell history. Neovim uses the personal mappings, colors, completion and plugins, with parsers compiled for Alpine, TypeScript, CSS, ESLint, Tailwind, Go and Lua language servers and Prettier. No automatic Mason downloads. Other language servers and desktop integrations may still need setup. If automatic staging fails on an existing disk, Zipline logs the failure, keeps the previous setup and retries next boot. A failed forced refresh can be cancelled with `zl vm-profile ID` on the stopped disk.

### Node and pnpm in the VM

Zipline panes select project versions offline. No `nvm use`, shell hook, host Node installation or web grant is required. `node`, `npm` and `npx` look for the nearest `.nvmrc` or `.node-version` when invoked, preferring `.nvmrc` in the same directory. Use a numeric version such as `22.21.1`, `v24.22.0`, `22` or `24.22`. Partial versions select the last matching entry in the bundle. An unsupported pin reports an error instead of silently running the wrong Node. An unpinned directory uses the VM system runtime. Pi itself runs on the system runtime; its Bash tools and Neovim jobs use project selection.

| Node supplied for projects | Bundled npm | Tested `package.json` pin |
|---|---|---|
| 22.21.1 | 10.9.4 | `"packageManager": "pnpm@10.20.0"` |
| 24.22.0 | 11.19.1 | `"packageManager": "pnpm@12.14.0"` |

Node and pnpm are selected independently. Corepack reads `packageManager` for pnpm and uses the read-only guest cache. Unpinned pnpm defaults to 12.14.0. Corepack downloads and automatic changes to `package.json` are disabled. This does **not** cache project dependencies: use Ctrl-E for registry access when needed. `engines` ranges and nvm aliases such as `lts/*` do not select a runtime. Docker images use their own tools.

To add a release, update [the Node manifest](../bin/.local/lib/zipline/profile/node.versions) with the version and SHA-256 of the Node.js unofficial builds `linux-x64-musl.tar.gz` archive, or [the pnpm list](../arch/pnpm.versions). Close and reopen the workspace to build and install the updated profile automatically. Changing a project pin to an already bundled version takes effect on the next command.

### Pi in the VM

Use `/login` **on the host only**. The default Pi pane, **tmux prefix then Ctrl-P** and `pi` in a Zipline guest shell use the broker without needing a web grant. Chats are stored on that workspace disk; use `/resume` after reopening. An agent-off directory gets neither the profile nor the model broker. In an enabled VM **all guest processes can use model inference**, even without web access. The broker is not a per-workspace spending limit.

On boot Zipline copies selected scalar preferences (including model, provider, thinking level, theme and TUI mode), global `AGENTS.md`, the installed Zipline, Mentor and plan-mode extensions, and automatically discovered skills from `~/.pi/agent/skills` and `~/.agents/skills`. Add a skill there and reopen the VM; no per-skill approval or rebuild is needed. Zipline copies `SKILL.md` bundles, common text and script resources, and top-level Markdown skills. Keep secrets out of those directories. Hidden files, `node_modules` and arbitrary symlink targets are excluded. Invoke `teach` explicitly with `/skill:teach <topic>`; it opts out of automatic model selection. Extension and preference allowlists remain in `bin/.local/lib/zipline/vm-pi.mts`. These resources are visible to the whole guest. Login data, provider configuration, trust decisions, arbitrary npm packages and host conversations are not copied. Host preferences replace corresponding guest values on boot, including removing previously imported keys that were removed on the host. Pi's settings file stays writable during the session, and unrelated guest settings and conversations persist. The managed skills, extensions, instructions and launcher are guest-local read-only copies refreshed at VM boot, independent of `zl vm-profile`.

Install `stow --no-folding pi` and reload tmux with **prefix r**, then close and reopen any pre-upgrade VM. For Zipline-managed Pi panes, **○** means working and **●** means an unread response or prompt. Focusing that pane clears its unread mark. The host chooses the pane; a guest FIFO carries only idle, working or unread state, never a tmux target or command. Guest processes can spoof these indicators. Shell-launched Pi uses the same profile but does not register an indicator.

### Live network permissions

1. Run the command in the guest. An HTTP(S) request blocked by Zipline gets a 403.
2. In the VM session press **Ctrl-F**, then **Ctrl-E**. For a different VM, highlight its **running session**, not the directory, before pressing **Ctrl-E**. Older sessions started before this feature need to be closed and reopened once; no rebuild is required.
3. Select a blocked entry, or choose **Add exact origin** (e.g. `https://registry.npmjs.org`). Bare hostnames mean HTTPS. Confirm **Allow until VM stops** or **Always allow for this workspace**. Detaching does not stop a VM. **Ctrl-R** refreshes the list. **Esc** goes back.
4. Retry the command. Requests aren't replayed automatically. Select an allowed row to revoke future requests. A redirect or download from another origin may require another grant.

The host keeps the last 64 distinct blocked destinations in memory per boot, with the last method, UTC time and count, not URL paths, queries, headers or bodies. Git endpoints for the registered worktrees appear as GitHub grants instead. Other HTTP errors, DNS failures, raw TCP/UDP and WebSocket attempts aren't captured by this menu. Hosts are guest-supplied: verify spelling and ownership before granting. A blocked request is not a recommendation.

Grants apply to **all guest processes**, including dependencies, containers and Pi. An origin allows every path and HTTP method for that scheme, hostname and port, not subdomains. The broad web grant allows mediated public HTTP(S), **not** host GitHub credentials. GitHub access is separate. Any allowed destination can provide a data transfer channel. Revocation doesn't recall sent data, cancel in-flight requests or undo downloads.

Guest DNS is synthetic. Gondolin 0.15 can start a host lookup **before** an HTTP request hook runs. Zipline therefore sets a second, native hostname list before boot. With no web or origin grants it starts empty. An exact grant permits DNS for that hostname; scheme and port are still checked separately for HTTP. Broad web access permits hostname lookups. Scoped Git requests use a separate host transport. Zipline waits for native acknowledgment when changing the list; if the update fails or times out, it stops the VM rather than leave stale DNS permission. Close and reopen sessions started before this fix to pick it up. Requalify `policy_update` when upgrading Gondolin.

The host picker talks to the controller over a per-launch Unix socket outside the guest. Saved grants live alongside the disk in `root.ext4.network.json`, tied to host source identities. Disk reset clears them and disk backups don't include them. Gondolin's HTTP hooks enforce the allowlist and internal IP filtering. To support live grants the workspace controller itself now has host networking, **not** a private network namespace. Recovery VMs retain the private namespace and deny web requests. Outbound guest WebSockets are disabled.

### Browser access

In a GitHub workspace, Neovim's `:GBrowse` opens the link in the host's default browser. Close and reopen existing VM sessions once to enable it. No image rebuild or network grant is needed. Guest `xdg-open` sends the URL to a Gondolin hook, not a listening host port. The hook accepts only HTTPS GitHub repository and code links for the workspace's registered repositories, at most once every two seconds per VM. **Any guest process** can trigger these navigations, not just Neovim. The browser uses your host login, and URL paths can carry guest data to GitHub. The guest does not receive the page or browser credentials.

1. Start the dev server in the VM. For Docker, publish the container port to guest localhost first.
2. Press **Ctrl-F**, then **Ctrl-E** in that session. Select **Forward dev server**, enter the guest HTTP port (1024-65535), and confirm. The same workstation port must be free. You can forward several ports.
3. Open the displayed URL manually, for example `http://127.0.0.1:3000`. If needed, configure hot reload to use the same origin.
4. Select the URL in the menu to stop forwarding and disconnect clients. Forwards survive detach but never a VM shutdown. `ZIPLINE_SANDBOX_FORWARD=3000 zipline` requests one on startup. Neither method grants outbound access.

To copy the URL with these tmux bindings, press `prefix [` to enter copy mode, move to the first character, press `v`, select through the last character and press `y`. Use `prefix ]` to paste into a pane (enter insert mode first in Neovim). Desktop paste depends on terminal clipboard support. Otherwise type the address in your browser. Check the address before opening it. The guest cannot launch arbitrary URLs. tmux's `set-clipboard external` lets tmux copy but rejects application clipboard writes through the terminal.

The default gateway listens on IPv4 loopback. An explicit LAN grant instead binds one private IPv4 address. Both forward HTTP and WebSockets, not HTTPS, arbitrary TCP or LAN discovery. It checks Host and browser Origin, but local programs can still connect. Treat guest pages as untrusted: use a separate browser profile without personal sessions or secrets. Cookies on loopback can be shared across ports. The guest cannot pick a host port or open a browser automatically.

Reopen older VM sessions once for live forwarding. No disk reset or profile refresh is required.

### Phone access over Wi-Fi

Reopen VMs started before LAN support once (Ctrl-X, then launch again). In Ctrl-F → Ctrl-E choose **Forward dev server to local network (LAN)** and enter the guest port, or select a loopback forward and **Switch to local network (LAN)**. Choose the workstation's Wi-Fi address and confirm on a trusted network. Use the displayed `http://IP:PORT` address on the phone, not `localhost` or the VM IP. Switching replaces the old listener and disconnects clients. Select the `[LAN]` row to stop forwarding or switch back to loopback. Session-only; no additional outbound permission, firewall changes or automatic discovery.

**Anyone on that subnet can access the forwarded port**, including a replacement service. No authentication or encryption is added. Only directly connected private IPv4 subnets are offered; the gateway checks the socket peer, Host and browser Origin. Address loss is monitored, but a different Wi-Fi network can reuse an address. Revoke before switching networks. Guest code running on a phone uses the phone's privileges, not VM isolation. Use a trusted app and test device.

### Expo and Metro

For a physical device on the same trusted Wi-Fi, use the LAN option above for port **8081**. Open `http://IP:8081/status` on the phone; expect `packager-status:running`. Then enter `http://IP:8081` manually in the matching development build. The gateway preserves the validated Host so Metro can advertise the correct bundle URL. A QR code printed inside the VM may still show the VM address. For that workflow, restart Metro with `REACT_NATIVE_PACKAGER_HOSTNAME=IP` (replace `IP` with the selected workstation address), e.g. `REACT_NATIVE_PACKAGER_HOSTNAME=192.168.1.42 pnpm exec expo start --dev-client --port 8081`. Remove the override when switching back to loopback. If `/status` fails, check the selected address, workstation firewall and Wi-Fi client isolation. No broad web grant is needed.

After installing dependencies, run `EXPO_OFFLINE=1 ./node_modules/.bin/expo start --localhost --port 8081` in the VM. Use `--go` for a compatible Expo Go project or `--dev-client` for a matching development build. Expo SDK 54 rejects combining the `--offline` and `--localhost` flags. Forward port 8081 with Ctrl-F then Ctrl-E. The gateway waits up to 60 seconds for response headers so a cold bundle can compile. On the host, `curl http://127.0.0.1:8081/status` should return `packager-status:running`.

`bash tests/zipline-vm.sh --metro` checks an SDK 54 Android manifest, a cold bundle and a WebSocket update after a guest Neovim edit. Only npm installation gets outbound access. The protocol client does not execute the bundle or test a native device.

**Optional Android USB or emulator workflow:** use a disposable test device with a compatible app installed. On the host, select its serial with `adb devices` and use `adb -s SERIAL reverse --no-rebind tcp:8081 tcp:8081`. Open `exp://127.0.0.1:8081` in compatible Expo Go, or use the matching local server in a development build. Edit a component and check Fast Refresh. Remove the reverse mapping with `adb -s SERIAL reverse --remove tcp:8081` before stopping forwarding so the device cannot reach a later service on that port. No guest adb socket, USB passthrough, LAN discovery or public tunnel. The app runs outside the VM and can access the device's data and network; only run trusted code.

### Git in the VM

Use normal Git commands in the guest. `git add` and `git commit` work offline. For fetch, pull and push, sign in to `gh` on the **host** (`gh auth login --hostname github.com` if needed), then enable the repository's **GitHub** grant with Ctrl-E on the running VM. No restart is needed. No export, approval prompt or host Git window is needed.

```bash
git add -p
git commit -m 'Fix the schedule'
git push
# Later, to bring in upstream changes:
git pull --rebase
```

The grant is for the registered **host** worktree's GitHub `origin` and checked-out branch at launch. Zipline recognizes standard `git@github.com:owner/repo.git`, `ssh://git@github.com/owner/repo.git` and `https://github.com/owner/repo.git` origins. A context grants each member. Ordinary directory imports do not get GitHub authentication. The guest gets an HTTPS remote and tracking config if `origin` is missing. Changing guest `HEAD` or `origin` cannot expand access. Start another Zipline worktree for a different push destination.

**Identity and display:** Zipline reads `~/.gitconfig` (regular file or the trusted Stow link to `git/.gitconfig`) without following includes. It imports `user.name`, `user.email`, `push.autoSetupRemote`, `branch.autoSetupMerge`, `merge.conflictStyle`, `pull.ff`, `delta.navigate` and `delta.dark`. The only accepted command values are exactly `core.pager = delta` and `interactive.diffFilter = delta --color-only`, using the guest's own Delta and less. No host helpers, hooks, keys, aliases, URL rewrites, authentication headers or other commands are copied. Your identity is visible to guest processes and appears on new commits, not earlier ones.

These are read-only guest system defaults refreshed at boot and when you open Zipline. Existing guest global or repository settings can override them. Check `git var GIT_AUTHOR_IDENT`, `git config --show-origin --get user.email` and `git var GIT_PAGER` in the guest. Without imported identity, the image fallback is `Zipline <workspace@localhost>`. Older bundles without Delta skip the two command settings; rebuild the profile and reopen the workspace for Delta support.

**Every process in a VM with GitHub access, including Pi and dependencies, can read the granted repositories and publish arbitrary commits to the allowed branches.** Opening `main` grants pushes to `main`. Configure GitHub protections for reviews, force pushes and privileged workflows. Zipline checks a single branch update, not commit authorship, content or ancestry. Tags, deletions, multiple updates in one push, signed push certificates, push options and LFS authentication are not supported. Ordinary signed commits are separate from signed push certificates. Gondolin's HTTP body limits apply.

Only the host authenticates exact Git smart-HTTPS requests. No credential helper, GitHub API token, user SSH key or agent socket is given to the guest. Other web traffic needs its own grant and never receives those credentials. The policy cannot restrict independent credentials you supply to the guest yourself. Never put secrets into the guest.

### VM lifetime

Every Zipline VM belongs to one tmux session on the launching server. The picker refreshes live, including sessions created after the picker opened. Other rows need not have VMs. Image builds and offline recovery have temporary `zipline-build-*` and `zipline-recovery-*` sessions. They disappear on completion; Ctrl-X cancels them. The picker lists sessions on its own tmux server, not other servers or unrelated QEMU processes.

Detaching, switching or renaming keeps a VM running. Ctrl-X, `tmux kill-session`, removing the last window or stopping the server ends ownership. A supervisor checks the socket, session ID and unique launch token once a second, starting before guest boot. Recreating a session with the same name cannot inherit the VM. Shutdown allows Docker to stop and flush; the disk can stay busy briefly after the row disappears. There is no idle keep-alive. Wait for `zipline vm-list` to show `stopped` before reopening.

### Docker in the workspace VM

Gondolin runs QEMU's microvm machine with KVM acceleration and the matching stock Alpine kernel and modules. The controller requires `/usr/bin/qemu-system-x86_64` from the system package. Docker starts with the workspace, uses guest cgroup v2 and overlayfs, and stops with the VM. A published port is on **guest** localhost. Use [browser access](#browser-access) to forward a guest HTTP port without a restart.

Check `docker info`, `docker compose version` and `/var/log/dockerd.log`. Images, build caches and volumes consume the same disk as your work. Check `df -h /` and `docker system df`; don't prune volumes containing data you need. The Probable Pitcher Compose test used about 10 GiB on the guest disk and reached the 8 GiB host service limit including filesystem cache, without an OOM kill. Budget for each concurrent workspace.

Use Ctrl-F then Ctrl-E to grant the required origins or temporary web access for pulls and online builds. Run ordinary `docker compose up --build`, `docker build` or local `docker buildx build` commands. Revoke the grant when done. Offline, run cached images with `docker compose up --no-build --pull never`. The CA enables verification, not network access. A 403 from Zipline means check the blocked requests list, not the trust store.

Gondolin mediates HTTPS. A [guest-only runc adapter](../bin/.local/lib/zipline/vm-docker-runc.py) on the daemon's PATH mounts the guest's public CA bundle read-only at `/dev/zipline-ca.crt` for Docker's local BuildKit steps and containers. It sets trust defaults for OpenSSL, Node, Git, curl and Requests, including `docker exec`, without replacing explicit environment values. Strict Turbo can drop those variables. For build steps with `NEXT_*` variables and no explicit `SSL_CERT_FILE`, the adapter also temporarily covers an existing `/etc/ssl/certs/ca-certificates.crt` with the read-only bundle for Turbopack. This can conflict with updates to that file or custom roots.

The adapter doesn't edit Dockerfiles, disable verification or install certificates in images. A build can still deliberately copy or embed a mounted file. Don't distribute the VM CA. Use `docker run --rm -e ZIPLINE_DOCKER_CA=off ...` to check an image without the extra trust. Clients using private trust stores, certificate pinning or stripped environments may need their own configuration. Remote builders, other runtimes and containers without a `/dev` tmpfs are outside this integration. Recheck the OCI invocation formats after Docker, BuildKit or containerd upgrades.

Run `bash tests/zipline-vm.sh --docker` for an online build and offline restart. `bash tests/zipline-vm.sh --pitcher "$HOME/workspaces/probable-pitcher/main"` exercises a disposable copy of committed HEAD with dummy settings and host loopback port 3000. Review the commit for secrets before running. The test builds the original Dockerfiles through Compose inside the guest.

### Image compatibility and disk management

If launch fails, the Ctrl-F window keeps the diagnostic visible until you press Enter. Failed setup removes the new session, not the workspace disk. Zipline never retries in Host mode. For a controller startup failure, use the displayed `journalctl --user -u ... -n 25` command from a host shell.

**Ctrl-X** closes a session and keeps its disk. **Ctrl-Alt-X** on a running workspace VM asks to close it, then waits for shutdown and offers **Back up and delete**, **Delete without backup**, or cancel. Save editor buffers first. Cancelling the second prompt keeps the disk but leaves the session closed. If the picker belongs to that VM, the confirmation runs in a temporary host tmux session. If your terminal does not send Ctrl-Alt-X, close normally and use `zipline vm-reset ID` on the host. Deleting discards saved network grants but leaves the host checkout and existing backups alone. Nothing is recreated until you next launch that workspace.

**Ctrl-R** in the main picker reviews stopped disks unused for over 30 days, excluding the 15 most recent disks. The picker caches a count and allocated space estimate for a day; review recomputes eligibility and checks the selected disk again under lock. Select one at a time. Nothing is automatically deleted. Allocated space can include shared blocks. No background service runs.

On graceful shutdown, the guest reports changed or untracked paths, stashes and commits reachable from HEAD, local branches or tags but not cached remote-tracking refs, summed across registered repositories. No fetch or host filesystem mount is involved. Missing remote refs mean publication is unknown. A stale, failed or absent check shows **Git unknown**. This is a guest-reported snapshot, not proof of backup. It can miss ignored files, other directories, unsaved buffers, changes during shutdown, Docker data and Pi conversations. Back up first if unsure. A session launched before this feature may need a reopen and graceful close to get a snapshot.

Killing a session stops the VM, not its persistent disk. Run these commands on the **host**. `vm-backup`, `vm-reset` and `vm-restore` offer a picker when no ID is given. `vm-list` shows the host branch at import, disk modification time and allocated space; it does not read the guest's current Git branch. A host branch change or a replaced source directory blocks reopening once the source identity is recorded.

```bash
zipline vm-list                  # disk ID, state, generation, compatibility, workspace
zipline vm-backup ID             # full sparse copy of a stopped VM and its metadata
zipline vm-backups               # list full-disk backups and their IDs
zipline vm-restore BACKUP-ID     # verify and restore without overwriting a disk
zipline vm-reset ID              # delete a stopped VM disk after confirmation
(umask 077; zipline vm-recover ID > recovered.tar)  # stopped disk or backup ID
```

Existing compatible disks can reopen even when the base template is missing. On launch, Zipline checks disk length and the ext4 signature, not filesystem integrity. It can finish an interrupted final rename after a synced import. Missing disks with retained metadata are listed as `missing`, not silently recreated. Never mount the image on the host.

If only the metadata remains, `zipline vm-restore BACKUP-ID` checks the backup first, then requires `RESTORE <12-character disk ID>` in a terminal. The previous metadata is archived under `.orphan.*/origin.json` in the disk directory. Restore refuses existing disks and pending imports or publications. If `vm-list` reports `publishing` without metadata, preserve the `.initializing` file and investigate before taking further action.

Generation 2 is the first versioned template (QEMU and Docker). Older disks with no generation show `unknown`. On reopening an incompatible disk, Zipline refuses to boot it. Select **B** to back up and delete, **D** to delete without backup, or **Esc/Enter** to cancel. Both destructive choices require typing `DELETE <12-character ID>` exactly. Noninteractive launches never reset. A failed backup stops the reset. Rebuild starts from the current host workspace, **not** the previous disk. Any guest-only commits, edits, Pi history and volumes are lost without a backup. Back up before closing out a project; `vm-export` below is available while the old session is still running.

Backups live outside the workspace in `~/.local/state/sandbox/vm-backups/<key>.<suffix>/`. They may contain secrets; they are not off-machine backups. An incomplete `.partial` directory is not a usable backup. New backups include checksums for the disk and metadata. A verified restore requires a compatible generation, never overwrites existing work and retains the backup. The checksum detects corruption, not malicious changes. A backup preserves the old generation, not a migration to the new one. Do not change generation metadata to bypass the check.

For a missing host checkout, `vm-recover` boots a **disposable copy** with no broker, external network, or Docker startup, and streams the original guest workspace paths including `.git` to an untrusted tar archive. This can also try an older, unsealed backup with intact metadata if the guest still boots. It is not a filesystem repair tool. Discard partial output on failure or cancellation. Use the full backup, not this tar file, to preserve Pi state and Docker volumes.

For an incompatible image change, bump `image.generation` in `bin/.local/lib/zipline/runtime.json`, run `bash bin/.local/lib/zipline/vm.sh install` to build the matching template, and check `zipline vm-list` for affected disks. Do not bump for host-only launcher changes. Building a template does not modify running sessions or existing disks.

### Export and backup

After saving and stopping writers, run on the **host**, replacing `NAME` with the running tmux session name:

```bash
(umask 077; zipline vm-export NAME > review.tar)
```

This is a live tar stream, not an atomic snapshot. It includes the workspace trees, `.git`, dependencies, untracked files and potentially secrets. Do not extract it over your checkout, trust its paths or run Git against its metadata on the host. Inspect it in isolation and transfer reviewed changes only. Keep backups: losing the disk loses unexported work.

`tmux show-options -v -t NAME @zipline-vm` prints the disk key. Each disk has a host-side `root.ext4.origin.json` recording the original scope and image generation. Close the session and wait for `vm-list` to show `stopped` before using `vm-backup` or `vm-reset`. Never mount guest filesystems on the host. Removing the runtime or rebuilding the template does not update existing disks. `bash tests/zipline-vm.sh` tests native file events, locking, host isolation, export and reopen on a temporary workspace.

## Additional Pi windows

In an agent-enabled VM press **tmux prefix then Ctrl-P** for another Pi window sharing the same guest, files and permissions. Type `/resume` to continue a conversation. `prefix p` still selects the previous window.

### Zipline host Git

**All three modes:** Zipline manages repositories on the host. Branch selection, context setup, sync and deletion checks can fetch `origin`. These settings apply to Zipline commands only, not to Git you run yourself.

- **Private repositories:** use an SSH URL and your normal trusted SSH setup. Clone and fetch permit SSH, HTTPS and trusted local repositories, subject to host protocol restrictions. Git credential helpers, Git password prompts and custom transport protocols are disabled. Use public HTTPS without embedded credentials. SSH authentication and GitHub CLI picker authentication are separate and still run on the host.
- **Local operations:** no Git transport, lazy object fetching or recursive submodule fetch. Zipline ignores inherited repository/index locations and replacement refs, skips pagers and optional index refreshes, and suppresses file hooks, configured checkout/merge/index/ref hooks and filesystem monitoring. Use full clones. Review unusual history before sync or cleanup.
- **Checkout and fast-forward:** Zipline checks incoming trees for submodules and filter attributes, including Git LFS without an installed driver. It refuses those checkouts rather than attempting to populate them. A globally configured but unused standard filter is fine. Live configured clean/smudge/process drivers are overridden for checkout checks and writes. Dirty, active or unverifiable checkouts are not automatically advanced. Status and cleanup refuse submodules, unresolved entries and index flags that can hide edits (`assume-unchanged`, `skip-worktree`). A fetch may already have updated remote-tracking refs.
- **If refused:** keep the checkout. Check the warning, `git ls-files -v`, attributes, `.gitmodules` and configuration before using trusted host Git. Save hidden edits before changing index flags. For required filters, submodules, credential helpers or missing objects, perform the operation manually after review. There is no automatic less-restricted retry or global configuration to undo. Reopen an existing checkout without asking Zipline to manage its unsupported operations. If reverting the tooling, restore the reviewed Zipline scripts and libraries together, not the worktree.

This is not process isolation. Trust the Git installation, host environment, repository metadata, includes, remotes and SSH configuration. Other programs (including SSH proxy commands) can access host resources independently of Git's transport policy. Preflight is not atomic with writes: avoid concurrent configuration, ref or checkout changes during management. Do not use Zipline to manage untrusted repositories.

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

See [installation and recovery](sandbox-recovery.md#reinstall-order-on-arch). Run `sandbox doctor` in a trusted host terminal to check paths, KVM, distro QEMU, installed tools, VM template, broker and managed Pi versions. It does not boot a VM or authenticate. `sandbox` no longer accepts workload commands. Use `zipline DIRECTORY` and run commands in its shell.

### Verification

From the trusted dotfiles root run `bash tests/verify-sandbox.sh`. `--portable` checks scripts, policies, extensions and mock providers without requiring KVM. `--host` exercises installed services, the picker, disposable VMs, network controls, Docker and recovery. See [upgrade checks](sandbox-recovery.md#upgrade-pressure-tests) and the [migration record](workspace-vm-plan.md).
