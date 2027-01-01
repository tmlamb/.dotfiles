ensure_gh_auth() {
    if gh auth status >/dev/null 2>&1; then
        return 0
    fi

    printf 'GitHub CLI is not authenticated. Launching gh auth login...\n' >&2
    gh auth login || die "gh auth login failed"
    gh auth status >/dev/null 2>&1 || die "gh authentication is still unavailable"
}

repo_name_from_url() {
    local url="$1"
    local name

    url="${url%/}"
    name="${url##*/}"
    name="${name%.git}"
    printf '%s\n' "$name"
}

refresh_repo_cache() {
    require_command gh
    ensure_gh_auth >&2
    mkdir -p "$CACHE_DIR" || die "failed to create cache directory: $CACHE_DIR"

    local tmp_dir user_repos combined
    tmp_dir=$(mktemp -d "$CACHE_DIR/tmp.XXXXXX") || die "failed to create cache temp directory"
    user_repos="$tmp_dir/user-repos.json"
    combined="$tmp_dir/repos.json"

    printf 'Refreshing GitHub repo cache...\n' >&2

    if ! gh api --paginate -X GET /user/repos \
        -f affiliation=owner \
        -f visibility=all \
        -f per_page=100 \
        --jq '.[] | select(.owner.login == "tmlamb") | {full_name, name, ssh_url, html_url, source: "user:tmlamb"}' \
        >"$user_repos"; then
        rm -rf "$tmp_dir"
        die "failed to fetch tmlamb repositories"
    fi

    if ! jq -s 'unique_by(.full_name) | sort_by(.full_name)' "$user_repos" >"$combined"; then
        rm -rf "$tmp_dir"
        die "failed to build repo cache"
    fi

    mv "$combined" "$REPO_CACHE" || {
        rm -rf "$tmp_dir"
        die "failed to update repo cache"
    }

    rm -rf "$tmp_dir"
}

repo_cache_lines() {
    [[ -s "$REPO_CACHE" ]] || return 0
    zipline_query repos <"$REPO_CACHE"
}

choose_repo() {
    local rows output line repo_url repo_name

    # Keep custom URLs available without installing or signing into GitHub CLI.
    if [[ ! -s "$REPO_CACHE" ]] && gh auth status >/dev/null 2>&1; then
        refresh_repo_cache
    fi

    while true; do
        # Node restores tty settings on exit, even when only stderr is a tty.
        # Finish the query before fzf switches to raw input, including on refresh.
        rows=$(repo_cache_lines) || return 1
        output=$(printf '%s' "$rows" | launch_fzf \
            --prompt='repo> ' \
            --delimiter=$'\t' \
            --with-nth=1 \
            --expect=ctrl-n,ctrl-r \
            --header='ctrl-n: custom repo URL | ctrl-r: refresh cache' || true)

        [[ -n "$output" ]] || exit 0
        parse_fzf_output "$output" ctrl-n ctrl-r

        case "$fzf_key" in
            ctrl-r)
                refresh_repo_cache
                continue
                ;;
            ctrl-n)
                repo_url=$(prompt_required 'full repository URL') || exit 0
                repo_name=$(repo_name_from_url "$repo_url")
                repo_name="${repo_name:-repo}"
                printf '%s\t%s\n' "$repo_url" "$repo_name"
                return 0
                ;;
        esac

        line="$fzf_value"
        [[ -n "$line" ]] || exit 0

        repo_url=$(printf '%s\n' "$line" | cut -f3)
        repo_name=$(printf '%s\n' "$line" | cut -f4)

        [[ -n "$repo_url" && -n "$repo_name" ]] || die "invalid repo selection"
        printf '%s\t%s\n' "$repo_url" "$repo_name"
        return 0
    done
}

create_repo_flow() {
    local repo_selection repo_url repo_name dir_name repo_dir worktree_path status
    # Nested clone-only calls inherit the enclosing context picker's mode.
    if [[ ${1:-} == picker ]]; then local launch_picker=picker; fi

    mkdir -p "$WORKSPACES" || die "failed to create workspaces directory: $WORKSPACES"

    repo_selection=$(choose_repo)
    status=$?
    [[ $status -eq 0 ]] || exit "$status"
    [[ -n "$repo_selection" ]] || exit 0

    repo_url=$(printf '%s\n' "$repo_selection" | cut -f1)
    repo_name=$(printf '%s\n' "$repo_selection" | cut -f2)

    dir_name=$(prompt_unique_child_dir "$WORKSPACES" "$repo_name" 'directory name') || exit 0
    repo_dir="$WORKSPACES/$dir_name"
    worktree_path=$(setup_bare_repo "$repo_url" "$repo_dir")
    status=$?
    [[ $status -eq 0 ]] || exit "$status"

    [[ -n $worktree_path && ${1:-} != clone-only ]] || return 0
    if [[ ${launch_picker:-} == picker ]]; then finish_workspace_picker; fi
    open_tmux_session "$worktree_path" already-fetched
}
