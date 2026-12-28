# .dotfiles

## Arch bootstrap

**Ansible is the primary workstation installer.** From `~/ansible`, preview with `ansible-playbook local.yml --tags dotfiles --check -K`. It reads the effective Arch package list from `./install --list-packages` and calls `./stowdirs --apply` on a real run. The [recovery guide](docs/sandbox-recovery.md#reinstall-order-on-arch) explains the division of responsibilities.

For standalone recovery without Ansible, run as your own user from a trusted `~/.dotfiles` clone:

```sh
./install --packages   # check the Arch manifest against local packages
./install              # preview sandbox and development links
```

Both commands are previews. Append `--apply` to the step you want to perform. `./stowdirs` previews the larger desktop and Git selection. Review the [reinstall order](docs/sandbox-recovery.md#reinstall-order-on-arch) for managed runtimes, optional profiles and broker activation. Neither command unstows existing packages or adopts conflicting files.

## Sandbox

Run `zipline` and choose a directory, worktree or context for a **new** session. The initial picker starts in **Restricted** mode. Press **Tab** to cycle through **Networked** (sandbox with [filtered IPv4 internet access](docs/sandbox.md#networked-mode)), **Host** (unsandboxed) and back to **Restricted**. On an ordinary directory, **Ctrl-O** chooses file and agent permissions. **Enter** uses [safe defaults](docs/sandbox.md#ordinary-directory-checks), including read-only access without an agent for host configuration. In sandbox modes, Neovim, Zsh and optional Pi run in Bubblewrap against the same live files. Only the agent pane gets the inference broker. Direct commands outside the picker default to Host. Set `ZIPLINE_SANDBOX=workspace` to sandbox all panes, with no general network access by default. Install `bin`, `tmux` and `pi-broker`, reload tmux and start the user socket. Run `sandbox doctor` for a read-only [host preflight](docs/sandbox.md#host-preflight), or `sandbox doctor --project .` to also check the project's npm or pnpm pin. See [setup, offline installs and security limits](docs/sandbox.md) before use.

After optional provisioning, regular single-worktree Zipline shells have [rootless Docker](docs/sandbox.md#docker-and-compose) automatically. The first socket connection starts the isolated engine. Use `prefix F` to forward a Docker TCP port to workstation loopback, then Ctrl-C in that window to revoke it. Images and volumes are temporary; the workstation daemon is not shared.

Update managed Pi from an idle host terminal with `pi-update`. If you already used `pi update`, run `pi-update --sync` instead. This [synchronizes the broker and extension SDK](docs/sandbox.md#updating-pi); review and commit the dependency changes yourself.

## Zipline

`zipline` (`zl` in Zsh) opens directories, Git worktrees and multi-repository contexts in tmux. Run `zl help` for commands. Install the `bin` Stow package to get the launcher and its Bash libraries together. Requires Bash 4.3+, current Git, GNU awk, jq, fzf and tmux. Context management uses `flock` and the sandbox launcher's Linux worktree validation, including in Host mode. Zipline uses numeric tmux IDs rather than interpreting display names as targets. GitHub CLI is only needed to populate the GitHub repository picker.

In an agent-enabled sandboxed Zipline session, **prefix then Ctrl-P** opens a new sandboxed Pi window with the same directory, worktree or context. Use `/resume` in Pi to choose a saved conversation. `prefix p` always selects the previous window.

For Pi alerts, run `stow --no-folding pi` from this repo and `/reload` in existing host Pi sessions. For sandboxed Pi, restart the Zipline agent pane to connect its notification pipe. With tmux `focus-events on`, **○** means Pi is working and **●** marks an unseen response or interactive prompt. Focusing the Pi pane clears only the filled dot. Idle sessions have no icon. Unread sessions appear closest to the prompt when Zipline opens; dots update live without reordering the list.

For editor support and type checking, run these commands from the repo root. This development setup is optional and works before or after installing Pi:

```bash
cd pi
npm ci
npm run typecheck
```

- **Ctrl-F** or `zl`: pick a workspace. Matching tmux sessions appear first, followed by matching directories. **Ctrl-X** requests closure of the highlighted session. Check the name and ID before confirming: this stops all its processes and discards temporary Docker data. A single idle-looking host shell can close without a prompt. Closing the current session returns you to the previous one; closing another keeps the current search. **Ctrl-N** clones a repository; **Ctrl-G** creates a context. When creating a context or adding repositories to one, use **Tab** to select multiple repositories and **Enter** to confirm. **Ctrl-N** clones a repository and returns to the refreshed list with prior selections intact.
- **prefix P** and **prefix A** open the `probable-pitcher` and `activity-log-tracker` worktree pickers in temporary tmux windows. They request Restricted mode by default. Use the main picker to choose another mode.
- `zl ./path`: open a directory directly. A bare project root opens its worktree picker.
- `zl clone`: select a cached repository, refresh with **Ctrl-R**, or enter a URL with **Ctrl-N**. Use SSH for private repositories. Zipline supports public HTTPS and trusted local repositories, not Git credential helpers, filter-dependent checkouts or submodules. See [host Git controls and recovery](docs/sandbox.md#zipline-host-git).
- `zl worktree`: select a worktree. **Ctrl-N** adds a worktree; **Ctrl-N** again creates a branch.
- **prefix g** from a sandboxed worktree: open a red [Host Git window](docs/sandbox.md#host-git-window) at the worktree root for normal `git add`, `git commit` and `git push`. This is an unrestricted host shell, even from Restricted. Type `exit` to close it. Other panes keep their original permissions.
- **Ctrl-E** in the workspace picker: edit the current context when launched from its directory or a member worktree. `zl context` manages the current or associated context, or creates one. Explicit actions: `new`, `list`, `add`, `remove`, `archive`, `restore`, `delete`. Removing a repository only removes its membership. Add a replacement before removing the last member, or archive/delete the context.
- **Archive context** or `zl context archive`: hide the directory from the workspace picker without deleting files or worktrees. Archived contexts remain in `zl context list` and still protect shared worktrees during deletion, but are not selected automatically when opening a worktree. Choose **Restore context** or run `zl context restore` to show the directory again.
- **Archive** and **Delete** warn before closing the context’s own tmux session, including all its windows. Closing it returns you to your previously viewed session (or the most recently active remaining session). Close a sandboxed context session before deleting it. Sandboxed Neovim uses a private socket, so close the editor before asking Zipline to close that session. For Host sessions, Zipline checks Neovim buffers using the standard Linux RPC sockets. If there are unsaved buffers or a check fails, the session stays open. Archive still hides the directory; Delete stops before removing files. Other editors and unsaved changes in other sessions are not checked.
- **Delete context** or `zl context delete`: after confirmation, remove Zipline’s generated files and each unshared worktree whose files are clean and whose HEAD is reachable from a freshly fetched `origin` branch. Uncommitted, untracked, or ignored files, local-only commits, or failed checks trigger a warning and keep that worktree. Git branches and unrelated files in the context directory are preserved.
- `zl sync`: fetch and prune `origin` for the current worktree or all worktrees in the current context. Active tmux worktrees and dirty worktrees are fetch-only, even on manual sync. This includes every member of an open sandbox context, even after its editor window closes. Contexts use the matching `origin` branch; standalone sync requires a configured origin upstream. Diverged histories are not merged.

`zl context new` prompts for a directory name, repositories, then one shared branch (defaults to the directory name). Zipline reuses existing worktrees or checks out the branch in a directory with `/` replaced by `-`. Only missing branches start from the default branch. `zl context add` uses the same shared branch without prompting.

Each context stores its membership in `.zipline.json` and generates `AGENTS.md` for Pi. If a worktree belongs to multiple active contexts, open the desired context explicitly to give Pi that scope. After membership changes, recreate affected sessions to refresh grants. See [context validation and recovery](docs/sandbox.md#context-management).

Optional settings in `~/.config/zipline/config` (sourced as Bash):

```bash
ZIPLINE_WORKSPACES="$HOME/workspaces"
ZIPLINE_EDITOR=vim
ZIPLINE_AGENT=pi
ZIPLINE_SANDBOX=false           # direct commands only; picker always starts Restricted
# ZIPLINE_SANDBOX_FORWARD=3000   # optional: workspace shell to host loopback
ZIPLINE_SANDBOX_NETWORK=none    # host selects filtered internet in workspace mode
ZIPLINE_ROOTS=("$HOME" "$HOME/personal" "$HOME/work" "$ZIPLINE_WORKSPACES" "$ZIPLINE_WORKSPACES/learn" "$HOME/.dotfiles")
```

Zipline respects `XDG_CONFIG_HOME` and `XDG_CACHE_HOME`. The repository cache defaults to `~/.cache/zipline/repos.json`.
