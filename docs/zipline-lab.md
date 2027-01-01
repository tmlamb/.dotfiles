# Zipline Lab

An independent, persistent Arch workstation for developing Zipline, its installer, Pi tooling and nested Gondolin workspaces. Lab is not a third project mode. It does not open the highlighted project or change the host's Stow links.

## Daily use

`zl lab` opens Pi directly and grants the *entire VM* inference access and, if enabled, **public GitHub publishing** while attached. The shell remains available in the guest's first tmux window. Use the purple outer status line to distinguish the Lab from the workstation. Inside, Ctrl-F and the usual tmux prefix control the **guest's** Zipline and tmux. **Ctrl-]** closes the attachment, including the broker tunnel. The VM, its processes and guest tmux persist. Use `zl lab stop` to shut down.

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

The guest account is `tom` with passwordless guest sudo, a real systemd user manager, KVM, Arch packages, Zsh, tmux, Neovim, managed Node, Pi with selected preferences/extensions/skills and the existing offline Gondolin software templates. The workstation Ansible tasks Stow-link `bin`, `tmux`, `zsh`, `personal` and `nvim` to the guest's editable `~/.dotfiles`. The seed includes committed shell helper functions and aliases, Oh My Zsh, Powerlevel10k and plugin sources at the Neovim lockfile revisions, not arbitrary desktop state or plugin caches. Plugins requiring external downloads may not work offline. Both `~/.dotfiles` and `~/ansible` start on local `dev` at the exact selected GitHub commit (`lab-base`). These are shallow partial checkouts with a constrained `lab::` origin, only approved blobs, no prior history, and no host Git configuration or credentials. `cat /etc/zipline-lab` identifies the dotfiles revision. Reopening does not synchronize anything.

**The outer Lab has no general network access.** There are no general web, LAN, desktop, clipboard or package-download grants. The optional GitHub capability is a limited command interface, not a network route. Nested grants cannot override this. Offline nested workspace tests work; online builds, package updates and network-dependent integration tests need a separate provisioning or reviewed network solution. Agent-enabled nested workspaces use the same inference grant as the outer Lab through a guest-local socket link. The controller links the development checkout's broker extension and the current relay on attachment, without replacing an existing developer setup. Detaching closes inference for both layers. Test changes to the guest's own broker with fake providers. No graphical desktop is installed.

## Installation and tests

Run from a trusted Arch x86-64 workstation with nested KVM enabled, the current systemd user manager, QEMU with Unix `hostfwd` support, GNU tools, mkinitcpio BusyBox, cpio, e2fsprogs, jq, Python, OpenSSH, GnuPG, pacman and a populated keyring. Start with working Zipline and Pi installations, including offline templates and `pi/node_modules`. The installer needs HTTPS access to both public GitHub repositories, `repo-add`, the managed Node version in `~/.local/n/versions/node`, `n` in `~/.local/.npm-global`, both pinned pnpm releases in the Corepack cache, local framework/theme Git checkouts, the Powerlevel10k gitstatusd cache and the pinned Git objects in the Neovim Lazy checkout directories. Local host changes are not imported. The guest Neovim lock must match the trusted host plugin cache. Review the selected source, Ansible tasks and Pi skills for secrets. A fresh installation requires 128 GiB free; the sparse disk and clean copy use much less initially.

```bash
bash tests/zipline-lab-nested.sh              # optional offline kernel-in-kernel probe
bash tests/zipline-lab-nested.sh --gondolin   # plus real SDK and stock Alpine image
zl lab install                               # refuses to replace an existing Lab
zl lab test                                  # stopped only, required before live Pi
```

The installer resolves the bootstrap and `arch/sandbox.packages` against the host's Arch sync databases for an empty target, reuses the package cache, downloads missing packages over HTTPS and verifies SHA256 and trusted signatures. It does not run a host package transaction. A disposable disk-only VM installs the Arch base, then runs `~/ansible/local.yml --tags lab` as the guest user in the new root. The same `dotfiles.yml`, `node-setup.yml` and `zsh-setup.yml` tasks as a workstation use an offline pacman repository, cached Node distribution and local shell sources. The Lab profile does not run the personal SSH, desktop, remote clone or production broker activation tasks.

`sources.py` fetches into private host staging repos, then includes only allowlisted upstream files and Git tree/commit metadata in the seed. Excluded filenames and object IDs are visible, but not their blobs. In particular the Ansible allowlist includes the Lab task graph, README and installer test, not vaults, user variables or authentication material. Inside the guest, `cd ~/ansible && sha256sum -c /etc/zipline-lab-ansible.sha256` checks the staged versions. The installer seed and temporary package configuration are removed before normal boot. Use `zl lab reset`, not an untagged playbook run, to repeat provisioning.

The direct-boot kernel comes from the same verified Linux package as the guest modules. Expect the kernel to stay pinned; upgrading only the kernel inside Arch is not a supported way to update this pair. Installer output is private under `~/.local/state/zipline-lab/install.log`.

`zl lab test` uses a throwaway **copy of clean**, not the working disk. It verifies systemd, KVM, Stow, the profile stamp and default isolation, runs real Pi with a fake provider and guest tool call, exercises the interactive Pi terminal, checks revocation with the fake provider still online, verifies model discovery in a nested Pi-enabled workspace, checks agent-off isolation and runs the portable suite. It uses no live model credentials. It does not attest to the current contents of the persistent disk or replace isolation testing after upgrades.

## Reset and development

Keep both host checkouts tracking `origin/main`. The Lab never pulls into them. To start a new cycle, save any work, detach with Ctrl-] and run on the host:

```bash
zl lab stop
zl lab reset          # GitHub dev for each repo, or main if dev does not exist
# OR: zl lab reset --hard    # latest GitHub main onto local dev in each repo
zl lab
```

**Both resets replace the entire Lab, including unpushed commits, nested disks and all snapshots.** The host always asks before replacing a machine: a stopped, untrusted guest cannot reliably report what would be lost. Neither reset writes to GitHub. A new installation must pass qualification on a disposable clone before the atomic exchange. A provisioning or qualification failure keeps the old machine. `zl lab restore clean` is the old local-only reset.

## GitHub App setup

Optional, off by default. **Both repos are public.** Enabling this gives every process in the attached VM the ability to publish allowed files, commit messages and PR text without a host confirmation. A malicious process could publish anything it can read in the guest. Gitleaks is a precaution, not a guarantee. Never put secrets in the Lab. Detaching stops new requests, not writes GitHub has already accepted.

1. First land the host changes, including `.github/workflows/zipline.yml` in `tmlamb/.dotfiles` and `.github/workflows/workstation.yml` in `tmlamb/ansible`, using your trusted host identity. Workflow edits are deliberately excluded from the Lab. Keep both host checkouts on `main`.
2. On GitHub, in each repo open **Settings > Rules > Rulesets > New branch ruleset**. Target **Default branch** (`main`), set **Active**, leave bypass empty, block force pushes and deletions, require a PR with one approving review, and dismiss stale approvals. Do not exempt the App. After the first successful run require `Zipline portable checks` or `Workstation playbook checks`, respectively. Use GitHub-hosted runners, read-only default token permissions, no secrets for PR jobs, and disable Actions creating or approving PRs. Optional: automatically delete merged head branches.
3. Go to [Developer settings > GitHub Apps > New GitHub App](https://github.com/settings/apps/new) as `tmlamb`. Pick a unique name, use `https://github.com/tmlamb/.dotfiles` for the homepage, leave callback and setup URLs empty, disable user authorization, device flow and the webhook **Active** checkbox. Under **Repository permissions**, set only **Contents** and **Pull requests** to **Read and write**; leave Metadata read-only and Workflows and everything else at No access. Choose **Only on this account** and create the App.
4. Note the numeric **App ID** (not Client ID). In **Install App**, select `tmlamb`, **Only select repositories**, and choose exactly `.dotfiles` and `ansible`. Install. In **General > Private keys**, generate and download a PEM. Do not send it to Pi or commit it. No PAT, client secret or installation ID is needed.
5. On the trusted host, replace the example ID and PEM path below. `github check` signs a JWT and requests short-lived, single-repo, single-permission tokens for both repos. It does not publish anything or use your personal `gh` login.

```bash
# Install missing prerequisites if necessary: sudo pacman -S --needed gitleaks openssl
cfg="$HOME/.config/zipline-lab/github"
install -dm700 "$cfg"
(umask 077; printf '%s\n' '12345678' > "$cfg/app-id")
install -m600 "$HOME/Downloads/REPLACE-ME.private-key.pem" "$cfg/app.pem"
zl lab github check
# Only after a successful check and branch protection:
(umask 077; touch "$cfg/enabled")
```

Remove the extra downloaded key copy after checking. If the key leaks, delete it in the App settings and suspend the installation. To disable locally, **detach first**, then `rm -f ~/.config/zipline-lab/github/enabled`. Enabling or disabling takes effect at attachment, not mid-session. Rebuild a pre-GitHub Lab once using the reset instructions above. The purple host bar shows `PUBLIC GITHUB WRITE` when the bridge is forwarded. Neither `zl lab start` nor disposable qualification grants publishing.

### Inside the attached Lab

Ask Pi to test and commit explicitly in each affected checkout. The guest `gh` command is a limited frontend, not a logged-in GitHub CLI. A missing `dev` branch is created on the first push. Pushing again updates the open PR. `pr create` returns the existing PR if already open; `pr edit` edits only this App's open `dev` to `main` PR.

```bash
cd ~/.dotfiles  # repeat in ~/ansible if needed
git status
git add -p
git commit -m 'Describe the change'
git push origin dev
gh pr create --base main --head dev -t 'Title' -b 'Summary and tests'
# Optional: gh pr edit -b 'Updated test results'
```

If GitHub's `dev` advances, fetch and replay only your unpublished commits. No Lab reset is needed. Fetch supplies shallow snapshots, so specify the old base explicitly rather than relying on Git to find a common ancestor. For example, when `origin/dev` still points to the last published commit on your local branch:

```sh
old=$(git rev-parse origin/dev)
git fetch origin dev
git rebase --onto origin/dev "$old" dev
git push origin dev
```

If you already fetched, use the actual parent of your first unpublished commit instead of `origin/dev` for `old`. If `dev` does not exist, base new work on current `main`. To intentionally replace a divergent `dev` with work based on current `main`, fetch both tips, review what would be lost, then use `git push --force-with-lease origin dev`. Plain force pushes are refused. The host checks the live tips and the final push rejects a concurrent change to `dev`.

Review and merge manually on GitHub. On the host run `git -C ~/.dotfiles pull --ff-only` and `git -C ~/ansible pull --ff-only` as appropriate. Review code carefully before pulling: Stow links are live.

### Shared GitHub policy and separate transports

Both normal sandboxes and the Lab use `shared/github.mts` for GitHub repository URLs, exact branch grants, Git object ID and deletion checks, and the Git authorization header. Credentials are deliberately separate: the sandbox supplies its host login, while `lab/push.mts` receives only a scoped App token on stdin and cannot fall back to that login.

Normal Gondolin sandboxes use `vm-github.mts` to mediate Git smart HTTPS. Its branch check does not filter Git objects. The outer QEMU Lab instead uses the same reverse Unix forwarding mechanism as inference with a separate socket, `git-remote-lab`, and a host-only GitHub App. The host serves filtered tip snapshots of `main` and `dev`, validates ordinary linear commits against the current upstream base, scans commits and PR text, and fixes the destination to `dev`. This preserves the real commit IDs without passing untrusted packs to host Git or sending omitted Ansible blobs to the VM. There is no general GitHub API, merge, approval, tag, deletion or other branch operation. Only paths in `sources.py` are allowed, not workflow edits, symlinks, binary files or merge/signed commits. Limits: 100 commits per push, 32 MiB encoded request, 1 MiB per changed text file and 8 MiB scan input. Fetch is not a full clone or history sync.

## Changes and recovery

```bash
# Inside the Lab, commit the changes you want reviewed.
git add -p && git commit
# On the host, while running, capture only the committed delta:
(umask 077; set -C; zl lab export > candidate.patch)
# While stopped:
zl lab snapshot before-refactor
zl lab restore before-refactor   # requires typing the exact confirmation
zl lab restore clean             # restore the existing clean disk, no fetch
```

Export is a dotfiles-only bounded (32 MiB) **untrusted** `git diff --binary lab-base HEAD` stream, not a verified review, backup or automatic merge. It excludes uncommitted and untracked files. Inspect it safely and review in a separate worktree, never apply it directly to the Stow installation. No guest Git hooks, archive paths or commands are evaluated on the host.

`zl lab start`, `restart`, `stop` and `status` manage the single `zipline-lab.service` user unit. If a broken guest cannot shut down, `zl lab stop --force` cuts power and can lose writes. Use `journalctl --user -u zipline-lab` to diagnose startup. Snapshot and restore require a stopped VM. Snapshots are independent sparse raw copies (reflinks where available), not off-machine backups. They live with the working disk, pinned kernel and Lab-only SSH key under `~/.local/state/zipline-lab/machine/`, separate from all workspace inventory and backups. Monitor host free space; each disk can grow to 96 GiB.

## Isolation boundary

The host runs unprivileged QEMU with KVM required, 8 vCPUs, 20 GiB guest RAM, systemd limits, private PID/network/device namespaces, protected home, and no host mounts in the guest. Restricted user networking exposes only guest SSH via a private Unix socket, not a host TCP listener. SSH uses a Lab-only identity and pinned host key, no SSH agent or normal host SSH configuration. A disposable host tmux parser disables clipboard, passthrough and shell bindings. The production broker socket is never mounted: the Pi attachment uses a fixed SSH reverse Unix forward to it. Provider credentials remain on the workstation.

Assume guest root, tools, every nested VM and all changes persisted from earlier sessions are one trust domain. Any guest code can use the inference capability during an enabled attachment, including sending guest data to providers and incurring costs. Detaching revokes the connection, not past requests or previously persisted changes. This is isolation against workstation damage, not immunity from vulnerabilities in KVM, QEMU, SSH, terminal parsers or the broker. Nested virtualization adds attack surface. Keep these components updated and review changes before deploying them on the real host.
