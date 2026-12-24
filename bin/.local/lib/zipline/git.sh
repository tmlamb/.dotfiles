# Keep overrides local to Git management, never the user's shells or tmux.
# hooksPath covers file hooks; newer Git also supports configured event hooks.
zipline_git() {
    local event
    local -a options=(-c core.hooksPath=/dev/null -c core.fsmonitor=false)
    for event in post-checkout post-merge post-index-change reference-transaction \
        pre-auto-gc pre-merge-commit prepare-commit-msg commit-msg post-commit; do
        options+=(-c "hook.$event.enabled=false")
    done
    command git "${options[@]}" "$@"
}

safe_remove_new_repo_dir() {
    local repo_dir="$1"

    case "$repo_dir" in
        "$WORKSPACES"/*)
            rm -rf "$repo_dir"
            ;;
        *)
            printf 'Refusing to clean up unexpected path: %s\n' "$repo_dir" >&2
            ;;
    esac
}

get_default_branch() {
    local project_root="$1"
    local bare_dir="$project_root/.bare"
    local branch

    branch=$(zipline_git -C "$bare_dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    branch="${branch#refs/heads/}"
    if [[ -n "$branch" ]]; then
        printf '%s\n' "$branch"
        return 0
    fi

    branch=$(zipline_git -C "$project_root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
    branch="${branch#origin/}"
    if [[ -n "$branch" ]]; then
        printf '%s\n' "$branch"
        return 0
    fi

    branch=$(zipline_git -C "$project_root" branch -r --format='%(refname:short)' 2>/dev/null | sed 's#^origin/##' | sed '/^HEAD$/d' | sort -u | fzf --prompt='default branch> ' || true)
    [[ -n "$branch" ]] || return 1
    printf '%s\n' "$branch"
}

resolve_branch_ref() {
    local project_root="$1"
    local branch="$2"

    if zipline_git -C "$project_root" show-ref --verify --quiet "refs/heads/$branch"; then
        printf '%s\n' "$branch"
    elif zipline_git -C "$project_root" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        printf '%s\n' "origin/$branch"
    else
        printf '%s\n' "$branch"
    fi
}

new_branch_base() {
    local root="$1" branch="$2" local_ref="refs/heads/$2" remote_ref="refs/remotes/origin/$2"
    if zipline_git -C "$root" show-ref --verify --quiet "$local_ref" && zipline_git -C "$root" show-ref --verify --quiet "$remote_ref"; then
        if zipline_git -C "$root" merge-base --is-ancestor "$local_ref" "$remote_ref"; then
            printf '%s\n' "$remote_ref"
            return
        elif ! zipline_git -C "$root" merge-base --is-ancestor "$remote_ref" "$local_ref"; then
            printf 'Warning: %s and origin/%s diverged; branching from local %s.\n' "$branch" "$branch" "$branch" >&2
        fi
    fi
    resolve_branch_ref "$root" "$branch"
}

branch_ref_exists() {
    local project_root="$1"
    local branch="$2"

    zipline_git -C "$project_root" show-ref --verify --quiet "refs/heads/$branch" || \
        zipline_git -C "$project_root" show-ref --verify --quiet "refs/remotes/origin/$branch"
}

setup_bare_repo() {
    local repo_url="$1"
    local repo_dir="$2"
    local bare_dir="$repo_dir/.bare"
    local default_branch branch_ref

    mkdir -p "$WORKSPACES" || die "cannot create $WORKSPACES"
    mkdir "$repo_dir" || die "failed to create repo directory: $repo_dir"

    printf 'Cloning %s into %s...\n' "$repo_url" "$repo_dir" >&2
    if ! zipline_git clone --bare -- "$repo_url" "$bare_dir" >&2; then
        safe_remove_new_repo_dir "$repo_dir"
        die "bare clone failed"
    fi

    if ! printf 'gitdir: ./.bare\n' >"$repo_dir/.git"; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to write $repo_dir/.git"
    fi

    if ! zipline_git -C "$bare_dir" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*' >&2; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to configure remote fetch refspec"
    fi

    if ! fetch_origin "$repo_dir"; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to fetch origin"
    fi

    default_branch=$(get_default_branch "$repo_dir") || {
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to determine default branch"
    }

    if branch_ref_exists "$repo_dir" "$default_branch"; then
        branch_ref=$(resolve_branch_ref "$repo_dir" "$default_branch")
        if ! zipline_git -C "$repo_dir" worktree add -- "$repo_dir/$default_branch" "$branch_ref" >&2; then
            safe_remove_new_repo_dir "$repo_dir"
            die "failed to add default branch worktree: $default_branch"
        fi
        # A bare clone does not set up upstream tracking for local branches.
        zipline_git -C "$repo_dir/$default_branch" branch --set-upstream-to="origin/$default_branch" >&2
    elif ! zipline_git -C "$repo_dir" worktree add --orphan -b "$default_branch" -- "$repo_dir/$default_branch" >&2; then
        safe_remove_new_repo_dir "$repo_dir"
        die "failed to add empty repository worktree: $default_branch"
    fi

    printf '%s\n' "$repo_dir/$default_branch"
}

list_branches() {
    local project_root="$1"

    zipline_git -C "$project_root" for-each-ref --format='%(refname:short)' refs/heads refs/remotes/origin 2>/dev/null \
        | sed 's#^origin/##' \
        | sed '/^HEAD$/d' \
        | sort -u
}

repo_alias() {
    basename "$1"
}

branch_for_worktree() {
    local worktree_dir="$1"
    local branch

    branch=$(zipline_git -C "$worktree_dir" branch --show-current 2>/dev/null || true)
    if [[ -n "$branch" ]]; then
        printf '%s\n' "$branch"
        return 0
    fi

    branch=$(zipline_git -C "$worktree_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    [[ "$branch" == "HEAD" ]] && branch=""
    printf '%s\n' "$branch"
}

list_worktrees() {
    local repo_root="$1"
    local bare_dir="$repo_root/.bare"

    zipline_git -C "$bare_dir" worktree list --porcelain -z | {
        local line path branch

        while IFS= read -r -d '' line; do
            case "$line" in
                worktree\ *)
                    path="${line#worktree }"
                    branch=""
                    ;;
                branch\ *)
                    branch="${line#branch }"
                    branch="${branch#refs/heads/}"
                    ;;
                "")
                    if [[ -n "${path:-}" && "$path" != "$bare_dir" && $path != *[[:cntrl:]]* ]]; then
                        printf '%s\t%s\t%s\n' "${path##*/}" "$path" "${branch:-}"
                    fi
                    path=""
                    branch=""
                    ;;
            esac
        done
    } | sort -u
}
