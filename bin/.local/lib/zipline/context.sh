is_context_dir() {
    [[ -f "$1/.zipline.json" ]] && jq -e '
        .version == 1 and .type == "context" and (.name | type == "string") and
        (.branch | type == "string" and length > 0) and (.repos | type == "array") and
        all(.repos[]; (.repo_root | startswith("/")) and (.worktree_dir | startswith("/")))
    ' "$1/.zipline.json" >/dev/null 2>&1
}

find_context_root() {
    local dir="$1"
    while [[ -n "$dir" && "$dir" != / ]]; do
        if is_context_dir "$dir"; then
            printf '%s\n' "$dir"
            return
        fi
        dir=${dir%/*}
    done
    return 1
}

list_contexts() {
    local file dir
    for file in "$WORKSPACES"/{*,.[!.]*,..?*}/.zipline.json; do
        dir=${file%/*}
        [[ $dir != *[[:cntrl:]]* ]] || continue
        is_context_dir "$dir" || continue
        printf '%s\n' "$dir"
    done
}

contexts_for_worktree() {
    local dir
    while IFS= read -r dir; do
        if jq -e --arg path "$1" 'any(.repos[]; .worktree_dir == $path)' "$dir/.zipline.json" >/dev/null; then
            printf '%s\n' "$dir"
        fi
    done < <(list_contexts)
}

matching_context_for_worktree() {
    local -a matches
    mapfile -t matches < <(contexts_for_worktree "$1")
    # Never pick an arbitrary agent scope when a worktree belongs to several contexts.
    if (( ${#matches[@]} == 1 )); then printf '%s\n' "${matches[0]}"; fi
}

current_contexts() {
    local root
    if ! find_context_root "$(pwd -P)" && root=$(zipline_git rev-parse --show-toplevel 2>/dev/null); then
        contexts_for_worktree "$root"
    fi
}

is_archived_context() {
    [[ -f "$1/.zipline.json" ]] && jq -e '.type == "context" and .archived == true' "$1/.zipline.json" >/dev/null 2>&1
}

context_command() {
    local action="$1" dir visibility=archive metadata
    local -a matches=()
    case "$action" in
        new) create_context_flow; return ;;
        ''|add|remove|archive|restore|delete) ;;
        *) die "unknown context command: $action" ;;
    esac
    mapfile -t matches < <(current_contexts)
    if (( ${#matches[@]} == 0 )); then
        if [[ -z "$action" ]]; then create_context_flow; return; fi
        mapfile -t matches < <(list_contexts)
        (( ${#matches[@]} )) || die 'no contexts found; run zipline context new'
    fi
    if (( ${#matches[@]} == 1 )); then
        dir=${matches[0]}
    else
        dir=$(printf '%s\n' "${matches[@]}" | fzf --prompt='context> ') || return 0
    fi
    if [[ -z "$action" ]]; then
        is_archived_context "$dir" && visibility=restore
        action=$(printf '%s\n' 'add repository' 'remove repository' 'sync repositories' "$visibility context" 'delete context' | \
            fzf --prompt="${dir##*/} context> ") || return 0
        action=${action%% *}
    fi
    case "$action" in
        add) add_repo_flow "$dir" ;;
        remove) remove_repo_flow "$dir" ;;
        sync) sync_context "$dir" ;;
        restore)
            metadata=$(jq 'del(.archived)' "$dir/.zipline.json") || die "cannot restore context: $dir"
            write_context_metadata "$dir" "$metadata"
            ;;
        archive|delete) finish_context_flow "$dir" "$action" ;;
    esac
}

# Print a reason to keep the worktree, or nothing if it is safe to remove.
worktree_keep_reason() {
    local dir="$1" root="$2" path="$3" branch="$4" other common status refs head
    if [[ ! -d "$path" || -L "$path" || ! -f "$path/.git" || -L "$root" || ! -d "$root/.bare" ||
          ! "${root%/*}" -ef "$WORKSPACES" || ! "${path%/*}" -ef "$root" ]] ||
        ! common=$(zipline_git -C "$path" rev-parse --path-format=absolute --git-common-dir) ||
        [[ ! "$common" -ef "$root/.bare" || "$(branch_for_worktree "$path")" != "$branch" ]]; then
        echo 'missing or mismatched context worktree'; return
    fi
    while IFS= read -r other; do
        [[ "$other" -ef "$dir" ]] && continue
        echo "also used by $other"; return
    done < <(contexts_for_worktree "$path")

    head=$(zipline_git -C "$path" rev-parse --verify HEAD) || return 1

    # A new context branch may lack an upstream but still point at a pushed commit.
    # Refresh origin first so stale remote-tracking refs cannot authorize deletion.
    if ! GIT_TERMINAL_PROMPT=0 zipline_git -C "$path" fetch --quiet --prune --no-tags --no-recurse-submodules \
        origin '+refs/heads/*:refs/remotes/origin/*'; then
        echo 'cannot verify commits on origin'; return
    fi
    refs=$(zipline_git -C "$path" for-each-ref --contains="$head" --format='%(refname)' refs/remotes/origin/) || return 1
    if [[ -z "$refs" ]]; then echo 'unpushed commits'; return; fi
    if [[ "$(zipline_git -C "$path" rev-parse --verify HEAD)" != "$head" || "$(branch_for_worktree "$path")" != "$branch" ]]; then
        echo 'checkout changed during verification'; return
    fi
    if ! git_operation_clear "$path"; then echo 'Git operation in progress or unknown'; return; fi
    status=$(zipline_git -C "$path" status --porcelain --untracked-files=normal --ignored --ignore-submodules=none) || return 1
    if [[ -n "$status" ]]; then echo 'uncommitted, untracked or ignored files'; return; fi
    if worktree_in_use "$path"; then echo 'still open in a tmux session'; fi
}

confirm_session_clean() {
    local reason
    if ! reason=$(session_editors_clean "$1"); then
        printf 'Warning: %s. %s Leaving the tmux session open.\n' "$reason" "$2" >&2
        read -r -p 'Press Enter to continue.' </dev/tty || true
        return 1
    fi
}

finish_context_flow() {
    local dir="$1" action="$2" session answer branch metadata
    [[ ! -L "$dir" && ! -L "$dir/.zipline.json" && "${dir%/*}" -ef "$WORKSPACES" ]] || die "invalid context: $dir"
    is_context_dir "$dir" || die "invalid context: $dir"
    session=$(context_session_id "$dir") || session=''
    if [[ -n "$session" ]]; then
        printf 'Warning: this will close tmux session %s and all its windows.\n' "$session" >&2
    fi
    if [[ "$action" == delete ]]; then
        if [[ -n $session && -n $(tmux show-options -qv -t "$session" @zipline-sandbox) ]]; then
            printf 'Zipline: close the sandboxed context session before deleting its worktrees.\n' >&2
            return 1
        fi
        branch=$(jq -er '.branch' "$dir/.zipline.json") || die 'missing context branch'
        printf 'Delete context %s and its clean, pushed worktrees on %s? [y/N] ' "$dir" "$branch" >&2
    elif [[ -n "$session" ]]; then
        printf 'Archive context %s? [y/N] ' "$dir" >&2
    fi
    if [[ "$action" == delete || -n "$session" ]]; then
        read -r answer </dev/tty || return 0
        [[ "$answer" == [yY] || "$answer" == yes ]] || return 0
    fi

    if [[ "$action" == delete ]]; then
        # Protect unsaved edits before touching any worktree, then check again
        # after potentially slow fetches and warning prompts.
        [[ -z "$session" ]] || confirm_session_clean "$session" 'Deletion cancelled.' || return 1
        delete_context_files "$dir" || return 1
    else
        metadata=$(jq '.archived = true' "$dir/.zipline.json") || die "cannot archive context: $dir"
        write_context_metadata "$dir" "$metadata"
    fi
    if [[ -n "$session" ]]; then
        confirm_session_clean "$session" 'Context updated.' || return 0
        close_tmux_session "$session"
    fi
}

delete_context_files() (
    local dir="$1" root path reason agents="$1/AGENTS.md" warned=false

    # The picker may have been opened from a directory we are about to remove.
    cd -- "$WORKSPACES" || die 'cannot enter workspaces directory'
    while IFS=$'\t' read -r root path; do
        reason=$(worktree_keep_reason "$dir" "$root" "$path" "$branch") || reason='Git safety check failed'
        if [[ -z "$reason" ]]; then
            zipline_git -C "$root/.bare" worktree remove -- "$path" && continue
            reason='Git refused removal'
        fi
        printf 'Warning: keeping %s: %s.\n' "$path" "$reason" >&2
        warned=true
    done < <(jq -r '.repos[] | [.repo_root, .worktree_dir] | @tsv' "$dir/.zipline.json")

    if [[ -f "$agents" && ! -L "$agents" && "$(head -n 1 "$agents")" == '<!-- Generated by Zipline from .zipline.json. Do not edit. -->' ]]; then
        rm -- "$agents" || die "cannot remove $agents"
    fi
    rm -- "$dir/.zipline.json" || die "cannot remove context metadata: $dir"
    if ! rmdir -- "$dir" 2>/dev/null; then
        printf 'Warning: kept %s and its remaining files.\n' "$dir" >&2
        warned=true
    fi
    if [[ "$warned" == true ]]; then
        read -r -p 'Press Enter to continue.' </dev/tty || true
    fi
)

write_context_metadata() {
    local dir="$1" metadata="$2" tmp
    tmp=$(mktemp "$dir/.zipline.json.XXXXXX") || die 'cannot create temporary metadata'
    if ! printf '%s\n' "$metadata" >"$tmp" || ! mv "$tmp" "$dir/.zipline.json"; then
        rm -f "$tmp"
        die "failed to update $dir/.zipline.json"
    fi
}

save_context() {
    write_context_metadata "$1" "$2"
    regenerate_context_files "$1"
}

regenerate_context_files() {
    local context_dir="$1"
    local context_file="$context_dir/.zipline.json"
    local agents="$context_dir/AGENTS.md" tmp
    local marker='<!-- Generated by Zipline from .zipline.json. Do not edit. -->'

    if [[ -L "$agents" ]] || { [[ -e "$agents" ]] && [[ "$(head -n 1 "$agents")" != "$marker" ]]; }; then
        die "refusing to overwrite custom instructions: $agents"
    fi
    is_context_dir "$context_dir" || die "invalid context metadata: $context_file"
    tmp=$(mktemp "$context_dir/.AGENTS.md.XXXXXX") || die "failed to create temporary instructions"
    if ! jq -r --arg marker "$marker" '
        $marker, "", "# Context: \(.name)", "", "Shared branch: `\(.branch)`", "",
        "Work directly in the listed worktrees. Treat each repository independently.", "",
        "- Read AGENTS.md in each worktree, if present, before editing files there.",
        "- Run Git commands, tests, and builds from the relevant worktree.",
        "- Do not modify other worktrees or branches unless explicitly requested.",
        (.repos[] | "", "## \(.repo_root | split("/") | last)", "",
            "- Worktree: `\(.worktree_dir)`")
    ' "$context_file" >"$tmp" || ! mv "$tmp" "$agents"; then
        rm -f "$tmp"
        die "failed to update $agents"
    fi
}

select_repo_root() {
    local output
    output=$(list_repo_roots | fzf --prompt='repo> ' --delimiter=$'\t' --with-nth=1) || return 1
    printf '%s\n' "${output#*$'\t'}"
}

list_context_candidates() {
    local exclude_context_dir="$1" alias repo_root
    list_repo_roots | while IFS=$'\t' read -r alias repo_root; do
        if [[ -n "$exclude_context_dir" ]] && jq -e --arg root "$repo_root" \
            'any(.repos[]; .repo_root == $root)' "$exclude_context_dir/.zipline.json" >/dev/null; then
            continue
        fi
        printf '%s\t%s\n' "$alias" "$repo_root"
    done
}

pick_context_repos() {
    local dir="${1:-}" header='tab: select | ctrl-n: clone repository'

    # Reload the same filtered list and preserve Tab selections by repo name.
    # fzf expands these variables in its child shell.
    # shellcheck disable=SC2016
    local init='source "$ZIPLINE_SCRIPT"; load_config' reload='list_context_candidates "$ZIPLINE_CONTEXT_DIR"'
    list_context_candidates "$dir" | ZIPLINE_SCRIPT="$(realpath "$0")" ZIPLINE_CONTEXT_DIR="$dir" \
        fzf --multi --prompt='repos> ' --delimiter=$'\t' --with-nth=1 --id-nth=1 \
            --header="$header" --with-shell='bash -c' --bind='tab:toggle+up,btab:toggle+down' \
            --bind="ctrl-n:execute($init; create_repo_flow clone-only)+clear-query+reload-sync($init; $reload)"
}

with_context_repos() {
    local metadata="$1" branch="$2" selected="$3" alias root path
    while IFS=$'\t' read -r alias root; do
        path=$(context_worktree "$root" "$branch") || die "cannot prepare $alias on $branch"
        metadata=$(jq --arg root "$root" --arg path "$path" \
            '.repos += [{repo_root: $root, worktree_dir: $path}]' <<<"$metadata") || die "cannot add $alias"
    done <<<"$selected"
    printf '%s\n' "$metadata"
}

create_context_flow() {
    local name dir selected branch metadata
    mkdir -p "$WORKSPACES" || die "failed to create workspaces directory: $WORKSPACES"
    name=$(prompt_unique_child_dir_required "$WORKSPACES" 'context directory') || return 0
    dir="$WORKSPACES/$name"
    selected=$(pick_context_repos) || return 0
    [[ -n "$selected" ]] || return 0
    branch=$(prompt_with_default 'branch for all repositories' "$name") || return 0
    zipline_git check-ref-format --branch "$branch" >/dev/null || die "invalid branch: $branch"
    metadata=$(jq -n --arg name "$name" --arg branch "$branch" \
        '{version: 1, type: "context", name: $name, branch: $branch, repos: []}') || die 'cannot initialize context'

    metadata=$(with_context_repos "$metadata" "$branch" "$selected") || return 1

    mkdir "$dir" || die "failed to create context directory: $dir"
    save_context "$dir" "$metadata"
    open_tmux_session "$dir" already-fetched
}

add_repo_flow() {
    local dir="$1" selected root path branch metadata previous_count
    selected=$(pick_context_repos "$dir") || return 0
    [[ -n "$selected" ]] || return 0
    metadata=$(<"$dir/.zipline.json")
    branch=$(jq -er '.branch' <<<"$metadata") || die 'missing context branch'
    zipline_git check-ref-format --branch "$branch" >/dev/null || die "invalid branch: $branch"
    previous_count=$(jq '.repos | length' <<<"$metadata") || die 'invalid context metadata'
    metadata=$(with_context_repos "$metadata" "$branch" "$selected") || return 1
    save_context "$dir" "$metadata"

    while IFS=$'\t' read -r root path; do
        add_editor_window "$root" "$path" "$dir"
    done < <(jq -r --argjson start "$previous_count" \
        '.repos[$start:][] | [.repo_root, .worktree_dir] | @tsv' <<<"$metadata")
}

remove_repo_flow() {
    local dir="$1" output root metadata
    output=$(jq -r '.repos[] | [(.repo_root | split("/") | last), .repo_root] | @tsv' "$dir/.zipline.json" \
        | fzf --prompt='remove repo> ' --delimiter=$'\t' --with-nth=1) || return 0
    [[ -n "$output" ]] || return 0
    root=${output#*$'\t'}
    metadata=$(jq --arg root "$root" 'del(.repos[] | select(.repo_root == $root))' "$dir/.zipline.json") || die "cannot remove $root"
    save_context "$dir" "$metadata"
}
