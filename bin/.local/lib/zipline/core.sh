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
    ZIPLINE_EDITOR=${ZIPLINE_EDITOR:-}
    ZIPLINE_AGENT=${ZIPLINE_AGENT:-pi}
    ZIPLINE_SANDBOX_FORWARD=${ZIPLINE_SANDBOX_FORWARD:-}
    if [[ -f "$config" ]]; then
        # User configuration lives outside the repository.
        # shellcheck source=/dev/null
        source "$config" || die "failed to load $config"
    fi
    # A running tmux server may still export the old fixed VM defaults.
    # Reject any other value rather than silently changing the launch policy.
    [[ ${ZIPLINE_SANDBOX_BACKEND-vm} == vm && ${ZIPLINE_SANDBOX_NETWORK-none} == none ]] ||
        die 'remove obsolete ZIPLINE_SANDBOX_BACKEND and ZIPLINE_SANDBOX_NETWORK settings; use Ctrl-E for permissions'
    ZIPLINE_SANDBOX=${ZIPLINE_SANDBOX-workspace}
    if [[ ${1:-} == picker ]]; then
        # Always start on Sandbox, even after a previous Host launch.
        ZIPLINE_SANDBOX=workspace
    fi
    validate_session_config
    WORKSPACES=${ZIPLINE_WORKSPACES%/}
    [[ "$WORKSPACES" == /* ]] || die 'ZIPLINE_WORKSPACES must be an absolute path'
    if ! declare -p ZIPLINE_ROOTS >/dev/null 2>&1; then
        ZIPLINE_ROOTS=("$HOME" "$HOME/personal" "$HOME/work" "$WORKSPACES" "$WORKSPACES/learn" "$HOME/.dotfiles")
    fi
    CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/zipline"
    REPO_CACHE="$CACHE_DIR/repos.json"
}

validate_session_config() {
    case $ZIPLINE_SANDBOX in
        false) ;;
        workspace)
            ZIPLINE_EDITOR=${ZIPLINE_EDITOR:-nvim}
            [[ $ZIPLINE_EDITOR == nvim || $ZIPLINE_EDITOR == vim ]] || die 'workspace editor must be nvim or vim' ;;
        *) die 'ZIPLINE_SANDBOX must be false or workspace' ;;
    esac
    ZIPLINE_EDITOR=${ZIPLINE_EDITOR:-vim}
    if [[ $ZIPLINE_SANDBOX != false ]]; then
        [[ $ZIPLINE_AGENT =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$ ]] || die 'sandbox agent must be a single executable name'
    fi
    if [[ -n $ZIPLINE_SANDBOX_FORWARD ]]; then
        [[ $ZIPLINE_SANDBOX == workspace ]] || die 'port forwarding requires a sandboxed workspace'
        [[ $ZIPLINE_SANDBOX_FORWARD =~ ^[1-9][0-9]{3,4}$ ]] || die 'invalid workspace port'
        (( ZIPLINE_SANDBOX_FORWARD >= 1024 && ZIPLINE_SANDBOX_FORWARD <= 65535 )) || die 'invalid workspace port'
    fi
}
