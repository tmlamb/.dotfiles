fetch_origin() {
    zipline_git -C "$1" fetch --prune --no-recurse-submodules origin >&2
}

worktree_in_use() {
    local dir="$1" pane scopes
    # Every member remains live even after its editor closes, and a session
    # rename does not revoke grants. An incomplete scope cannot prove safety.
    if scopes=$(tmux list-sessions -F '#{@zipline-sandbox}' 2>/dev/null); then
        jq -es --arg path "$dir" 'all(.[]; (.worktrees | type == "array" and index($path) == null))' \
            <<<"$scopes" >/dev/null 2>&1 || return 0
    fi
    tmux has-session -t="$(session_name_for_dir "$dir")" 2>/dev/null && return 0
    while IFS= read -r pane; do
        [[ "$pane" == "$dir" || "$pane" == "$dir/"* ]] && return 0
    done < <(tmux list-panes -a -F '#{pane_current_path}' 2>/dev/null)
    return 1
}

git_operation_clear() {
    local git_dir marker
    git_dir=$(zipline_git -C "$1" rev-parse --absolute-git-dir) || return 1
    for marker in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD REBASE_HEAD BISECT_START rebase-merge rebase-apply sequencer; do
        [[ -e "$git_dir/$marker" ]] && return 1
    done
    return 0
}

fast_forward_worktree() {
    local dir="$1" upstream="${2:-}" status
    if worktree_in_use "$dir"; then
        printf 'Fetch only: %s is in use by tmux.\n' "$dir" >&2
        return 0
    fi
    zipline_git -C "$dir" symbolic-ref -q HEAD >/dev/null || return 0
    if [[ -z "$upstream" ]]; then
        upstream=$(zipline_git -C "$dir" rev-parse --symbolic-full-name '@{upstream}' 2>/dev/null) || return 0
    fi
    [[ "$upstream" == refs/remotes/origin/* ]] || return 0
    zipline_git -C "$dir" show-ref --verify --quiet "$upstream" || return 0
    zipline_git -C "$dir" merge-base --is-ancestor "$upstream" HEAD && return 0

    git_operation_clear "$dir" || return 0
    status=$(zipline_git -C "$dir" status --porcelain --untracked-files=normal --ignore-submodules=none) || return 0
    if [[ -n "$status" ]]; then
        printf 'Fetch only: %s has local changes.\n' "$dir" >&2
        return 0
    fi

    if ! zipline_git -C "$dir" merge-base --is-ancestor HEAD "$upstream"; then
        printf 'Warning: %s diverged from %s; keeping local commits.\n' "$dir" "$upstream" >&2
        return 0
    fi
    zipline_git -C "$dir" merge --ff-only --no-autostash --no-overwrite-ignore "$upstream" >&2 \
        || printf 'Warning: could not fast-forward %s to %s; keeping local commits.\n' "$dir" "$upstream" >&2
}

sync_worktree() {
    local dir branch=${2:-}
    dir=$(zipline_git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 0
    # Never update a parent repository for a stale context entry or an arbitrary subdirectory.
    [[ "$dir" -ef "$1" ]] || return 0
    if fetch_origin "$dir"; then
        if [[ -n "$branch" && "$(branch_for_worktree "$dir")" != "$branch" ]]; then
            printf 'Fetch only: %s is not on the context branch %s.\n' "$dir" "$branch" >&2
            return 0
        fi
        fast_forward_worktree "$dir" "${branch:+refs/remotes/origin/$branch}"
    else
        printf 'Warning: failed to fetch origin for %s; keeping local state.\n' "$dir" >&2
        return 1
    fi
}

sync_context() {
    local dir pid branch result=0
    local -a jobs=()
    is_context_dir "$1" || die "invalid context: $1"
    branch=$(jq -er '.branch' "$1/.zipline.json") || die 'missing context branch'
    while IFS= read -r dir; do
        if [[ ! -d "$dir" ]]; then
            printf 'Skipping missing context worktree: %s\n' "$dir" >&2
            result=1
            continue
        fi
        sync_worktree "$dir" "$branch" &
        jobs+=("$!")
    done < <(jq -r '[.repos[].worktree_dir] | unique[]' "$1/.zipline.json")
    for pid in "${jobs[@]}"; do
        wait "$pid" || result=1
    done
    return "$result"
}

sync_current() {
    local dir
    if dir=$(find_context_root "$(pwd -P)"); then
        sync_context "$dir"
    elif dir=$(zipline_git rev-parse --show-toplevel 2>/dev/null); then
        sync_worktree "$dir"
    else
        die 'run zipline sync inside a worktree or context'
    fi
}
