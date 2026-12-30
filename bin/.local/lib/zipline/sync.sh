fetch_origin() {
    zipline_git -C "$1" fetch --prune --no-recurse-submodules origin >&2
}

worktree_in_use() {
    local dir="$1" pane scopes name
    # Every member remains live even after its editor closes, and a session
    # rename does not revoke grants. An incomplete scope cannot prove safety.
    if scopes=$(tmux list-sessions -F '#{@zipline-sandbox}' 2>/dev/null); then
        jq -es --arg path "$dir" '
            def overlaps($root): $root == $path or ($root | startswith($path + "/")) or ($path | startswith($root + "/"));
            all(.[]; (.worktrees | type == "array") and
                (if .kind == "directory" then (.selected | type == "string") and (overlaps(.selected) | not)
                 else (.worktrees | length > 0 and all(.[]; overlaps(.) | not)) end))' \
            <<<"$scopes" >/dev/null 2>&1 || return 0
    fi
    name=$(session_name_for_dir "$dir") || return 0
    session_id_for_name "$name" >/dev/null && return 0
    while IFS= read -r pane; do
        [[ "$pane" == "$dir" || "$pane" == "$dir/"* ]] && return 0
    done < <(tmux list-panes -a -F '#{pane_current_path}' 2>/dev/null)
    return 1
}

fast_forward_worktree() {
    local dir=$1 upstream
    if worktree_in_use "$dir"; then
        printf 'Fetch only: %s is in use by tmux.\n' "$dir" >&2
        return 0
    fi
    upstream=$(git_task fast-forward "$dir" "${2:-}") || return 0
    merge_if_idle "$dir" "$upstream"
}

merge_if_idle() {
    local dir=$1 upstream=$2
    [[ $upstream == refs/remotes/origin/* ]] || return 0
    # Status may be slow on a large checkout. A user could have opened a
    # workspace while it was running.
    if worktree_in_use "$dir"; then
        printf 'Fetch only: %s became active during sync.\n' "$dir" >&2
        return 0
    fi
    zipline_git -C "$dir" merge --ff-only --no-autostash --no-overwrite-ignore "$upstream" >&2 \
        || printf 'Warning: could not fast-forward %s to %s; keeping local commits.\n' "$dir" "$upstream" >&2
}

sync_worktree() {
    local dir upstream active=idle
    dir=$(realpath -e -- "$1") || return 1
    if worktree_in_use "$dir"; then active=busy; fi
    upstream=$(git_task sync "$dir" "${2:-}" "$active") || return 1
    merge_if_idle "$dir" "$upstream"
}

sync_context() {
    local dir pid branch data paths result=0
    local -a jobs=()
    data=$(context_snapshot "$WORKSPACES" "$1") || die "invalid context membership: $1"
    branch=$(jq -er '.branch' <<<"$data") || die 'missing context branch'
    paths=$(jq -r '.repos[].worktree_dir' <<<"$data") || die 'invalid context worktrees'
    while IFS= read -r dir; do
        if [[ ! -d "$dir" ]]; then
            printf 'Skipping missing context worktree: %s\n' "$dir" >&2
            result=1
            continue
        fi
        sync_worktree "$dir" "$branch" &
        jobs+=("$!")
    done <<<"$paths"
    for pid in "${jobs[@]}"; do
        wait "$pid" || result=1
    done
    return "$result"
}

sync_current() {
    local dir
    printf 'Zipline: sync updates host checkouts only. Use git pull inside the VM with GitHub access enabled via Ctrl-E.\n' >&2
    if dir=$(find_context_root "$(pwd -P)"); then
        sync_context "$dir"
    elif dir=$(zipline_git rev-parse --show-toplevel 2>/dev/null); then
        sync_worktree "$dir"
    else
        die 'run zipline sync inside a worktree or context'
    fi
}
