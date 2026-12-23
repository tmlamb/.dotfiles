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
        printf 'PASS  %s\n' "$label"
    else
        printf 'FAIL  %s\n' "$label" >&2
        head -n 200 "$log" >&2
        exit 1
    fi
}

lib=bin/.local/lib/zipline
scripts=(bin/.local/scripts/{sandbox,zipline} "$lib"/*.sh tests/*sandbox*.sh)
for file in "${scripts[@]}"; do bash -n "$file"; done
check 'Zsh manual Pi launcher' zsh -n "$lib/pi.zsh"
# Check shared library variables in the complete Zipline entry point, not
# as though each sourced module were an independent program.
check 'ShellCheck: Zipline and its libraries' shellcheck -s bash -ax -P "$lib" bin/.local/scripts/zipline
check 'ShellCheck: sandbox and tests' shellcheck -s bash -x -P tests -P "$lib" \
    bin/.local/scripts/sandbox "$lib/sandbox-agent.sh" tests/*sandbox*.sh
check 'Pi extension types' npm --offline --prefix pi run typecheck
check 'Isolation, failure handling, process cleanup and network policy' bash tests/sandbox.sh
check 'Zipline contexts, manual Pi launches and terminal lifecycle' bash tests/zipline-sandbox.sh
check 'Broker, Pi TUI, notification isolation and recovery' node --test tests/pi-broker.mjs
printf '\nManual checks still required: see Phase 2C in docs/sandbox-plan.md.\n'
