# .dotfiles

## Arch bootstrap

**Ansible is the primary workstation installer.** From `~/ansible`, preview with `ansible-playbook local.yml --tags dotfiles --check -K`. It reads the effective Arch package list from `./install --list-packages` and calls `./stowdirs --apply` on a real run. The [recovery guide](docs/sandbox-recovery.md#reinstall-order-on-arch) explains the division of responsibilities.

For standalone recovery without Ansible, run as your own user from a trusted `~/.dotfiles` clone:

```sh
./install --packages   # check the Arch manifest against local packages
./install              # preview sandbox and development links
```

Both commands are previews. Append `--apply` to the step you want to perform. `./stowdirs` previews the larger desktop and Git selection. Review the [reinstall order](docs/sandbox-recovery.md#reinstall-order-on-arch) for managed runtimes, optional profiles and broker activation. Neither command unstows existing packages or adopts conflicting files.

## Updating the workstation

After pulling these changes into your trusted host checkout on `main`, run once:

```sh
cd ~/.dotfiles
./stowdirs                 # review the desktop selection and stale links
./stowdirs --apply         # installs dotfiles-update in ~/.local/scripts
git config --local core.hooksPath .githooks
```

The last command is optional. It replaces Git's hook directory for this clone (including linked worktrees), so check for existing hooks first. On `main`, a successful fast-forward or merge now runs `./stowdirs --apply`. A rebase or an already-up-to-date pull does not trigger `post-merge`. Git cannot undo a merge if Stow fails.

Run **`dotfiles-update`** from anywhere to fast-forward `${DOTFILES:-$HOME/.dotfiles}` on `main` and synchronize once, even if already up to date or the hook is disabled. This command reports sync failures. Resolve conflicts manually and rerun it. For a custom package selection, export `STOW_FOLDERS` in the host shell for both update paths.

Both installers preview stale links and remove them on `--apply` after Stow succeeds. Cleanup checks deletions (including old names) in the available Git history of selected packages. Only dangling links at the matching home path pointing back to that exact missing source qualify. Untracked deletions, history missing from shallow clones, and empty directories are not cleaned up.

## Sandbox

Zipline defaults to one [persistent workspace VM](docs/sandbox.md#one-vm-per-workspace) per sandboxed tmux session. Install `bin`, `tmux`, `pi-broker` and QEMU/KVM, then run `bash bin/.local/lib/zipline/vm.sh install`. The picker and direct launches default to **Sandbox**. **Shift-Tab** cycles **Sandbox** (Alpine), **Host** (unsandboxed) and **Lab** (Arch). External web access starts denied except for grants you explicitly saved. VM files live on a private disk, **not** the host checkout. Use a clean committed worktree for first import. Unsupported directory policies fail closed.

**Ctrl-F → Ctrl-E** opens [network permissions](docs/sandbox.md#live-network-permissions). The picker starts with your current session selected just above the prompt. Type to rank results by closest match. Select a blocked origin or add one, allow it until shutdown or always for this workspace, then retry. Revoke from the same menu. Use normal [Git inside the VM](docs/sandbox.md#git-in-the-vm). Commit offline. Grant GitHub separately for repository reads and branch pushes via the host's GitHub CLI login. Grants apply to every guest process. Use GitHub rulesets to protect important branches. All guest processes share broker access when Pi is enabled. `sandbox doctor` checks host prerequisites. Standalone command execution has been retired.

**Ctrl-F** or `zl` checks [Git identity and Delta preferences, Zsh, `~/.p10k.zsh`, aliases and Neovim configuration](docs/sandbox.md#guest-development-profile) in the background for all running workspace VMs in that tmux server. Edit the host dotfiles, open Zipline, then start a new shell or editor. Guest copies are read-only. Older sessions need one close and reopen to enable live refresh. Software bundles and Pi resources still update at VM boot.

[Node and pnpm](docs/sandbox.md#node-and-pnpm-in-the-vm) follow `.nvmrc` or `.node-version` and the project's pnpm `packageManager` pin. Node 22.21.1 and 24.22.0 and pnpm 10.20.0 and 12.14.0 are bundled for offline use.

[Docker runs inside the VM](docs/sandbox.md#docker-in-the-workspace-vm). Its images and volumes persist on the workspace disk. For [browser access](docs/sandbox.md#browser-access), press **Ctrl-F → Ctrl-E** in the VM session, choose **Forward dev server**, and enter the guest port. HTTP and WebSockets use workstation loopback by default. For [a phone on trusted Wi-Fi](docs/sandbox.md#phone-access-over-wi-fi), explicitly choose LAN forwarding to expose that port to the selected subnet. Both stop on revocation or VM shutdown and neither grants outbound access.

Update managed Pi from an idle host terminal with `pi-update`. If you already used `pi update`, run `pi-update --sync` instead. This [synchronizes the broker and extension SDK](docs/sandbox.md#updating-pi); review and commit the dependency changes yourself.

## Zipline

`zl lab` preselects [Lab](docs/zipline-lab.md) in the same picker. Build the Arch template once with `zl lab install`. Choose a project and branch as usual. Each Lab workspace has a private disk, editable Stow-linked dotfiles and the same Ctrl-E GitHub grants as Sandbox. On a fresh Lab disk, [mapped dotfiles and Ansible worktrees](docs/zipline-lab.md#develop-your-dotfiles) become the guest's active checkouts automatically. **Ctrl-F** and **Ctrl-B** work inside guest tmux; **Ctrl-]** opens the workstation picker. **Detaching keeps inference and session grants active.**

`zipline` (`zl` in Zsh) opens directories, Git worktrees and multi-repository contexts in tmux. Run `zl help` for commands. Install the `bin` Stow package to get the launcher and [application modules](docs/zipline-architecture.md) together. Requires the managed Node 24.2+ runtime at `~/.local/bin/node` (native TypeScript, no build), Bash 4.3+, current Git, GNU awk, jq, fzf and tmux. Context management uses `flock` and Zipline's Linux worktree validation, including in Host mode. Zipline uses numeric tmux IDs rather than interpreting display names as targets. GitHub CLI is used for the repository picker and authenticated Git when explicitly granted in a VM.

In an agent-enabled sandboxed Zipline session, **prefix then Ctrl-P** opens a new sandboxed Pi window with the same directory, worktree or context. Use `/resume` in Pi to choose a saved conversation. `prefix p` always selects the previous window.

For Pi alerts, run `stow --no-folding pi` from this repo and `/reload` in existing host Pi sessions. For the [VM Pi profile](docs/sandbox.md#pi-in-the-vm), close and reopen the workspace once. Model preferences, selected skills and extensions are copied on boot, without host login data. No disk rebuild or `vm-profile` refresh is required. With tmux `focus-events on`, **○** means Pi is working and **●** marks an unseen response or interactive prompt. Focusing the Pi pane clears only the filled dot. Idle sessions have no icon. Unread sessions appear immediately after the current session when Zipline opens; dots update live without reordering the list.

For editor support and type checking, run these commands from the repo root. This development setup is optional and works before or after installing Pi:

```bash
cd pi
npm ci
npm run typecheck
```

- **Ctrl-F** or `zl`: pick a workspace. Matching tmux sessions appear first, followed by matching directories. **Ctrl-X** requests closure of the highlighted session. Check the name and ID before confirming: this stops its processes but retains the VM disk and volumes. A single idle-looking host shell can close without a prompt. Closing the current session returns you to the previous one; closing another keeps the current search. **Ctrl-N** clones a repository; **Ctrl-G** creates a context. **Shift-Tab** toggles sandbox isolation throughout both flows, including the URL, directory and branch prompts. In the context repository list, use **Tab** to select multiple repositories and **Enter** to confirm. **Ctrl-N** clones a repository and returns to the refreshed list with prior selections intact.
- **prefix P** and **prefix A** open the `probable-pitcher` and `activity-log-tracker` worktree pickers in temporary tmux windows. They request Sandbox by default. Use the main picker to choose another mode.
- `zl ./path`: open a directory directly. A bare project root opens its worktree picker.
- `zl --no-agent DIRECTORY`: open an ordinary development directory in a separate VM without the Pi profile or model broker. This is a different disk from the agent-enabled workspace.
- `zl clone`: select a cached repository, refresh with **Ctrl-R**, or enter a URL with **Ctrl-N**. Use SSH for private repositories. Zipline supports public HTTPS and trusted local repositories, not Git credential helpers, filter-dependent checkouts or submodules. See [host Git controls and recovery](docs/sandbox.md#zipline-host-git).
- `zl worktree`: select a worktree. **Ctrl-N** adds a worktree; **Ctrl-N** again creates a branch.
- **Ctrl-E** in the workspace picker: edit live VM permissions on a running VM row. Editing the current context is also available when launched from its directory or a member worktree. `zl context` manages the current or associated context, or creates one. Explicit actions: `new`, `list`, `add`, `remove`, `archive`, `restore`, `delete`. Removing a repository only removes its membership. Add a replacement before removing the last member, or archive/delete the context.
- **Archive context** or `zl context archive`: hide the directory from the workspace picker without deleting files or worktrees. Archived contexts remain in `zl context list` and still protect shared worktrees during deletion, but are not selected automatically when opening a worktree. Choose **Restore context** or run `zl context restore` to show the directory again.
- **Archive** and **Delete** warn before closing the context’s own tmux session, including all its windows. Closing it returns you to your previously viewed session (or the most recently active remaining session). Close a sandboxed context session before deleting it. Sandboxed Neovim uses a private socket, so close the editor before asking Zipline to close that session. For Host sessions, Zipline checks Neovim buffers using the standard Linux RPC sockets. If there are unsaved buffers or a check fails, the session stays open. Archive still hides the directory; Delete stops before removing files. Other editors and unsaved changes in other sessions are not checked.
- **Delete context** or `zl context delete`: after confirmation, remove Zipline’s generated files and each unshared worktree whose files are clean and whose HEAD is reachable from a freshly fetched `origin` branch. Uncommitted, untracked, or ignored files, local-only commits, or failed checks trigger a warning and keep that worktree. Git branches and unrelated files in the context directory are preserved.
- `zl sync` (host checkouts only, not VM disks): fetch and prune `origin` for the current worktree or all worktrees in the current context. Active tmux worktrees and dirty worktrees are fetch-only, even on manual sync. This includes every member of an open sandbox context, even after its editor window closes. Contexts use the matching `origin` branch; standalone sync requires a configured origin upstream. Diverged histories are not merged.

`zl context new` prompts for a directory name, repositories, then one shared branch (defaults to the directory name). Zipline reuses existing worktrees or checks out the branch in a directory with `/` replaced by `-`. Only missing branches start from the default branch. `zl context add` uses the same shared branch without prompting.

Each context stores its membership in `.zipline.json` and generates `AGENTS.md` for Pi. If a worktree belongs to multiple active contexts, open the desired context explicitly to give Pi that scope. After membership changes, recreate affected sessions to refresh grants. See [context validation and recovery](docs/sandbox.md#context-management).

Optional settings in `~/.config/zipline/config` (sourced as Bash):

```bash
ZIPLINE_WORKSPACES="$HOME/workspaces"
ZIPLINE_EDITOR=vim
ZIPLINE_AGENT=pi
ZIPLINE_SANDBOX=workspace       # false explicitly opts direct launches into Host
# ZIPLINE_SANDBOX_FORWARD=3000   # optional: VM HTTP to host loopback
ZIPLINE_ROOTS=("$HOME" "$HOME/personal" "$HOME/work" "$ZIPLINE_WORKSPACES" "$ZIPLINE_WORKSPACES/learn" "$HOME/.dotfiles")
```

Zipline respects `XDG_CONFIG_HOME` and `XDG_CACHE_HOME`. The repository cache defaults to `~/.cache/zipline/repos.json`.
