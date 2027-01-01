# Lab workspaces

Run `zl`, highlight a project and press **Shift-Tab** twice: 🟢 Sandbox → 🔴 Host → 🔵 Lab. Or run `zl lab` to start in Lab. Pick a worktree or create one with **Ctrl-N**. The mode follows you through branch, clone and context prompts. A session row always reattaches to that session; choose a project row to start another mode.

For example, select `probable-pitcher` and `analytics`, or `activity-log-tracker` and `test`. These are examples, not an allowlist. Choose any supported project and branch, including `main` if that is where you intend to push. Start with a clean, committed worktree. The [standard import rules](sandbox.md#one-vm-per-workspace) apply: the selected branch and reachable history are copied, not mounted. Check committed files and history for secrets. Later launches reopen the private disk, not a fresh copy of host changes.

## Develop your dotfiles

Open `zl lab`, choose `dotfiles`, then choose a worktree. On a **new Lab disk**, Zipline makes the imported branch the guest's active configuration before guest tmux starts. No manual Stow or Ansible run is needed. For example, when you choose `dev`, `~/.dotfiles` points to `~/workspaces/dotfiles/dev` **inside Arch**. Edit either path, then press Ctrl-F to test Zipline, open a shell for Zsh, restart Neovim or press Ctrl-B then `r` to reload tmux.

The host's [home mappings](../bin/.local/lib/zipline/lab/home-links.json) match the registered GitHub origin, not the directory name:

| Repository | Guest home link |
| --- | --- |
| `tmlamb/.dotfiles` | `~/.dotfiles` |
| `tmlamb/ansible` | `~/ansible` |

A context can activate both. Two members targeting the same link are rejected. Unmatched repositories and plain directory imports leave the template checkouts in place. Remove a mapping on the host to disable it for future imports. The settings in the imported branch do not control the outer Lab.

Use trusted branches: the guest runs the selected shell, editor, tmux and Zipline configuration. These are ordinary project imports, **not filtered template seeds**. Check the selected branch and its reachable history for secrets before importing. Zipline uses guest Stow for `bin,tmux,zsh,personal,nvim`, reuses the template's offline Pi dependencies and does not run the branch's installer or playbooks. For files added after import, preview `STOW_FOLDERS=bin,tmux,zsh,personal,nvim ~/.dotfiles/install` inside Lab, then repeat with `--apply` if appropriate.

**Existing disks are never relinked on reopen.** For a fresh setup, choose a new worktree or save your work and use the host picker's Ctrl-Alt-X → **Back up and delete** on the old Lab, then reopen it. The new disk imports the committed host branch, not the backup.

## Test Zipline inside Lab

Each new Lab session opens one host terminal attached to a separate tmux server inside Arch. Its editor, agent (if enabled) and shell windows use the guest filesystem. No host tmux socket is shared. The inner bar shows the workspace (for example, `🔵 Lab dotfiles-dev`). The outer bar shows `Ctrl-] host picker` while the host verifies the Lab connection. The `lab-` prefix remains part of the host session name to avoid collisions.

- **Ctrl-F** opens the guest picker. Edit `~/.dotfiles/bin/.local/lib/zipline/` in Lab and press Ctrl-F again to run the edited version. The launcher is Stow-linked to the active guest checkout, not the workstation.
- **Ctrl-B** is the guest prefix. For example, Ctrl-B then `c` creates a guest window. Ctrl-B then `d` detaches the inner client; press Enter to reattach. This does not stop the VM.
- **Ctrl-]** opens the workstation picker. Use it to switch to a workstation session or manage the outer Lab with Ctrl-E or Ctrl-X. Esc cancels the picker.

For a quick nested test, run `mkdir -p ~/workspaces/nested-probe` in Lab. Press Ctrl-F, select `nested-probe` in Sandbox mode and confirm the import. The nested VM runs inside Arch. In that picker, Host means the Arch guest, **not** the workstation. Use Ctrl-] for the workstation even from the nested VM.

Save all guest buffers before closing the outer Lab. The disk persists, but guest tmux processes do not.

## GitHub

Commit normally. In the host picker highlight the running `lab-…` session, press **Ctrl-E**, and grant Git access to the displayed repository and branch. Retry `git push`.

- The [Sandbox Git proxy](sandbox.md#git-in-the-vm) derives permissions from the registered host worktree's GitHub origin and branch. The guest gets no host token. A grant allows repository reads and writes only to the selected branch. Switching branches inside the guest does not change the grant. Use a different worktree for a different destination.
- No tag, deletion or multi-ref pushes. Use GitHub rulesets to enforce fast-forward-only updates. Granting `main` allows writes to `main`, subject to upstream protections.
- A context shares one VM and can receive separate grants for its members. Plain directory copies and the built-in configuration checkouts do not add GitHub grants. Treat the whole guest, including nested VMs, as one trust domain.
- **Detaching keeps inference and session permissions active.** Revoke grants with Ctrl-E or close the owning session with Ctrl-X. Clipboard forwarding requires an attached client.

## Runtime and storage

| Area | Lab workspace |
| --- | --- |
| Guest | Arch, systemd, `tom` with guest sudo, editable Stow links, Ansible provisioning, Docker, nested KVM and offline tools. |
| Controller | Lab uses the same Gondolin runtime, host tmux owner, Pi broker, network and desktop hooks, resource limits and disk management as Sandbox. |
| Configuration | Filtered `.dotfiles` and `ansible` seeds without remotes unless replaced by mapped worktrees. Edits stay on that disk. No Alpine profile overlay or `vm-profile` refresh. |
| Storage | `zl vm-list` identifies `[Lab]` disks separately from Sandbox. Use normal workspace backup and recovery commands. Back up the whole disk to keep configuration edits outside the selected project. |

## Installation and testing

After the standard workspace runtime is installed, run `zl lab install` once on the workstation. It needs the local dotfiles and Ansible checkouts and 128 GiB free for staging. A one-shot QEMU installer with no network interface runs Ansible with `--tags lab` against a blank disk. Only Gondolin boots the resulting workspace copies. It refuses to replace an existing template. See `~/.local/state/sandbox/lab/install.log` and `~/.local/state/sandbox/lab/template/`. Each new Lab disk is a sparse copy (96 GiB logical size); allow space for the installed system and project data per workspace.

`bash tests/zipline-lab.sh` tests guest prefix handling, an edited guest launcher, nested Sandbox startup, the host escape and recovery on a disposable Arch disk with fake GitHub, inference and desktop services. `bash tests/zipline-lab-outer.sh` checks Gondolin boot, clean shutdown and nested KVM offline. `python3 -IB tests/zipline-lab-git.py` checks that configuration seeds exclude private files and history. Run `bash tests/zipline-lab.sh --dotfiles` or `bash tests/zipline-lab.sh --ansible` to test mapped worktrees and their persistence across restarts.
