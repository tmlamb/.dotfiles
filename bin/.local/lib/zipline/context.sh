# Discovery is cheap. Validate the entire snapshot and Git registrations
# before acting on any path, without running project Git on the host.
context_json() {
    zipline_query manifest
}

is_context_dir() {
    [[ -d $1 && ! -L $1 && -f $1/.zipline.json && ! -L $1/.zipline.json ]] &&
        context_json <"$1/.zipline.json" >/dev/null 2>&1
}

context_rows() {
    jq -r '.repos[] | [.repo_root, .worktree_dir] | join("\t")'
}

context_snapshot() {
    if (( $# == 3 )); then
        zipline_query snapshot "$1" "$2" stdin <<<"$3"
    else
        zipline_query snapshot "$1" "$2"
    fi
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

list_contexts() { zipline_query contexts "$WORKSPACES"; }
contexts_for_worktree() { zipline_query contexts "$WORKSPACES" "$1"; }
# Never pick an arbitrary agent scope if more than one context matches.
matching_context_for_worktree() { zipline_query membership "$WORKSPACES" "$1"; }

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
        action=$(zipline_query context-action "${dir##*/}" "$visibility") || return 1
        [[ -n $action ]] || return 0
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
    local reason
    reason=$(git_task keep "$WORKSPACES" "$@") || return 1
    if [[ -n $reason ]]; then printf '%s\n' "$reason"; return; fi
    if worktree_in_use "$3"; then echo 'still open in a tmux session'; fi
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
    local dir=$1 agents=$1/AGENTS.md tmp
    umask 077
    lock_context "$dir" "${3:-}"
    check_generated_instructions "$dir"
    tmp=$(mktemp -d "$dir/.zipline-save.XXXXXXXX") || die 'cannot stage context'
    trap 'rm -rf -- "$tmp"' EXIT
    zipline_query stage-context "$WORKSPACES" "$dir" "$tmp" <<<"$2" || die 'cannot prepare context'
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

select_repo_root() {
    local output
    output=$(list_repo_roots | fzf --prompt='repo> ' --delimiter=$'\t' --with-nth=1) || return 1
    printf '%s\n' "${output#*$'\t'}"
}

list_context_candidates() {
    local exclude_context_dir=$1 members
    if [[ -z $exclude_context_dir ]]; then list_repo_roots; return; fi
    members=$(context_json <"$exclude_context_dir/.zipline.json" | jq -r '.repos[].repo_root') || return 1
    list_repo_roots | awk -F '\t' 'FILENAME != "-" {skip[$0]=1; next} !($2 in skip)' <(printf '%s\n' "$members") -
}

pick_context_repos() {
    local dir="${1:-}" bindings='tab:toggle+up,btab:toggle+down' refresh=''

    # Reload the same filtered list and preserve selections by repo name.
    # fzf expands these variables in its child shell.
    # shellcheck disable=SC2016
    local init='source "$ZIPLINE_SCRIPT"; load_config' reload='source "$ZIPLINE_SCRIPT"; list_context_candidates "$ZIPLINE_CONTEXT_DIR"'
    if [[ ${launch_picker:-} == picker ]]; then
        bindings='tab:toggle+up'
        # Ctrl-N runs in a new shell and may change the shared picker mode.
        init+=' picker; launch_picker=picker'
        # shellcheck disable=SC2016
        refresh='+transform-footer(source "$ZIPLINE_PICKER"; workspace_footer dir)'
    fi
    # Finish the Node manifest query before fzf takes over the terminal.
    local rows
    rows=$(list_context_candidates "$dir") || return 1
    printf '%s' "$rows" | WORKSPACES="$WORKSPACES" ZIPLINE_SCRIPT="$(realpath "$0")" ZIPLINE_CONTEXT_DIR="$dir" \
        launch_fzf --multi --prompt='repos> ' --delimiter=$'\t' --with-nth=1 --id-nth=1 \
            --header='tab: select | ctrl-n: clone repository' --with-shell='bash -c' --bind="$bindings" \
            --bind="ctrl-n:execute($init; create_repo_flow clone-only)+clear-query+reload-sync($reload)$refresh"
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
    local dir=$1 metadata original
    original=$(context_snapshot "$WORKSPACES" "$dir") || die 'invalid context membership'
    metadata=$(zipline_query remove-member <<<"$original") || return 1
    [[ -n $metadata ]] || return 0
    save_context "$dir" "$metadata" "$original"
}
