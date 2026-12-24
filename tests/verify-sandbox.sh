#!/usr/bin/bash
# Run from any directory. Tests use disposable scopes and a fake provider.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
log=$(mktemp)
trap 'rm -f -- "$log"' EXIT

check() {
    local label=$1
    shift
    if "$@" >"$log" 2>&1; then
        grep -E '^SKIP  pnpm [0-9.]+ offline fixture \(not cached\)$' "$log" || true
        printf 'PASS  %s\n' "$label"
    else
        printf 'FAIL  %s\n' "$label" >&2
        head -n 200 "$log" >&2
        exit 1
    fi
}

lib=bin/.local/lib/zipline
scripts=(install stowdirs bin/.local/scripts/{sandbox,zipline} "$lib"/*.sh tests/*sandbox*.sh)
for file in "${scripts[@]}"; do bash -n "$file"; done
check 'Zsh manual Pi launcher' zsh -n "$lib/pi.zsh"
# Check shared library variables in the complete Zipline entry point, not
# as though each sourced module were an independent program.
check 'ShellCheck: Zipline and its libraries' shellcheck -s bash -ax -P "$lib" bin/.local/scripts/zipline
check 'ShellCheck: sandbox and tests' shellcheck -s bash -x -P tests -P "$lib" \
    install stowdirs bin/.local/scripts/sandbox "$lib/sandbox-agent.sh" tests/*sandbox*.sh tests/workspace-clipboard.sh tests/workspace-editor.sh
check 'Read-only doctor, package pins, socket and controller diagnostics' python3 -ISB tests/sandbox-doctor.py -v
check 'Broker systemd unit compatibility' systemd-analyze --user verify pi-broker/.config/systemd/user/pi-broker.{socket,service}
check 'Broker service restrictions, private activation, interrupted stream and restart' bash tests/sandbox-broker-unit.sh
check 'Bootstrap, conflicts, reruns, directory grants and state separation' bash tests/sandbox-reinstall.sh
check 'Pi extension types' npm --offline --prefix pi run typecheck
check 'Isolation, failure handling, process cleanup and network policy' bash tests/sandbox.sh
check 'Resource limits, policy failures, simultaneous startup, corrupt state and interrupted helpers' python3 -ISB tests/sandbox-lifecycle.py -v
check 'Zipline contexts, manual Pi launches and terminal lifecycle' bash tests/zipline-sandbox.sh
check 'Permission matrix: initial descriptors, shells, multi-repo context and npm prefetch' bash tests/sandbox-permissions.sh
check 'Workspace shell, history, network grants, npm lifecycle and tmux panes' bash tests/workspace-sandbox.sh
check 'Neovim TypeScript diagnostics, completion and live edits' bash tests/workspace-editor.sh
check 'Neovim clipboard and editor/post-editor permission matrix on headless Wayland' bash tests/workspace-clipboard.sh
check 'Forwarded pane isolation, HTTP live updates and corrupted npm cache' node --test tests/workspace-network.mjs
check 'Broker, Restricted and Networked Pi matrix, TUI, notification isolation and recovery' node --test tests/pi-broker.mjs
printf '\nManual checks still required: see Phase 2C in docs/sandbox-plan.md.\n'
