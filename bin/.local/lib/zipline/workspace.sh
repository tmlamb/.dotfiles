find_project_root() {
    local dir="$1"
    while [[ "$dir" != / && -n "$dir" ]]; do
        if [[ -d "$dir/.bare" ]]; then
            printf '%s\n' "$dir"
            return
        fi
        dir=${dir%/*}
    done
    return 1
}

list_repo_roots() {
    local root
    for root in "$WORKSPACES"/*; do
        [[ -d "$root/.bare" ]] || continue
        printf '%s\t%s\n' "${root##*/}" "$root"
    done | sort -u
}

is_worktree_dir() {
    local root common
    root=$(find_project_root "$1") || return 1
    [[ "$root" != "$1" ]] || return 1
    common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    [[ "$common" -ef "$root/.bare" && -f "$1/.git" ]]
}

workspace_sessions() {
    # A session is unread if any pane in any of its windows is unread.
    tmux list-sessions -F $'#{?#{W:#{P:#{@zipline-unread}}},1,0}\t#{session_id}\t#{session_name}' 2>/dev/null || true
}

list_workspaces() {
    local root path
    # Freeze the session order at launch. Only IDs are needed for live updates.
    workspace_sessions | sort -srk1,1 | cut -f2
    for root in "${ZIPLINE_ROOTS[@]}"; do
        [[ -d "$root" ]] || continue
        find "$root" -mindepth 1 -maxdepth 1 -type d
    done | sort -u | while IFS= read -r path; do
        is_archived_context "$path" || printf '%s\n' "$path"
    done
}

render_workspaces() {
    workspace_sessions | awk -F '\t' '
        FILENAME == "-" {
            label = ($2 == ENVIRON["ZIPLINE_CURRENT_SESSION"] ? " \033[2m(current)\033[0m" : "")
            sessions[$2] = "[session]\t" ($1 ? "● " : "  ") "\t" label "\t" $3
            next
        }
        /^\$[0-9]+$/ {
            if ($0 in sessions) print sessions[$0]
            next
        }
        { print "[dir]\t\t\t" $0 }
    ' - "$ZIPLINE_SNAPSHOT"
}

refresh_workspaces() {
    # Returning no action keeps fzf completely idle when the rows haven't changed.
    render_workspaces >"$ZIPLINE_SNAPSHOT.next" || return
    cmp -s "$ZIPLINE_SNAPSHOT.next" "$ZIPLINE_SNAPSHOT.rows" && return 0
    mv "$ZIPLINE_SNAPSHOT.next" "$ZIPLINE_SNAPSHOT.rows" || return
    # Pin the cursor for live updates only, not for query edits.
    # fzf evaluates the action in its own shell.
    # shellcheck disable=SC2016
    printf '%s\n' 'track-current+reload-sync(cat "$ZIPLINE_SNAPSHOT.rows")'
}

pick_workspace() (
    local -x ZIPLINE_SCRIPT
    ZIPLINE_SCRIPT=$(realpath "$0") || die 'cannot locate Zipline script'
    local -x ZIPLINE_SNAPSHOT ZIPLINE_CURRENT_SESSION=''
    local snapshot_dir
    snapshot_dir=$(mktemp -d) || die 'cannot create workspace list'
    trap 'rm -rf -- "$snapshot_dir"' EXIT
    ZIPLINE_SNAPSHOT="$snapshot_dir/order"
    list_workspaces >"$ZIPLINE_SNAPSHOT"

    local output session query='' header='ctrl-n: clone repository | ctrl-g: new context | ctrl-x: close session'
    local -a keys=(ctrl-n ctrl-g ctrl-x) picker_options=()
    # Scope the visibility check to this fzf process, never to a submenu.
    if [[ -n ${TMUX_PANE:-} ]]; then
        local origin format='#{client_pid}:#{session_id}:#{window_id}'
        origin=$(tmux display-message -p -t "$TMUX_PANE" "$format" 2>/dev/null)
        if [[ $origin =~ ^[0-9]+:(\$[0-9]+):@[0-9]+$ ]]; then
            ZIPLINE_CURRENT_SESSION=${BASH_REMATCH[1]}
            picker_options+=(--bind="every(0.5):transform:tmux list-clients -F '$format' | grep -Fxq '$origin' || echo abort")
        fi
    fi
    if [[ -n "$(current_contexts)" ]]; then
        keys+=(ctrl-e)
        header+=' | ctrl-e: edit context'
    fi
    while true; do
        # Keep matching sessions closest to the bottom prompt.
        render_workspaces >"$ZIPLINE_SNAPSHOT.rows" || return 1
        # Defer expansion of action variables to fzf's child shell.
        # shellcheck disable=SC2016
        output=$(fzf --ansi --layout=default --no-sort --delimiter=$'\t' \
            --with-nth='{2}{4..}{3}' --accept-nth=$'{1}\t{4..}' --id-nth=1,4.. --bind='change:untrack-current' \
            --with-shell='bash -c' --bind='every(1):transform:source "$ZIPLINE_SCRIPT"; refresh_workspaces' \
            --info=hidden --bind='result:transform-prompt:echo "workspace [$FZF_MATCH_COUNT/$FZF_TOTAL_COUNT]> "' \
            --expect="$(IFS=,; echo "${keys[*]}")" \
            --header="$header" --print-query --query="$query" "${picker_options[@]}" \
            <"$ZIPLINE_SNAPSHOT.rows") || return 0
        [[ "$output" == *$'\n'* ]] || return 0
        query=${output%%$'\n'*}
        parse_fzf_output "${output#*$'\n'}" "${keys[@]}"
        [[ "$fzf_key" == ctrl-x ]] || break
        if [[ "$fzf_value" == $'[session]\t'* ]]; then
            session=$(tmux display-message -p -t "=${fzf_value#*$'\t'}:" '#{session_id}')
            [[ -n "$session" ]] && close_tmux_session "$session"
        fi
    done
    rm -rf -- "$snapshot_dir"
    trap - EXIT
    case "$fzf_key" in
        ctrl-n) create_repo_flow ;;
        ctrl-g) create_context_flow ;;
        ctrl-e) context_command '' ;;
        *)
            if [[ "$fzf_value" == $'[session]\t'* ]]; then
                connect_tmux_session "${fzf_value#*$'\t'}"
            else
                handle_selected_dir "${fzf_value#*$'\t'}"
            fi
            ;;
    esac
)

handle_selected_dir() {
    local selected context root
    [[ -d "$1" ]] || die "not a directory: $1"
    selected=$(realpath -- "$1") || die "cannot resolve directory: $1"
    if context=$(find_context_root "$selected"); then
        open_tmux_session "$context"
    elif [[ -d "$selected/.bare" ]]; then
        open_worktree "$selected"
    else
        # A subdirectory of a registered worktree belongs to its root session.
        if root=$(git -C "$selected" rev-parse --show-toplevel 2>/dev/null) && is_worktree_dir "$root"; then
            selected=$root
        fi
        open_tmux_session "$selected"
    fi
}
