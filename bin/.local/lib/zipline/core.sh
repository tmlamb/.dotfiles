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
    if [[ -f "$config" ]]; then
        source "$config" || die "failed to load $config"
    fi
    WORKSPACES=${ZIPLINE_WORKSPACES%/}
    [[ "$WORKSPACES" == /* ]] || die 'ZIPLINE_WORKSPACES must be an absolute path'
    if ! declare -p ZIPLINE_ROOTS >/dev/null 2>&1; then
        ZIPLINE_ROOTS=("$HOME" "$HOME/personal" "$HOME/work" "$WORKSPACES" "$WORKSPACES/learn" "$HOME/.dotfiles")
    fi
    CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/zipline"
    REPO_CACHE="$CACHE_DIR/repos.json"
}
