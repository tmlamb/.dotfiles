# Discovery is cheap. Validate the entire snapshot and Git registrations
# before acting on any path, without running project Git on the host.
context_json() {
    jq -cse '
        def text: type == "string" and length > 0 and all(explode[]; . >= 32 and . != 127);
        select(length == 1) | .[0] | select(
            .version == 1 and .type == "context" and (.name | text) and (.branch | text) and
            (.repos | type == "array" and length > 0) and
            (.repos | length == (unique_by(.repo_root) | length)) and
            all(.repos[]; (.repo_root | text and startswith("/")) and (.worktree_dir | text and startswith("/"))))'
}

is_context_dir() {
    [[ -d $1 && ! -L $1 && -f $1/.zipline.json && ! -L $1/.zipline.json ]] &&
        context_json <"$1/.zipline.json" >/dev/null 2>&1
}

context_rows() {
    jq -r '.repos[] | [.repo_root, .worktree_dir] | join("\t")'
}

context_snapshot() {
    local base=$1 dir=$2 manifest=$2/.zipline.json data root tree rows
    [[ ${dir%/*} == "$base" && -d $dir && -O $dir && ! -L $dir && $dir != *[[:cntrl:]]* &&
        $(realpath -e -- "$dir") == "$dir" ]] || return 1
    if (( $# == 3 )); then
        data=$(context_json <<<"$3") || return 1
    else
        [[ -f $manifest && -O $manifest && ! -L $manifest ]] || return 1
        data=$(context_json <"$manifest") || return 1
    fi
    rows=$(context_rows <<<"$data") || return 1
    while IFS=$'\t' read -r root tree; do
        [[ ${root%/*} == "$base" && $root != "$dir" && ${tree%/*} == "$root" &&
            -O $root && $(realpath -e -- "$tree") == "$tree" ]] || return 1
        /usr/bin/bash -p "$lib/vm-paths.sh" worktree "$tree" || return 1
    done <<<"$rows"
    printf '%s\n' "$data"
}

context_entries() {
    local data
    data=$(context_snapshot "$1" "$2") || return 1
    context_rows <<<"$data"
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
    local dir
    local -a matches=()
    while IFS= read -r dir; do
        is_archived_context "$dir" || matches+=("$dir")
    done < <(contexts_for_worktree "$1")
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
    local action="$1" dir visibility=archive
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
        restore) set_context_archived "$dir" false ;;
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
    metadata=$(context_snapshot "$WORKSPACES" "$dir") || die "invalid context: $dir"
    session=$(context_session_id "$dir") || session=''
    printf 'Zipline: %s affects host context files only. VM disks are retained; use vm-list and vm-recover if their host paths disappear.\n' "$action" >&2
    if [[ -n "$session" ]]; then
        printf 'Warning: this will close tmux session %s and all its windows.\n' "$session" >&2
    fi
    if [[ "$action" == delete ]]; then
        if [[ -n $session && -n $(tmux show-options -qv -t "$session" @zipline-sandbox) ]]; then
            printf 'Zipline: close the sandboxed context session before deleting its worktrees.\n' >&2
            return 1
        fi
        branch=$(jq -er '.branch' <<<"$metadata") || die 'missing context branch'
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
        delete_context_files "$dir" "$metadata" || return 1
    else
        set_context_archived "$dir" true "$metadata" || return 1
    fi
    if [[ -n "$session" ]]; then
        confirm_session_clean "$session" 'Context updated.' || return 0
        close_tmux_session "$session"
    fi
}

delete_context_files() (
    local dir="$1" root path reason agents="$1/AGENTS.md" warned=false rows
    lock_context "$dir" "$2"
    rows=$(context_rows <<<"$2") || return 1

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
    done <<<"$rows"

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

# Lock the directory, not the manifest inode that gets replaced. A stale
# picker cannot overwrite a newer membership change. Call in a subshell.
lock_context() {
    local current
    exec 9<"$1" || die 'cannot open context directory'
    flock -n 9 || die 'context is being updated; retry later'
    if [[ -n $2 ]]; then
        current=$(context_snapshot "$WORKSPACES" "$1") || die 'invalid context'
        [[ $current == "$2" ]] || die 'context changed; reopen the picker'
    elif [[ -e $1/.zipline.json || -L $1/.zipline.json ]]; then
        die 'context already exists'
    fi
}

set_context_archived() (
    local data=${3:-} tmp
    if [[ -z $data ]]; then data=$(context_snapshot "$WORKSPACES" "$1") || die 'invalid context'; fi
    lock_context "$1" "$data"
    tmp=$(mktemp "$1/.zipline.json.XXXXXXXX") || die 'cannot create temporary metadata'
    trap 'rm -f -- "$tmp"' EXIT
    jq --argjson archive "$2" 'if $archive then .archived = true else del(.archived) end' <<<"$data" >"$tmp" &&
        mv -fT -- "$tmp" "$1/.zipline.json" || die 'cannot update archive state'
)

check_generated_instructions() {
    local agents=$1/AGENTS.md
    [[ ! -L $agents && ( ! -e $agents || ( -f $agents && $(head -n 1 -- "$agents") == '<!-- Generated by Zipline from .zipline.json. Do not edit. -->' ) ) ]] ||
        die "refusing to overwrite custom instructions: $agents"
}

# The manifest is the sole grant authority. Publish it last, after both
# outputs are prepared. Restore prior instructions if the final rename fails.
save_context() (
    local dir=$1 agents=$1/AGENTS.md data tmp
    umask 077
    local marker='<!-- Generated by Zipline from .zipline.json. Do not edit. -->'
    data=$(context_snapshot "$WORKSPACES" "$dir" "$2") || die 'invalid context membership'
    lock_context "$dir" "${3:-}"
    check_generated_instructions "$dir"
    tmp=$(mktemp -d "$dir/.zipline-save.XXXXXXXX") || die 'cannot stage context'
    trap 'rm -rf -- "$tmp"' EXIT
    jq . <<<"$data" >"$tmp/manifest" || die 'cannot prepare context manifest'
    jq -r --arg marker "$marker" '
        $marker, "", "# Context: \(.name)", "", "Shared branch: `\(.branch)`", "",
        "Work directly in the listed worktrees. Treat each repository independently.", "",
        "- Read AGENTS.md in each worktree, if present, before editing files there.",
        "- Run Git commands, tests, and builds from the relevant worktree.",
        "- Do not modify other worktrees or branches unless explicitly requested.",
        (.repos[] | "", "## \(.repo_root | split("/") | last)", "",
            "- Worktree: `\(.worktree_dir)`")
    ' <<<"$data" >"$tmp/instructions" || die 'cannot prepare context instructions'
    if [[ -f $agents ]]; then cp -p -- "$agents" "$tmp/previous" || die 'cannot back up instructions'; fi
    trap '' INT TERM HUP
    mv -fT -- "$tmp/instructions" "$agents" || die 'cannot publish instructions'
    if ! mv -fT -- "$tmp/manifest" "$dir/.zipline.json"; then
        if [[ -f $tmp/previous ]]; then
            mv -fT -- "$tmp/previous" "$agents" || { trap - EXIT; die "recover instructions from $tmp/previous"; }
        else
            rm -f -- "$agents"
        fi
        die 'cannot publish context membership'
    fi
)

regenerate_context_files() {
    local data
    data=$(context_snapshot "$WORKSPACES" "$1") || die 'invalid context'
    save_context "$1" "$data" "$data"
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
    local dir="${1:-}" bindings='tab:toggle+up,btab:toggle+down' refresh=''

    # Reload the same filtered list and preserve selections by repo name.
    # fzf expands these variables in its child shell.
    # shellcheck disable=SC2016
    local init='source "$ZIPLINE_SCRIPT"; load_config' reload='list_context_candidates "$ZIPLINE_CONTEXT_DIR"'
    if [[ ${launch_picker:-} == picker ]]; then
        bindings='tab:toggle+up'
        # Ctrl-N runs in a new shell and may change the shared picker mode.
        init+=' picker; launch_picker=picker'
        # shellcheck disable=SC2016
        refresh='+transform-footer(source "$ZIPLINE_SCRIPT"; workspace_footer dir)'
    fi
    list_context_candidates "$dir" | ZIPLINE_SCRIPT="$(realpath "$0")" ZIPLINE_CONTEXT_DIR="$dir" \
        launch_fzf --multi --prompt='repos> ' --delimiter=$'\t' --with-nth=1 --id-nth=1 \
            --header='tab: select | ctrl-n: clone repository' --with-shell='bash -c' --bind="$bindings" \
            --bind="ctrl-n:execute($init; create_repo_flow clone-only)+clear-query+reload-sync($init; $reload)$refresh"
}

with_context_repos() {
    local metadata="$1" branch="$2" selected="$3" alias root path
    while IFS=$'\t' read -r alias root; do
        [[ ${root%/*} == "$WORKSPACES" && ${root##*/} == "$alias" && -d $root/.bare && ! -L $root/.bare &&
            $(realpath -e -- "$root") == "$root" ]] || die 'invalid context repository'
        path=$(context_worktree "$root" "$branch") || die "cannot prepare $alias on $branch"
        metadata=$(jq --arg root "$root" --arg path "$path" \
            '.repos += [{repo_root: $root, worktree_dir: $path}]' <<<"$metadata") || die "cannot add $alias"
    done <<<"$selected"
    printf '%s\n' "$metadata"
}

create_context_flow() {
    local name dir selected branch metadata launch_picker=${1:-}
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
    save_context "$dir" "$metadata" || { rmdir -- "$dir" 2>/dev/null || :; return 1; }
    if [[ $launch_picker == picker ]]; then finish_workspace_picker; fi
    open_tmux_session "$dir" already-fetched
}

add_repo_flow() {
    local dir="$1" selected root path branch metadata previous_count original
    original=$(context_snapshot "$WORKSPACES" "$dir") || die 'invalid context membership'
    check_generated_instructions "$dir"
    selected=$(pick_context_repos "$dir") || return 0
    [[ -n "$selected" ]] || return 0
    metadata=$original
    branch=$(jq -er '.branch' <<<"$metadata") || die 'missing context branch'
    zipline_git check-ref-format --branch "$branch" >/dev/null || die "invalid branch: $branch"
    previous_count=$(jq '.repos | length' <<<"$metadata") || die 'invalid context metadata'
    metadata=$(with_context_repos "$metadata" "$branch" "$selected") || return 1
    save_context "$dir" "$metadata" "$original" || return 1

    while IFS=$'\t' read -r root path; do
        add_editor_window "$root" "$path" "$dir"
    done < <(jq -r --argjson start "$previous_count" \
        '.repos[$start:][] | [.repo_root, .worktree_dir] | join("\t")' <<<"$metadata")
}

remove_repo_flow() {
    local dir="$1" output root metadata original
    original=$(context_snapshot "$WORKSPACES" "$dir") || die 'invalid context membership'
    jq -e '.repos | length > 1' <<<"$original" >/dev/null || die 'cannot remove the last member; archive or delete the context instead'
    output=$(jq -r '.repos[] | [(.repo_root | split("/") | last), .repo_root] | join("\t")' <<<"$original" \
        | fzf --prompt='remove repo> ' --delimiter=$'\t' --with-nth=1) || return 0
    [[ -n "$output" ]] || return 0
    root=${output#*$'\t'}
    metadata=$(jq --arg root "$root" 'del(.repos[] | select(.repo_root == $root))' <<<"$original") || die "cannot remove $root"
    save_context "$dir" "$metadata" "$original"
}
