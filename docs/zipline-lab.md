# Zipline Lab

An independent, persistent Arch workstation for developing Zipline, its installer, Pi tooling and nested Gondolin workspaces. Lab is not a third project mode. It does not open the highlighted project or change the host's Stow links.

## Daily use

`zl lab` opens Pi directly and grants the *entire VM* inference access while attached. The shell remains available in the guest's first tmux window. Use the purple outer status line to distinguish the Lab from the workstation. Inside, Ctrl-F and the usual tmux prefix control the **guest's** Zipline and tmux. **Ctrl-]** closes the attachment, including the broker tunnel. The VM, its processes and guest tmux persist. Use `zl lab stop` to shut down.

Inside host tmux, `zl lab` uses a full-screen popup instead of adding a host session that might accidentally open host shells. There is one interactive attachment at a time. Run `zl lab` again to reattach. `zipline-lab` is a standalone recovery entry point with the same subcommands, independent of the Zipline CLI. From the checkout you can also run `bin/.local/scripts/zipline-lab`.

```bash
zl lab status
zl lab                    # open Pi, inference enabled while attached
# Inside Arch, in the shell window:
cd ~/.dotfiles
git status
bash tests/verify-sandbox.sh --portable
zl --no-agent ~/workspaces/fixture
# Ctrl-] returns to the physical workstation.
zl lab stop
zl lab snapshot before-install
zl lab                     # test installers or services here
```

The guest account is `tom` with passwordless guest sudo, a real systemd user manager, KVM, Arch packages, Zsh, tmux, Neovim, managed Node, Pi with selected preferences/extensions/skills and the existing offline Gondolin software templates. The workstation Ansible tasks Stow-link `bin`, `tmux`, `zsh`, `personal` and `nvim` to the guest's editable `~/.dotfiles`. The seed includes committed shell helper functions and aliases, Oh My Zsh, Powerlevel10k and plugin sources at the Neovim lockfile revisions, not arbitrary desktop state or plugin caches. Plugins requiring external downloads may not work offline. `git log` starts with a new `lab-base` commit on `zipline-dev` made from a selected source snapshot of host HEAD, not your working tree, Git history, remotes or projects. `cat /etc/zipline-lab` identifies the host source revision. Reopening does not synchronize anything.

**The outer Lab has no general network access.** There are no live web, LAN, GitHub, desktop, clipboard or package-download grants. Nested grants cannot override this. Offline nested workspace tests work; online builds, package updates and network-dependent integration tests need a separate provisioning or reviewed network solution. Agent-enabled nested workspaces use the same inference grant as the outer Lab through a guest-local socket link. The controller links the development checkout's broker extension and the current relay on attachment, without replacing an existing developer setup. Detaching closes inference for both layers. Test changes to the guest's own broker with fake providers. No graphical desktop is installed.

## Installation and tests

Run from a trusted Arch x86-64 workstation with nested KVM enabled, the current systemd user manager, QEMU with Unix `hostfwd` support, GNU tools, mkinitcpio BusyBox, cpio, e2fsprogs, jq, Python, OpenSSH, GnuPG, pacman and a populated keyring. Start with working Zipline and Pi installations, including offline templates and `pi/node_modules`. The installer needs `~/ansible` with the Lab profile, `repo-add`, the managed Node version in `~/.local/n/versions/node`, `n` in `~/.local/.npm-global`, both pinned pnpm releases in the Corepack cache, local framework/theme Git checkouts, the Powerlevel10k gitstatusd cache and the pinned Git objects in the Neovim Lazy checkout directories. Commit dotfiles changes you intend to import first. Review the selected source, Ansible tasks and Pi skills for secrets. A fresh installation requires 128 GiB free; the sparse disk and clean copy use much less initially.

```bash
bash tests/zipline-lab-nested.sh              # optional offline kernel-in-kernel probe
bash tests/zipline-lab-nested.sh --gondolin   # plus real SDK and stock Alpine image
zl lab install                               # refuses to replace an existing Lab
zl lab test                                  # stopped only, required before live Pi
```

The installer resolves the bootstrap and `arch/sandbox.packages` against the host's Arch sync databases for an empty target, reuses the package cache, downloads missing packages over HTTPS and verifies SHA256 and trusted signatures. It does not run a host package transaction. A disposable disk-only VM installs the Arch base, then runs `~/ansible/local.yml --tags lab` as the guest user in the new root. The same `dotfiles.yml`, `node-setup.yml` and `zsh-setup.yml` tasks as a workstation use an offline pacman repository, cached Node distribution and local shell sources. The Lab profile does not run the personal SSH, desktop, remote clone or production broker activation tasks.

The Ansible input is an explicit allowlist of **working files** from `~/ansible` (including uncommitted edits), never a copy of the repository, vault, user variables or authentication material. Inside the guest, `cd ~/ansible && sha256sum -c /etc/zipline-lab-ansible.sha256` checks the staged versions. The installer seed and temporary package configuration are removed before normal boot. Use `fresh`, not an untagged playbook run, to repeat provisioning.

The direct-boot kernel comes from the same verified Linux package as the guest modules. Expect the kernel to stay pinned; upgrading only the kernel inside Arch is not a supported way to update this pair. Installer output is private under `~/.local/state/zipline-lab/install.log`.

`zl lab test` uses a throwaway **copy of clean**, not the working disk. It verifies systemd, KVM, Stow, the profile stamp and default isolation, runs real Pi with a fake provider and guest tool call, exercises the interactive Pi terminal, checks revocation with the fake provider still online, verifies model discovery in a nested Pi-enabled workspace, checks agent-off isolation and runs the portable suite. It uses no live model credentials. It does not attest to the current contents of the persistent disk or replace isolation testing after upgrades.

## Fresh from the workstation

```bash
zl lab stop
zl lab fresh    # type fresh to confirm replacement; runs qualification automatically
zl lab
```

**`fresh` replaces the entire Lab, including unexported work and all previous snapshots.** Export anything you want to keep first. It builds a new machine from current committed dotfiles, the current allowlisted Ansible files and selected host resources. No previous disk, guest Pi conversations, SSH keys, nested workspace disks or user-installed tools are carried over. It qualifies a throwaway copy with a fake provider before atomically exchanging the new installation for the old one. If staging or testing fails, the old stopped machine is retained. `reset` is different: it restores the existing installation's clean snapshot without pulling changes from the host.

## Changes and recovery

```bash
# Inside the Lab, commit the changes you want reviewed.
git add -p && git commit
# On the host, while running, capture only the committed delta:
(umask 077; set -C; zl lab export > candidate.patch)
# While stopped:
zl lab snapshot before-refactor
zl lab restore before-refactor   # requires typing the exact confirmation
zl lab reset                     # restore clean, discarding all guest-only work
```

Export is a bounded (32 MiB) **untrusted** `git diff --binary lab-base HEAD` stream, not a verified review, backup or automatic merge. It excludes uncommitted and untracked files. Inspect it safely and review in a separate worktree, never apply it directly to the Stow installation. No guest Git hooks, archive paths or commands are evaluated on the host.

`zl lab start`, `restart`, `stop` and `status` manage the single `zipline-lab.service` user unit. If a broken guest cannot shut down, `zl lab stop --force` cuts power and can lose writes. Use `journalctl --user -u zipline-lab` to diagnose startup. Snapshot and restore require a stopped VM. Snapshots are independent sparse raw copies (reflinks where available), not off-machine backups. They live with the working disk, pinned kernel and Lab-only SSH key under `~/.local/state/zipline-lab/machine/`, separate from all workspace inventory and backups. Monitor host free space; each disk can grow to 96 GiB.

## Isolation boundary

The host runs unprivileged QEMU with KVM required, 8 vCPUs, 20 GiB guest RAM, systemd limits, private PID/network/device namespaces, protected home, and no host mounts in the guest. Restricted user networking exposes only guest SSH via a private Unix socket, not a host TCP listener. SSH uses a Lab-only identity and pinned host key, no SSH agent or normal host SSH configuration. A disposable host tmux parser disables clipboard, passthrough and shell bindings. The production broker socket is never mounted: the Pi attachment uses a fixed SSH reverse Unix forward to it. Provider credentials remain on the workstation.

Assume guest root, tools, every nested VM and all changes persisted from earlier sessions are one trust domain. Any guest code can use the inference capability during an enabled attachment, including sending guest data to providers and incurring costs. Detaching revokes the connection, not past requests or previously persisted changes. This is isolation against workstation damage, not immunity from vulnerabilities in KVM, QEMU, SSH, terminal parsers or the broker. Nested virtualization adds attack surface. Keep these components updated and review changes before deploying them on the real host.
