open_worktree() {
    local root=${1:-} output path launch=sync
    # Nested command substitutions share the picker's mode file, not shell variables.
    local launch_picker=${2:-}
    if [[ -z "$root" ]]; then
        root=$(find_project_root "$(pwd -P)") || root=$(select_repo_root) || return 0
    fi
    output=$(list_worktrees "$root" | launch_fzf --prompt="${root##*/} worktree> " \
        --delimiter=$'\t' --with-nth=1,3 --expect=ctrl-n --header='ctrl-n: add worktree' || true)
    [[ -n "$output" ]] || return 0
    parse_fzf_output "$output" ctrl-n
    if [[ "$fzf_key" == ctrl-n ]]; then
        path=$(choose_branch_for_repo "$root") || return $?
        [[ -n "$path" ]] || return 0
        launch=already-fetched
    else
        path=$(cut -f2 <<<"$fzf_value")
    fi
    if [[ $launch_picker == picker ]]; then finish_workspace_picker; fi
    open_tmux_session "$path" "$launch"
}

fetch_for_selection() {
    if fetch_origin "$1"; then
        return 0
    fi
    printf 'Warning: fetch failed for %s; using cached branches.\n' "$1" >&2
    return 1
}

# Both interactive and context flows reuse registered worktrees before adding one.
prepare_worktree() {
    local root="$1" branch="$2" path="$3" fetched="$4" base
    [[ ${path%/*} == "$root" && ! -L $path ]] || die 'expected a direct worktree child'
    if [[ -e "$path" ]]; then
        [[ "$(branch_for_worktree "$path")" == "$branch" && -f "$path/.git" ]] \
            && [[ "$(zipline_git -C "$path" rev-parse --path-format=absolute --git-common-dir)" -ef "$root/.bare" ]] \
            || die "cannot use $path: not a worktree of $root on $branch"
    elif zipline_git -C "$root" show-ref --verify --quiet "refs/heads/$branch"; then
        zipline_git -C "$root" worktree add -- "$path" "$branch" >&2 || die "cannot check out $branch"
    elif zipline_git -C "$root" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        zipline_git -C "$root" worktree add --track -b "$branch" -- "$path" "origin/$branch" >&2 || die "cannot track origin/$branch"
    else
        base=$(get_default_branch "$root") || die 'cannot determine default branch'
        base=$(new_branch_base "$root" "$base") || die 'cannot resolve default branch'
        zipline_git -C "$root" worktree add --no-track -b "$branch" -- "$path" "$base" >&2 || die "cannot create $branch"
    fi
    if [[ "$fetched" == true ]]; then
        fast_forward_worktree "$path" "refs/remotes/origin/$branch"
    fi
    printf '%s\n' "$path"
}

context_worktree() {
    local root="$1" branch="$2" path name current fetched=false
    fetch_for_selection "$root" && fetched=true
    while IFS=$'\t' read -r name path current; do
        if [[ "$current" == "$branch" ]]; then
            prepare_worktree "$root" "$branch" "$path" "$fetched"
            return
        fi
    done < <(list_worktrees "$root")
    prepare_worktree "$root" "$branch" "$root/${branch//\//-}" "$fetched"
}

choose_branch_for_repo() {
    local root="$1" output branch path name fetched=false
    local -A checked_out=()
    fetch_for_selection "$root" && fetched=true
    while IFS=$'\t' read -r name path branch; do
        [[ -n "$branch" ]] && checked_out["$branch"]=$path
    done < <(list_worktrees "$root")
    output=$(list_branches "$root" | while IFS= read -r branch; do
        printf '%s\t%s\n' "$branch" "${checked_out[$branch]:-}"
    done | launch_fzf --prompt="${root##*/} branch> " --expect=ctrl-n --header='ctrl-n: create branch from default branch' || true)
    [[ -n "$output" ]] || return 0
    parse_fzf_output "$output" ctrl-n
    if [[ "$fzf_key" == ctrl-n ]]; then
        branch=$(prompt_required 'new branch name') || return 0
        zipline_git check-ref-format --branch "$branch" >/dev/null || die "invalid branch: $branch"
    else
        branch=${fzf_value%%$'\t'*}
    fi
    [[ -n "$branch" ]] || return 0
    path=${checked_out[$branch]:-}
    if [[ -z "$path" ]]; then
        name=$(prompt_unique_child_dir "$root" "${branch//\//-}" 'worktree dir') || return 0
        path="$root/$name"
    fi
    prepare_worktree "$root" "$branch" "$path" "$fetched"
}
