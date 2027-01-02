# Sandbox recovery and security checks

This is a recovery checklist, **not yet a one-command OS bootstrap**. See [VM qualification](workspace-vm-plan.md#4-qualify-the-default-before-removing-bubblewrap) for remaining acceptance checks and [sandbox usage](sandbox.md) for the actual grants.

## Before a wipe or a public push

- **Git is the source of the implementation.** `bin` contains both launchers and their libraries; `pi-broker` contains the server, extension and user units. `pi`, `tmux`, `nvim`, `zsh` and `personal` provide the associated profiles. Include tests, documentation, Stow ignore rules and lockfiles. Check `git status --short --untracked-files=all`, `git diff`, `git diff --cached` and the commit actually pushed. Staged changes and untracked tests are not a backup. Check a fresh clone before wiping anything.
- **Reinstall rather than commit** system packages, Node, npm, Corepack, cached pnpm releases, managed Pi, editor plugins/parsers, Mason tools, Oh My Zsh, Powerlevel10k and gitstatus. The prompt configuration is tracked in `zsh/.p10k.zsh` and linked by Stow. Pi preferences are local. Review any proposed public defaults separately. Host plugins and profiles are trusted code and their granted contents can be read by projects.
- **Keep private** authentication, session transcripts, histories, local settings, `.env` files, SSH/GPG material, registry configuration, model logs and `~/.local/state/sandbox/`. Reauthenticate on the host. If sessions matter, back them up encrypted separately; treat restored state as untrusted. Paths and context membership determine state keys. Don't restore caches or copy old homes wholesale. Back up unpushed branches, uncommitted files, bare Git repositories and context definitions separately from dotfiles. A clone of this repo does not restore your projects.
- **Review metadata too.** Project shortcuts and examples, Git identity, personal paths, prompt text, machine-specific bindings and test output can be identifying without being credentials. Check new additions and previously published history. `.gitignore` does not protect tracked files, forced adds or old commits. Stow has its own ignore rules. If a real secret was published, revoke/rotate it first.

## Workspace VM provisioning and recovery

For both install paths below, **before running the VM tests**, verify `test -r /dev/kvm && test -w /dev/kvm`, `systemctl --user show-environment >/dev/null`, `pacman -Qo /usr/bin/qemu-system-x86_64` and `~/.local/bin/node --version`. The Arch manifest includes `qemu-system-x86` for distro security updates, `strace` for the egress test and Firefox for the isolated browser test. Ansible reads the same list. `sandbox doctor` is not a substitute for a VM boot.

From the reviewed Git checkout with managed Node/npm installed, run `bash bin/.local/lib/zipline/vm.sh install` online. This installs the pinned SDK and verified image, builds the clean base and software bundle, then prepares the offline template. Allow several GiB for images and build scratch. Run it again to confirm idempotence. A fresh installation does not need a preexisting Gondolin cache, private QEMU bundle or host plugin checkouts.

Before a wipe, close each owner session, run `zipline vm-list`, then `zipline vm-backup ID` and `zipline vm-backups`. Copy the **entire** verified backup directory from `~/.local/state/sandbox/vm-backups/` to separate encrypted storage. Preserve the original checkout paths, worktree registration and branch identities for reopening. Restore the directory and use `zipline vm-restore BACKUP-ID` only if the target is absent. For a changed checkout identity or incompatible image use [offline export](sandbox.md#export-and-backup) instead. Never mount a guest disk on the host.

## Reinstall order on Arch

**Primary path: Ansible.** Start with an upgraded Arch system, Git, OpenSSH, Ansible with `community.general`, and reviewed versions of both repositories. From `~/ansible`, preview `ansible-playbook local.yml --tags dotfiles --check -K` against the local checkout, then repeat without `--check`. Ansible installs the package names emitted by `~/.dotfiles/install --list-packages` and delegates the full link selection to `stowdirs`. It does not invoke the standalone sudo or broker options. Existing clones are not pulled by default. The workstation selection includes Git identity, Sway and Ghostty; review before applying.

Use `--tags node,zsh -K` for user runtimes and shell profiles. Corepack and the offline tests share [`arch/pnpm.versions`](../arch/pnpm.versions). Install managed Pi and restore editor plugins and other local resources separately. Run the VM installer above before `ansible-playbook local.yml --tags sandbox` for socket activation and validation, or `--tags doctor` for diagnostics only. Run the verification suite before restoring private projects.

**Standalone recovery without Ansible:**

1. Use a non-root account with a real user-owned `/home/USER`, cgroup v2, a systemd user manager and KVM on Linux x86_64. Use a reviewed `~/.dotfiles` checkout.
2. Review [the package manifest](../arch/sandbox.packages). `./install --packages` uses the local pacman database; it does not refresh, download or upgrade anything. On a fully upgraded Arch system, `./install --packages --apply` requests `sudo pacman -S --needed` with the manifest if any dependencies are missing. Review pacman's prompt. A local `/usr/local` Neovim binary with a matching runtime takes precedence. The list includes test tools, not a full desktop or a version lock. Do not partially upgrade Arch.
3. Run `./install` to preview `bin,pi-broker,pi,tmux,nvim,zsh,personal`, then `./install --apply` to link them. Put `~/.local/scripts` on the host PATH. Both commands use the clone containing the installer, not your working directory. Use `STOW_FOLDERS=bin,tmux ./install` to preview a subset. `./stowdirs` adds Git, Sway and Ghostty by default and also needs `--apply` to change links. Review the Git identity and machine-specific desktop settings first.
4. Restore managed Node/npm under `~/.local` and managed Pi. Install locked development dependencies with `npm --prefix pi ci --ignore-scripts --no-audit --no-fund`. Run the VM installer above. Guest toolchains and plugins are prepared independently of host caches.
5. Preview `./install --enable-broker`, then use `./install --apply --enable-broker`. This starts the socket without restarting active broker clients. Reload tmux with prefix r. Run `sandbox doctor` and `bash tests/verify-sandbox.sh` before restoring real projects. Authenticate on the host only. Test a disposable VM before reopening valuable work.

### Conflicts and interrupted installs

The installer plans the entire selection with GNU Stow before applying it. It ignores ambient Stow configuration, honors package-local ignores and excludes common secret paths. Stow sees working-tree files, not just Git-tracked ones: start from a clean, trusted clone. A conflict stops the link step without unstowing or adopting files. Compare the reported paths, back up any private configuration outside the clone and resolve conflicts manually. Preview again, then rerun `--apply`. An interrupted filesystem write is not transactional; reruns can fill missing links. After Stow succeeds, `--apply` removes matching dangling links for deleted or renamed files in the selected packages' available Git history. Review the preview first. See [workstation updates](../README.md#updating-the-workstation) for automatic synchronization. No step replaces unmanaged runtimes or migrates account data.

## Failed launch or interrupted session

- Check `sandbox doctor`, `zipline vm-list` and `journalctl --user -u 'zipline-vm-*' -n 40`. Never switch to Host as a workaround. Check KVM permissions and the installed QEMU package before retrying.
- For missing or incompatible disks, preserve the state directory and check `zipline vm-backups`. See [disk management](sandbox.md#image-compatibility-and-disk-management). Never mount untrusted filesystems on the host.
- A stopped VM can be exported from an offline copy: `(umask 077; zipline vm-recover ID > recovered.tar)`. Inspect archives as untrusted data. This does not recover Docker or Pi state; use a full disk backup for that.

## Roll back a failed upgrade

First decide whether this is drift or a regression. If the new release works but `sandbox doctor` reports a stale broker or extension version, wait for idle clients and use `pi-update --sync`. It does not upgrade managed Pi. If security checks or compatibility fail, stop using the affected sessions. Do not disable isolation, switch to Host as a workaround or run another update hoping to recover the previous version.

1. **Preserve a baseline.** Before upgrades, record the known-good dotfiles and Ansible commits, `sandbox doctor` summary, `node --version`, `npm --version` and test results privately. After failure, capture the same information and the failed check. Save unsaved buffers, review staged, unstaged and untracked work and back it up privately. Do not commit credentials or use `git reset --hard`.
2. **Quiesce the affected processes.** Finish or cancel turns and close the affected Pi processes and workspace panes. For broker or managed-runtime rollback, stop activation as well as the service: `systemctl --user stop pi-broker.socket pi-broker.service`. This does not disable login activation. Old panes cannot reuse a replaced socket.
3. **Restore only the broken layer.** Use a reviewed revision compatible with the other components. If the broker or launcher changed, revert the offending code and unit changes in the trusted dotfiles checkout, preview `./install`, then `./install --apply` if links need repair. Reload the user manager with `systemctl --user daemon-reload` for unit changes. If only extension dependencies regressed, restore the matching reviewed `pi/package.json` and `pi/package-lock.json` together after saving local edits. Run `npm --prefix pi ci --ignore-scripts --no-audit --no-fund` to recreate `pi/node_modules` (add `--offline` if cached). Don't restore old authentication, trust or project state as part of a code rollback.
4. **Managed Pi only:** check that the installer retained the previous release and still uses `current-version` before relying on selector rollback. Select a trusted, compatible release that still meets the security requirements. In particular, do not assume 1.10.0 or 1.11.0 is safe just because it was retained. If no acceptable release is available, keep the service stopped and repair through a reviewed upstream installation.

   For this managed layout only, set `previous` to the reviewed version recorded before the failed upgrade. This Bash block checks the retained CLI and SDK and atomically replaces only the version selector. It does not modify either release or any credentials.

   ```bash
   (
       set -eu
       root=$HOME/.pi/agent/install
       [[ ${previous:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
       release=$root/releases/$previous
       [[ $(realpath -e -- "$release") == "$release" ]]
       [[ -x $release/node_modules/.bin/pi && -f $release/node_modules/@earendil-works/pi-coding-agent/dist/index.js ]]
       [[ -f $root/current-version && ! -L $root/current-version ]]
       tmp=$(mktemp "$root/current-version.XXXXXXXX")
       trap 'rm -f -- "$tmp"' EXIT
       printf '%s\n' "$previous" >"$tmp"
       mv -T -- "$tmp" "$root/current-version"
   )
   ```

5. **Verify before returning to work.** From the trusted clone, run `bash tests/verify-sandbox.sh --portable`. Start the socket if stopped (`systemctl --user start pi-broker.socket`), check `sandbox doctor`, then run the full suite. Resolve any remaining mismatch before starting work. Use `pi-update --sync` only if the managed release is the intended target; it may rewrite clean dependency files. Reopen a disposable VM and recheck the broker version after activation, isolation and inference before reopening real sessions. A failed gate means stop and investigate, not silent fallback.

## Disk limits

**VM:** each workspace has a 32 GiB sparse ext4 root. Check `df -h /` and `df -i /` inside it. If it fills, stop writes and remove only known disposable files in the guest. If it cannot boot, close the session, check host free space and preserve the disk. Run `(umask 077; zipline vm-recover ID > recovered.tar)` from the host. This boots an offline copy and exports the workspace paths, **not** Docker volumes or Pi history. Check the exit code and inspect the archive in isolation before considering deletion. Preserve a full disk backup for anything outside the workspace. `bash tests/zipline-vm.sh --full-root` exercises this with guest-only extent reservation, bounded writes and a disposable disk; it requires at least 96 GiB free on the host. Host disk exhaustion is a separate risk: sparse disks, templates, backups and exports all consume real space. Do not test by filling the workstation.

## Upgrade pressure tests

Run `bash tests/verify-sandbox.sh` before and after kernel, systemd, QEMU, Gondolin, Pi, Node, tmux or profile upgrades. Use a trusted checkout. The installed-host group boots disposable workspaces, uses public endpoints and a fake model provider, and requires available RAM and disk space. No real publication or model request is required. Run `bash tests/zipline-vm.sh --full-root` separately with at least 96 GiB free for the guest disk exhaustion and recovery drill. Do not fill the workstation filesystem.

For a clean-machine rehearsal start without existing runtime state, run the installer twice, verify the distro QEMU executable, then exercise restart and backup/restore with disposable data. Existing installations are not proof of fresh-machine provisioning.

Retired sandbox data is not migrated or deleted. Inspect old project state and backups separately, preserve anything valuable on encrypted storage, and remove only individually reviewed obsolete directories. Never remove the entire sandbox state tree: it holds current VM disks and backups.

## Offline release checks

Run these on a trusted release workstation, not in a project pane. Scanners are not needed for Zipline, `sandbox doctor` or either verification group. In `~/ansible`, preview `ansible-playbook local.yml --tags release_tools --check -K`, then repeat without `--check`. This opt-in tag installs Arch Gitleaks, OSV-Scanner and uv plus a reviewed Semgrep version via `uv tool install`. It does not fetch advisory data. Record Arch versions with `pacman -Q gitleaks osv-scanner uv` (the Gitleaks binary may lack a version string) and check Semgrep with `uv tool list --offline`.

**Separate online step:** explicitly refresh the public npm advisory archive before a release. This downloads a whole database, not a query containing project dependencies. Run on the trusted host. A failed download must not replace a working cache.

```bash
(
    set -eu
    umask 077
    db=$HOME/.cache/dotfiles-osv/osv-scalibr/npm
    mkdir -p "$db"
    tmp=$(mktemp "$db/.download.XXXXXXXX")
    trap 'rm -f -- "$tmp"' EXIT
    curl --disable --fail --silent --show-error --proto '=https' \
        https://osv-vulnerabilities.storage.googleapis.com/npm/all.zip -o "$tmp"
    python3 -ISB -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    if not z.namelist() or z.testzip() is not None: sys.exit("Bad advisory archive")' "$tmp"
    mv -- "$tmp" "$db/all.zip"
)
```

**Offline gate:** from the trusted dotfiles root run `python3 -ISB tests/release-checks.py`. It checks the staged diff and local history with Gitleaks, selected indexed Python/JS/TS sources with `tests/release-rules.yml`, and the indexed Pi npm lockfile with OSV-Scanner. The rules and runner come from the working tree: review them first. Scanners run in separate transient systemd user services with no network, checkout mount or ambient credentials. Synthetic controls exercise detection. A missing or older-than-seven-days database, scanner error or finding blocks a clean result. The timestamp tracks local download age, not upstream completeness.

**Managed runtime:** separately run `python3 -ISB tests/release-checks.py --managed-pi` after installing or updating Pi and before release. This runs only the OSV check against the selected managed release's `package-lock.json`, not the Git index or broker process. It checks the SDK version against the selector and rejects redirected lockfiles. The extension's dependency overrides do not apply to this installation. Compare the active broker version with `sandbox doctor` and repeat after any supported upstream fix. A passing lockfile scan is not an integrity check of installed files.

**Triage:** normal output omits raw scanner reports. Investigate privately with the affected tool and the same scope; never paste unredacted output into issues or model prompts. Revoke exposed credentials first. For static findings, review who controls the input and prefer argument vectors. For advisories, check the dependency path, affected version and fixed release. Document any reviewed exception with rule/advisory ID, scope, rationale, reviewer and expiry; an exception is a release decision, not a passing scan. No blanket exemptions or inline suppressions.

Check untracked files before staging, repeat the staged scan after changes, and keep reports private. No scanner is a substitute for diff review. Do not give a scanner host credentials, extra capabilities, the Docker socket or a real project just to test containment. Prefer assertions about what the workload can actually read, write and reach.

## Broker credential directory prototype

**Test only, not a setup step.** `bash tests/sandbox-broker-unit.sh` exercises both the shipped layout and a second temporary unit. In the second synthetic home, `~/.pi/agent` is read-only to the broker and `auth.json` is a symlink to the sole fake account file in a private writable `~/.local/state/pi-credentials/` directory. Pi 1.10.0 locks the resolved file, so both processes coordinate on `auth.json.lock` beside the target. Binding just the file without sharing its lock directory would not preserve that coordination.

The test checks that the service cannot edit settings, create an agent entry or remove the symlink. During a fake stream the SDK holds an asynchronous lock; a separate host SDK process must report `ELOCKED` through the normal account path. Shutdown must finish the fake write and release the lock before reactivation. This limits writes, not reads of unmasked agent files. No real credentials are used. The test does not establish live OAuth refresh, login/logout behavior or model-store compatibility. Do not move an existing account based on this test alone.
