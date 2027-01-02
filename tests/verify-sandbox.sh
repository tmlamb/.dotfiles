#!/usr/bin/bash
# Run from any directory. Tests use disposable scopes and a fake provider.
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $# > 1 )) || [[ $# == 1 && $1 != --portable && $1 != --host ]]; then
    echo 'Usage: bash tests/verify-sandbox.sh [--portable|--host]' >&2
    exit 2
fi
mode=${1:-all}
vm_runtime=$HOME/.local/state/sandbox/gondolin-$(jq -er .gondolin.version bin/.local/lib/zipline/runtime.json)
umask 077
log=$(mktemp)
trap 'rm -f -- "$log"' EXIT

check() {
    local label=$1
    shift
    if "$@" >"$log" 2>&1; then
        printf 'PASS  %s\n' "$label"
    else
        printf 'FAIL  %s\n' "$label" >&2
        head -n 200 "$log" >&2
        exit 1
    fi
}

portable() (
    # No managed Pi, user services, installed profiles or host account required.
    local home lib=bin/.local/lib/zipline file
    home=$(mktemp -d /tmp/zipline-ci.XXXXXXXX)
    trap 'rm -rf -- "$home"' EXIT
    export HOME=$home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    unset TMUX TMUX_PANE XDG_CONFIG_HOME XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS SSH_AUTH_SOCK PI_CODING_AGENT_DIR
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    for file in install stowdirs .githooks/post-merge bin/.local/scripts/{dotfiles-update,sandbox,zipline} "$lib"/*.sh "$lib"/host/*.sh tests/*.sh; do
        bash -n "$file"
    done
    check 'Guest Zsh entry point' zsh -fn "$lib/profile/.zshrc"
    check 'Personal Powerlevel10k configuration' zsh -fn zsh/.p10k.zsh
    check 'Guest prompt' zsh -fn "$lib/profile/p10k.zsh"
    check 'VM and profile scripts' shellcheck -s bash -x -P "$lib" "$lib"/{vm.sh,vm-install.sh,vm-paths.sh,vm-profile.sh,host/check-checkout.sh,profile/build,profile/install,profile/pi,profile/node,profile/toolchain-env}
    # Check shared library variables in the complete Zipline entry point.
    check 'ShellCheck: Zipline and its libraries' shellcheck -s bash -ax -P "$lib" bin/.local/scripts/zipline
    check 'ShellCheck: sandbox and tests' shellcheck -s bash -x -P tests -P "$lib" \
        install stowdirs .githooks/post-merge bin/.local/scripts/{dotfiles-update,sandbox} "$lib/sandbox-agent.sh" tests/*.sh
    check 'Doctor and updater fixtures' python3 -ISB tests/sandbox-doctor.py -v DoctorTest UpdaterTest
    check 'Zipline types' pi/node_modules/.bin/tsc -p "$lib"
    check 'Workspace, window, disk and controller contracts' node --test tests/zipline-{core,host,tasks}.mjs
    check 'Delegated task authorization and registry' python3 -ISB tests/zipline-tasks.py
    for file in "$lib"/guest/*; do
        case $file in
            *.cjs) node --check "$file" ;;
            *) shellcheck -s bash "$file" ;;
        esac
    done
    check 'Pi extension types' npm --offline --ignore-scripts --prefix pi run typecheck
    check 'Pi extension behavior' npm --offline --ignore-scripts --prefix pi test
    check 'VM Docker OCI trust defaults and opt-out' python3 -ISB tests/vm-docker.py
    check 'Automatic VM profile builds, concurrency and retry' bash tests/vm-build.sh
    check 'VM Git and Pi preference and resource allowlists' node --test tests/vm-{profile,pi}.mjs
    check 'VM network grants, GitHub branch and credential policy' node --test tests/vm-{network,github}.mjs
    check 'Broker pressure with a private socket' node --test tests/pi-broker.mjs
)

if [[ $mode != --host ]]; then
    printf 'Portable checks\n'
    portable
    if [[ $mode == --portable ]]; then
        printf '\nPortable checks only. Installed-host isolation and services were not tested.\n'
        exit 0
    fi
fi

printf 'Installed-host checks\n'
check 'Read-only doctor entry point' python3 -ISB tests/sandbox-doctor.py -v InstalledDoctorTest
check 'Broker systemd unit compatibility' systemd-analyze --user verify pi-broker/.config/systemd/user/pi-broker.{socket,service}
check 'Broker service restrictions, private activation, interrupted stream and restart' bash tests/sandbox-broker-unit.sh
check 'Dotfiles updates and stale links' bash tests/dotfiles-update.sh
check 'Stow installation and state separation' bash tests/sandbox-reinstall.sh
check 'Sandbox and Host picker flows' bash tests/workspace-sandbox.sh
check 'Zipline contexts, session identity and terminal lifecycle' bash tests/zipline-sandbox.sh
check 'VM disk inventory, backup and restore' bash tests/zipline-vm-disks.sh
check 'VM picker deletion, Git warnings and abandoned import cleanup' bash tests/zipline-vm.sh --delete
check 'Default VM ownership and session lifetime' bash tests/zipline-vm.sh
check 'VM context editors and shared disk' bash tests/zipline-vm.sh --context
check 'Delegated context and interactive Pi worker' bash tests/zipline-tasks.sh
check 'VM directory import confirmation and isolation' bash tests/zipline-vm.sh --directory
check 'VM Pi turns, notifications and resume with fake provider' bash tests/zipline-vm.sh --pi
check 'Live VM ports, Firefox and WebSocket reload from Pi edits' bash tests/zipline-vm.sh --browser
check 'Session-only LAN forwarding on isolated interfaces and live switching' bash tests/zipline-vm-lan.sh
check 'Expo Android manifest, cold Metro bundle and WebSocket edit update' bash tests/zipline-vm.sh --metro
check 'VM agent-off profile and broker isolation' bash tests/zipline-vm.sh --agent-off
check 'Guest crash, disk errors, interrupted import and branch identity' bash tests/zipline-vm.sh --faults
check 'Offline Node and pnpm project selection in Zsh, Neovim and Pi' bash tests/zipline-vm.sh --toolchains
check 'Offline Git, Delta, Zsh, Neovim, TypeScript diagnostics and profile refresh' bash tests/zipline-vm.sh --profile
check 'VM guest root, distro QEMU, traced egress, concurrent ownership and failed policy' bash tests/zipline-vm-security.sh
check 'Gondolin private and link-local destination protection' env ZIPLINE_TEST_RUNTIME="$vm_runtime" node --test tests/vm-network.mjs
check 'VM Compose, Buildx, HTTPS trust, revocation and offline recovery' bash tests/zipline-vm.sh --docker
check 'VM live Ctrl-E grant, retry, revocation and restart' bash tests/zipline-vm.sh --network
check 'VM offline commits and live Git grant against a disposable remote' bash tests/zipline-vm.sh --git
printf '\nFor migration results, see Phase 5 in docs/workspace-vm-plan.md.\n'
