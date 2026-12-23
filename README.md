# .dotfiles

## Sandbox

Try `ZIPLINE_SANDBOX=true zipline` with a **new** tmux session. The agent pane and manual `pi` commands in configured Zsh shells run in Bubblewrap; editor and shell stay on the host. The agent gets the selected worktree or matching context, read-only Git metadata and the local model broker, without general network access by default. For manual use, run `sandbox bash` (offline) or `sandbox --broker pi`. Install `bin` and `pi-broker` and start the user socket as described in the guide. See [setup and security limits](docs/sandbox.md) before use.

## Zipline

`zipline` (`zl` in Zsh) opens directories, Git worktrees and multi-repository contexts in tmux. Run `zl help` for commands. Install the `bin` Stow package to get the launcher and its Bash libraries together. Requires Bash 4+, Git, jq, fzf and tmux with `base-index 1`. GitHub CLI is only needed to populate the GitHub repository picker.

For Pi alerts, run `stow --no-folding pi` from this repo and `/reload` in existing host Pi sessions. For sandboxed Pi, restart the Zipline agent pane to connect its notification pipe. With tmux `focus-events on`, **●** marks a session with an unseen Pi response or interactive prompt. Focus the Pi pane to clear it. Unread sessions appear closest to the prompt when Zipline opens; dots update live without reordering the list.

For editor support and type checking, run these commands from the repo root. This development setup is optional and works before or after installing Pi:

```bash
cd pi
npm ci
npm run typecheck
```

- **Ctrl-F** or `zl`: pick a workspace. Matching tmux sessions appear first, followed by matching directories. **Ctrl-X** closes the highlighted session. Closing the current session returns you to the previous one; closing another keeps the current search. **Ctrl-N** clones a repository; **Ctrl-G** creates a context. When creating a context or adding repositories to one, use **Tab** to select multiple repositories and **Enter** to confirm. **Ctrl-N** clones a repository and returns to the refreshed list with prior selections intact.
- `zl ./path`: open a directory directly. A bare project root opens its worktree picker.
- `zl clone`: select a cached repository, refresh with **Ctrl-R**, or enter a URL with **Ctrl-N**.
- `zl worktree`: select a worktree. **Ctrl-N** adds a worktree; **Ctrl-N** again creates a branch.
- **Ctrl-E** in the workspace picker: edit the current context when launched from its directory or a member worktree. `zl context` manages the current or associated context, or creates one. Explicit actions: `new`, `list`, `add`, `remove`, `archive`, `restore`, `delete`. Removing a repository only removes its membership.
- **Archive context** or `zl context archive`: hide the directory from the workspace picker without deleting files or worktrees. Archived contexts remain in `zl context list`. Choose **Restore context** or run `zl context restore` to show the directory again.
- **Archive** and **Delete** warn before closing the context’s own tmux session, including all its windows. Closing it returns you to your previously viewed session (or the most recently active remaining session). Zipline checks local Neovim buffers in that session using the standard Linux RPC sockets. If there are unsaved buffers or a check fails, the session stays open. Archive still hides the directory; Delete stops before removing files. Other editors and unsaved changes in other sessions are not checked.
- **Delete context** or `zl context delete`: after confirmation, remove Zipline’s generated files and each unshared worktree whose files are clean and whose HEAD is reachable from a freshly fetched `origin` branch. Uncommitted, untracked, or ignored files, local-only commits, or failed checks trigger a warning and keep that worktree. Git branches and unrelated files in the context directory are preserved.
- `zl sync`: fetch and prune `origin` for the current worktree or all worktrees in the current context. Active tmux worktrees and dirty worktrees are fetch-only, even on manual sync. Contexts use the matching `origin` branch; standalone sync requires a configured origin upstream. Diverged histories are not merged.

`zl context new` prompts for a directory name, repositories, then one shared branch (defaults to the directory name). Zipline reuses existing worktrees or checks out the branch in a directory with `/` replaced by `-`. Only missing branches start from the default branch. `zl context add` uses the same shared branch without prompting.

Each context stores its membership in `.zipline.json` and generates `AGENTS.md` for Pi. If a worktree belongs to multiple contexts, open the desired context explicitly to give Pi that scope. Restart an existing agent to pick up updated instructions.

Optional settings in `~/.config/zipline/config` (sourced as Bash):

```bash
ZIPLINE_WORKSPACES="$HOME/workspaces"
ZIPLINE_EDITOR=vim
ZIPLINE_AGENT=pi
ZIPLINE_SANDBOX=false           # set true for new sandboxed agent panes
ZIPLINE_SANDBOX_NETWORK=none    # host explicitly shares unrestricted networking
ZIPLINE_ROOTS=("$HOME" "$HOME/personal" "$HOME/work" "$ZIPLINE_WORKSPACES" "$ZIPLINE_WORKSPACES/learn" "$HOME/.dotfiles")
```

Zipline respects `XDG_CONFIG_HOME` and `XDG_CACHE_HOME`. The repository cache defaults to `~/.cache/zipline/repos.json`.
