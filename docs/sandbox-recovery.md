# Sandbox recovery and security checks

This is a recovery checklist, **not yet a one-command OS bootstrap**. See [Phase 8](sandbox-plan.md#phase-8---final-acceptance-and-recovery) for remaining acceptance checks and [sandbox usage](sandbox.md) for the actual grants.

## Before a wipe or a public push

- **Git is the source of the implementation.** `bin` contains both launchers and their libraries; `pi-broker` contains the server, extension and user units. `pi`, `tmux`, `nvim`, `zsh` and `personal` provide the associated profiles. Include tests, documentation, Stow ignore rules and lockfiles. Check `git status --short --untracked-files=all`, `git diff`, `git diff --cached` and the commit actually pushed. Staged changes and untracked tests are not a backup. Check a fresh clone before wiping anything.
- **Reinstall rather than commit** system packages, Node, npm, Corepack, cached pnpm releases, managed Pi, editor plugins/parsers, Mason tools, Oh My Zsh, Powerlevel10k and gitstatus. The prompt config `~/.p10k.zsh` is currently local: regenerate or privately back it up. Pi preferences are local too. Review any proposed public defaults separately. Host plugins and profiles are trusted code and their granted contents can be read by projects.
- **Keep private** authentication, session transcripts, histories, local settings, `.env` files, SSH/GPG material, registry configuration, model logs and `~/.local/state/sandbox/`. Reauthenticate on the host. If sessions matter, back them up encrypted separately; treat restored state as untrusted. Paths and context membership determine state keys. Don't restore caches or copy old homes wholesale. Back up unpushed branches, uncommitted files, bare Git repositories and context definitions separately from dotfiles. A clone of this repo does not restore your projects.
- **Review metadata too.** Project shortcuts and examples, Git identity, personal paths, prompt text, machine-specific bindings and test output can be identifying without being credentials. Check new additions and previously published history. `.gitignore` does not protect tracked files, forced adds or old commits. Stow has its own ignore rules. If a real secret was published, revoke/rotate it first.

## Reinstall order on Arch

**Primary path: Ansible.** Start with an upgraded Arch system, Git, OpenSSH, Ansible with `community.general`, and reviewed versions of both repositories. From `~/ansible`, preview `ansible-playbook local.yml --tags dotfiles --check -K` against the local checkout, then repeat without `--check`. Ansible installs the package names emitted by `~/.dotfiles/install --list-packages` and delegates the full link selection to `stowdirs`. It does not invoke the standalone sudo or broker options. Existing clones are not pulled by default. The workstation selection includes Git identity, Sway and Ghostty; review before applying.

Use `--tags node,zsh -K` for user runtimes and shell profiles. Corepack and the offline tests share [`arch/pnpm.versions`](../arch/pnpm.versions). Install managed Pi and restore editor plugins and other local resources separately. Run `ansible-playbook local.yml --tags sandbox` to opt into socket activation and validation, or `--tags doctor` for diagnostics only. Run the verification suite before restoring private projects.

**Clean-host acceptance:** rehearse on a disposable account first, then a fresh Arch installation. A temporary `HOME` on the current host is useful for link tests, but shares the same UID, packages and kernel. Never enable the broker or provision the workstation against an alternate `HOME`. Record both Git revisions, kernel and package versions, skipped fixtures and failures. Do not restore private keys, Pi credentials, project state or existing tmux sessions for this test.

1. Preview and apply the development profiles with `-e dotfiles_folders=bin,pi-broker,pi,tmux,nvim,zsh,personal` on the `dotfiles` tag. Check a second run for unexpected changes. Avoid the untagged workstation playbook. Follow the runtime and broker steps above, install extension dependencies with `npm --prefix pi ci --ignore-scripts --no-audit --no-fund` from `~/.dotfiles`, then run `sandbox doctor` and `bash tests/verify-sandbox.sh`.
2. Test Restricted first. Check Networked separately with working TUN and a public endpoint that needs no credentials. Reopen panes after network or VPN changes. Confirm forwarding requires an explicit grant. Do not use a real LAN service to test isolation.
3. For optional Docker, verify the test account's subordinate ID allocations, preview `ansible-playbook local.yml --tags sandbox_docker --check`, then apply that tag with `-K`. Test a fresh linked worktree with `python3 -ISB tests/zipline-docker.py --native` from the dotfiles clone (requires static BusyBox). Confirm first-use activation, teardown and no new host Docker socket or service. Check `release_tools` separately using the offline gate below.
4. Rehearse rollback using the procedure below and rerun diagnostics. Keep live inference and natural OAuth renewal as separate checks on an approved account.

**Standalone recovery without Ansible:** use the following steps instead, not in addition to the playbook.

1. Use a non-root account with a real, user-owned `/home/USER` other than `/home/agent`, merged `/usr`, user namespaces, cgroup v2 and a working systemd user manager. The current gitstatus grant is x86-64 specific. Use the exact `~/.dotfiles` location; profile validation deliberately rejects arbitrary symlink targets.
2. Review [the package manifest](../arch/sandbox.packages). `./install --packages` uses the local pacman database; it does not refresh, download or upgrade anything. On a fully upgraded Arch system, `./install --packages --apply` requests `sudo pacman -S --needed` with the manifest if any dependencies are missing. Review pacman's prompt. A local `/usr/local` Neovim binary with a matching runtime takes precedence. The list includes test tools (including Sway for headless Wayland), not a full desktop or a version lock. Do not partially upgrade Arch.
3. Run `./install` to preview `bin,pi-broker,pi,tmux,nvim,zsh,personal`, then `./install --apply` to link them. Put `~/.local/scripts` on the host PATH. Both commands use the clone containing the installer, not your working directory. Use `STOW_FOLDERS=bin,tmux ./install` to preview a subset. `./stowdirs` adds Git, Sway and Ghostty by default and also needs `--apply` to change links. Review the Git identity and machine-specific desktop settings first.
4. Install the managed Pi release and the exact Node/npm paths in the setup guide. Agent launches require Pi; workspace shells, editor launches and Docker mount validation do not. Restore Corepack and the approved pnpm releases on the trusted host. Restore Lazy plugins from the lockfile, parsers and Mason tools; check the Neovim binary/runtime pairing under `/usr/local` or use a compatible distro install. Plain Zsh works without Oh My Zsh. For the full profile, restore `plugins/zsh-autosuggestions`, `custom/themes/powerlevel10k` and gitstatus. Regenerate `~/.p10k.zsh` with `p10k configure` instead of installing someone else's prompt. The full integration suite expects restored profiles and reports each missing pnpm fixture as skipped.
5. Install the locked development dependencies from `pi/` for type checking. Run `./install --enable-broker` to preview and `./install --apply --enable-broker` to recheck links, reload the user manager and enable/start `pi-broker.socket`. This does not restart an active broker. Start a **fresh** tmux server or reload the config and recreate affected sessions. Stow alone does not enable the socket or update existing panes. Run `sandbox doctor` for the [read-only host preflight](sandbox.md#host-preflight), then `bash tests/verify-sandbox.sh` from the trusted clone before using real projects. Use a throwaway checkout, not these live dotfiles, for interactive validation. Authenticate on the host and repeat live inference and desktop checks separately.

### Conflicts and interrupted installs

The installer plans the entire selection with GNU Stow before applying it. It ignores ambient Stow configuration, honors package-local ignores and excludes common secret paths. Stow sees working-tree files, not just Git-tracked ones: start from a clean, trusted clone. A conflict stops the link step without unstowing or adopting files. Compare the reported paths, back up any private configuration outside the clone and resolve conflicts manually. Preview again, then rerun `--apply`. An interrupted filesystem write is not transactional; reruns can fill missing links. No step deletes stale links, replaces unmanaged runtimes or migrates account data.

## Failed launch or interrupted session

- **Missing policy helper or failed cgroup/seccomp setup:** check the `bin` Stow installation, `systemctl --user status`, cgroup v2 delegation and the installed libseccomp/Bubblewrap versions. Do not switch to Host to work around a failed security check. Run `python3 -ISB tests/sandbox-lifecycle.py -v` from the trusted clone. Fault injection is confined to test processes and disposable launchers.
- **Disabled optional tool or skipped pnpm release:** run `sandbox doctor --project DIR` on the host to distinguish a damaged installation from a missing pin. Check the reported version, cache ownership and mount layout before reinstalling. If local Neovim is rejected, check the binary, matching runtime and parser directory together. Reopen the affected pane after repair. A successful shell launch does not certify every optional tool.
- **Broker socket not accepting connections:** check `systemctl --user status pi-broker.socket pi-broker.service`. Start the socket if inactive. If it must be replaced, wait for active turns to finish and reopen affected Pi panes afterward; existing mounts refer to the old socket.
- **Unsafe or mismatched marker:** stop all panes sharing the scope. Check the reported state path and its parents without following links. Expect private directories (`0700`) and a user-owned regular `repository` file (`0600`) listing the canonical grants. Do not read a FIFO, trust a symlink, blindly change modes or delete a marker to bypass the check. If uncertain, archive the entire affected scope privately outside the active state tree and start fresh. Do not execute its contents on the host.
- **After a tmux upgrade or indicator change:** save work, reload with `prefix r`, then recreate old sessions. Previous registrations may display Host until relaunched. A badge is advisory; it is not a substitute for verifying the launcher.
- **Interrupted helpers:** forwarding and clipboard listeners track their owner and handle SIGTERM. Killing a helper itself with SIGKILL prevents cleanup code from running; a stale socket path does not imply a live listener. Check for active owners before removing anything and never delete unrelated runtime directories.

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

5. **Verify before returning to work.** From the trusted clone, run `bash tests/verify-sandbox.sh --portable`. Start the socket if stopped (`systemctl --user start pi-broker.socket`), check `sandbox doctor`, then run the full suite. Resolve any remaining mismatch before starting work. Use `pi-update --sync` only if the managed release is the intended target; it may rewrite clean dependency files. Reopen a disposable Restricted pane and recheck the broker version after activation, isolation and inference before reopening real sessions. A failed gate means stop and investigate, not silent fallback.

The [local rollback rehearsal](sandbox-plan.md#local-upgrade-baseline) restored a broken launcher and repaired a missing link in a disposable clone. The updater fixture separately rehearses failure, selector replacement and detection of a stale installed SDK with synthetic files. It does not downgrade the live account, exercise old session formats or prove an actual OS rollback.

## Disk limits

The reviewed host stores workspaces and `~/.local/state/sandbox` on the same ext4 filesystem. No project quota mount option was visible. A UID quota would charge the desktop and unrelated host work too. Cgroup I/O limits throttle throughput, not allocated space. Quotas on sandbox state alone would not constrain live checkout writes. `df -h` and `df -i` on both paths give a read-only check of remaining space and inodes, not enforcement.

Keep the current mount policy unchanged. If a hard limit becomes necessary, first rehearse filesystem project quotas or a dedicated bounded filesystem on disposable storage. Budget both blocks and inodes for each checkout and its state, account for shared worktrees and non-sandbox writes, and test out-of-space handling and recovery. Do not change a live filesystem or delegate privileged quota management to the launcher.

## Upgrade pressure tests

Run the suite before and after kernel, systemd, Bubblewrap, Pi, Node, tmux, fzf or profile updates. Reboot for the new kernel; test new processes, not just an old tmux server or resident broker. Use [pi-update](sandbox.md#updating-pi) for Pi upgrades, or `pi-update --sync` after an external upgrade. Confirm the managed SDK, broker and extension target with `sandbox doctor`. Reopen old Pi panes. If a security check regresses, stop launching affected sessions and repair or roll back to a supported combination. Do not bypass the launcher. Record versions, the failing check and a minimal synthetic reproducer, not a dump of the real environment.

Compare with the [last recorded baseline](sandbox-plan.md#local-upgrade-baseline). For additional concurrency coverage, repeat this group from the trusted dotfiles root after the normal suite. These tests use synthetic repositories, private sessions and fake providers. The Docker tests below exercise activation and cleanup without sending workloads to a real engine; use the optional native checks above for that.

```bash
(
    set -e
    for round in 1 2 3; do
        echo "Pressure round $round"
        python3 -ISB tests/sandbox-lifecycle.py -v
        node --test --test-name-pattern='^broker pressure$' tests/pi-broker.mjs
        python3 -ISB tests/zipline-docker.py
        python3 -ISB tests/docker-supervisor.py
    done
)
```

| Open-source tool | What it checks here | Limit |
| --- | --- | --- |
| `systemd-analyze --user verify` | Unit parsing and dependencies in the suite | Not proof of activation or runtime permissions |
| `systemd-analyze --user security pi-broker.service` | Manual review of the installed host broker's service restrictions | Heuristic, not an exploit finding or a Bubblewrap score |
| libcap `capsh`, util-linux `findmnt`, procfs | Effective capabilities, mount flags, namespace identities, no-new-privileges and seccomp at runtime | Recheck each permission-bearing role, not just one process |
| ShellCheck | Launcher, tests and Zipline shell integration | Cannot establish runtime isolation |
| Gitleaks | Redacted checks of staged diff and local history patches | Not untracked files, full binary history or a personal metadata review |
| Semgrep and OSV-Scanner | Local Python and Node shell invocation rules; separate npm advisory checks for the extension lock and selected managed Pi lock | Not a full code audit; coverage depends on rules, lockfiles and database freshness |

On systemd 262, `systemd-analyze --user security pi-broker.service` went from **8.6 to 1.9 exposure** after hardening. The restarted service returned a nonempty local catalog. The unit integration test uses temporary user units, a fake account and the real SDK; it does not establish live inference or OAuth compatibility. Check that an updated systemd supports `PrivatePIDs=yes` and run `systemctl --user daemon-reload` before restarting the service when idle. The shipped broker shares the writable Pi agent directory for credential lock coordination; see [broker restrictions](sandbox.md#setup). This is a prioritized review of a trusted host process with provider access, not a probability of compromise. Some system-service controls do not apply to an unprivileged user manager. Inspect the actual service, socket permissions and drop-ins; verify changes with fake-provider tests and normal OAuth renewal. Do not blindly apply a hardening preset.

## Offline release checks

Run these on a trusted release workstation, not in a project pane. Scanners are not needed for `sandbox`, `sandbox doctor` or either verification group. In `~/ansible`, preview `ansible-playbook local.yml --tags release_tools --check -K`, then repeat without `--check`. This opt-in tag installs Arch Gitleaks, OSV-Scanner and uv plus a reviewed Semgrep version via `uv tool install`. It does not fetch advisory data. Record Arch versions with `pacman -Q gitleaks osv-scanner uv` (the Gitleaks binary may lack a version string) and check Semgrep with `uv tool list --offline`.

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

**Offline gate:** from the trusted dotfiles root run `python3 -ISB tests/release-checks.py`. It checks the staged diff and local history with Gitleaks, selected indexed Python/JS/TS sources with `tests/release-rules.yml`, and the indexed Pi npm lockfile with OSV-Scanner. The rules and runner come from the working tree: review them first. Scanners run separately in Bubblewrap with no network, checkout mount or ambient credentials. Synthetic controls exercise detection. A missing or older-than-seven-days database, scanner error or finding blocks a clean result. The timestamp tracks local download age, not upstream completeness.

**Managed runtime:** separately run `python3 -ISB tests/release-checks.py --managed-pi` after installing or updating Pi and before release. This runs only the OSV check against the selected managed release's `package-lock.json`, not the Git index or broker process. It checks the SDK version against the selector and rejects redirected lockfiles. The extension's dependency overrides do not apply to this installation. Compare the active broker version with `sandbox doctor` and repeat after any supported upstream fix. A passing lockfile scan is not an integrity check of installed files.

**Triage:** normal output omits raw scanner reports. Investigate privately with the affected tool and the same scope; never paste unredacted output into issues or model prompts. Revoke exposed credentials first. For static findings, review who controls the input and prefer argument vectors. For advisories, check the dependency path, affected version and fixed release. Document any reviewed exception with rule/advisory ID, scope, rationale, reviewer and expiry; an exception is a release decision, not a passing scan. No blanket exemptions or inline suppressions.

Check untracked files before staging, repeat the staged scan after changes, and keep reports private. No scanner is a substitute for diff review. Do not give a scanner host credentials, extra capabilities, the Docker socket or a real project just to test containment. Container-specific benchmark scores are not applicable to a rootless Bubblewrap launch. Prefer assertions about what the workload can actually read, write and reach.

## Broker credential directory prototype

**Test only, not a setup step.** `bash tests/sandbox-broker-unit.sh` exercises both the shipped layout and a second temporary unit. In the second synthetic home, `~/.pi/agent` is read-only to the broker and `auth.json` is a symlink to the sole fake account file in a private writable `~/.local/state/pi-credentials/` directory. Pi 1.10.0 locks the resolved file, so both processes coordinate on `auth.json.lock` beside the target. Binding just the file without sharing its lock directory would not preserve that coordination.

The test checks that the service cannot edit settings, create an agent entry or remove the symlink. During a fake stream the SDK holds an asynchronous lock; a separate host SDK process must report `ELOCKED` through the normal account path. Shutdown must finish the fake write and release the lock before reactivation. This limits writes, not reads of unmasked agent files. No real credentials are used. The test does not establish live OAuth refresh, login/logout behavior or model-store compatibility. Do not move an existing account based on this test alone.
