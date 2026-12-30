die() {
    printf 'zipline: %s\n' "$*" >&2
    exit 1
}

# No project Node options, preload scripts or module search paths.
zipline_query() {
    /usr/bin/env -i HOME="$HOME" PATH=/usr/bin XDG_RUNTIME_DIR="/run/user/$UID" \
        ZIPLINE_TRACE="${ZIPLINE_TRACE:-0}" TERM="${TERM:-xterm-256color}" \
        "$HOME/.local/bin/node" "$lib/bridge.mts" "$@"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

# Existing config files are trusted shell programs, including arrays and hooks.
load_config() {
    local config="${XDG_CONFIG_HOME:-$HOME/.config}/zipline/config"
    ZIPLINE_WORKSPACES=${ZIPLINE_WORKSPACES:-$HOME/workspaces}
    ZIPLINE_EDITOR=${ZIPLINE_EDITOR:-}
    ZIPLINE_AGENT=${ZIPLINE_AGENT:-pi}
    ZIPLINE_SANDBOX_FORWARD=${ZIPLINE_SANDBOX_FORWARD:-}
    if [[ -f "$config" ]]; then
        # shellcheck source=/dev/null
        source "$config" || die "failed to load $config"
    fi
    ZIPLINE_SANDBOX=${ZIPLINE_SANDBOX-workspace}
    if [[ ${1:-} == picker ]]; then ZIPLINE_SANDBOX=workspace; fi
    WORKSPACES=${ZIPLINE_WORKSPACES%/}
    validate_session_config
    if ! declare -p ZIPLINE_ROOTS >/dev/null 2>&1; then
        ZIPLINE_ROOTS=("$HOME" "$HOME/personal" "$HOME/work" "$WORKSPACES" "$WORKSPACES/learn" "$HOME/.dotfiles")
    fi
    CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/zipline"
    REPO_CACHE="$CACHE_DIR/repos.json"
}

validate_session_config() {
    ZIPLINE_EDITOR=$(zipline_query editor "${ZIPLINE_SANDBOX_BACKEND-vm}" "${ZIPLINE_SANDBOX_NETWORK-none}" \
        "$ZIPLINE_SANDBOX" "$ZIPLINE_EDITOR" "$ZIPLINE_AGENT" "$ZIPLINE_SANDBOX_FORWARD" "$WORKSPACES") || exit 1
}
