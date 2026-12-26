#!/usr/bin/bash
# Run from any directory. Tests use disposable scopes and a fake provider.
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $# > 1 )) || [[ $# == 1 && $1 != --portable && $1 != --host ]]; then
    echo 'Usage: bash tests/verify-sandbox.sh [--portable|--host]' >&2
    exit 2
fi
mode=${1:-all}
umask 077
log=$(mktemp)
trap 'rm -f -- "$log"' EXIT

check() {
    local label=$1
    shift
    if "$@" >"$log" 2>&1; then
        grep -E '^SKIP  (pnpm [0-9.]+ offline fixture \(not cached\)|Docker Compose client fixture \(not installed\))$' "$log" || true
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
    for file in install stowdirs bin/.local/scripts/{sandbox,zipline} "$lib"/*.sh tests/*.sh; do
        bash -n "$file"
    done
    check 'Workspace Zsh profile' zsh -fn bin/.local/lib/sandbox/workspace.zsh
    # Check shared library variables in the complete Zipline entry point.
    check 'ShellCheck: Zipline and its libraries' shellcheck -s bash -ax -P "$lib" bin/.local/scripts/zipline
    check 'ShellCheck: sandbox and tests' shellcheck -s bash -x -P tests -P "$lib" \
        install stowdirs bin/.local/scripts/sandbox "$lib/sandbox-agent.sh" tests/*.sh
    check 'Doctor and updater fixtures' python3 -ISB tests/sandbox-doctor.py -v DoctorTest UpdaterTest
    check 'Pi extension types' npm --offline --ignore-scripts --prefix pi run typecheck
    check 'Pi extension behavior' npm --offline --ignore-scripts --prefix pi test
    check 'Broker pressure with a private socket' node --test --test-name-pattern='^broker pressure$' tests/pi-broker.mjs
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
check 'Bootstrap, conflicts, reruns, directory grants and state separation' bash tests/sandbox-reinstall.sh
check 'Isolation, failure handling, process cleanup and network policy' bash tests/sandbox.sh
check 'Filtered IPv4 gateway against a disposable offline workstation' python3 -ISB tests/network-egress.py
check 'Resource limits, policy failures, simultaneous startup, corrupt state and interrupted helpers' python3 -ISB tests/sandbox-lifecycle.py -v
check 'Zipline Docker grants, shared engine, detach, recovery and revocation' python3 -ISB tests/zipline-docker.py
check 'Docker live worktree, read-only Git metadata, outside sockets and substitution' python3 -ISB tests/docker-inputs.py
check 'Docker supervisor: interrupted startup, owner loss, helper and supervisor crashes, revocation' python3 -ISB tests/docker-supervisor.py
check 'Zipline contexts, session identity and terminal lifecycle' bash tests/zipline-sandbox.sh
check 'Permission matrix: initial descriptors, shells and multi-repo context' bash tests/sandbox-permissions.sh
check 'Workspace shell, history, network grants, npm lifecycle and tmux panes' bash tests/workspace-sandbox.sh
check 'Neovim TypeScript diagnostics, completion and live edits' bash tests/workspace-editor.sh
check 'Neovim clipboard and editor/post-editor permission matrix on headless Wayland' bash tests/workspace-clipboard.sh
check 'Forwarded pane isolation, HTTP live updates and corrupted npm cache' node --test tests/workspace-network.mjs
check 'Broker, Restricted and Networked Pi matrix, TUI, notification isolation and recovery' node --test --test-skip-pattern='^broker pressure$' tests/pi-broker.mjs
printf '\nManual checks still required: see Phase 2C in docs/sandbox-plan.md.\n'
