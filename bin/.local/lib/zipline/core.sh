die() {
    printf 'zipline: %s\n' "$*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

load_config() {
    local config="${XDG_CONFIG_HOME:-$HOME/.config}/zipline/config"
    ZIPLINE_WORKSPACES=${ZIPLINE_WORKSPACES:-$HOME/workspaces}
    ZIPLINE_EDITOR=${ZIPLINE_EDITOR:-vim}
    ZIPLINE_AGENT=${ZIPLINE_AGENT:-pi}
    ZIPLINE_SANDBOX=${ZIPLINE_SANDBOX-false}
    ZIPLINE_SANDBOX_NETWORK=${ZIPLINE_SANDBOX_NETWORK-none}
    if [[ -f "$config" ]]; then
        # User configuration lives outside the repository.
        # shellcheck source=/dev/null
        source "$config" || die "failed to load $config"
    fi
    [[ $ZIPLINE_SANDBOX == true || $ZIPLINE_SANDBOX == false ]] || die 'ZIPLINE_SANDBOX must be true or false'
    if [[ $ZIPLINE_SANDBOX == true ]]; then
        [[ $ZIPLINE_SANDBOX_NETWORK == none || $ZIPLINE_SANDBOX_NETWORK == host ]] || die 'invalid sandbox network mode'
        [[ $ZIPLINE_AGENT =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$ ]] || die 'sandbox agent must be a single executable name'
    fi
    WORKSPACES=${ZIPLINE_WORKSPACES%/}
    [[ "$WORKSPACES" == /* ]] || die 'ZIPLINE_WORKSPACES must be an absolute path'
    if ! declare -p ZIPLINE_ROOTS >/dev/null 2>&1; then
        ZIPLINE_ROOTS=("$HOME" "$HOME/personal" "$HOME/work" "$WORKSPACES" "$WORKSPACES/learn" "$HOME/.dotfiles")
    fi
    CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/zipline"
    REPO_CACHE="$CACHE_DIR/repos.json"
}
