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
        [[ -d "$root/.bare" && ! -L $root && ! -L $root/.bare && $root != *[[:cntrl:]]* ]] || continue
        printf '%s\t%s\n' "${root##*/}" "$root"
    done | sort -u
}

is_worktree_dir() {
    local root common
    root=$(find_project_root "$1") || return 1
    [[ "$root" != "$1" ]] || return 1
    common=$(zipline_git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    [[ "$common" -ef "$root/.bare" && -f "$1/.git" ]]
}

workspace_sessions() {
    # Aggregate across all panes. Only unread status affects the initial sort.
    tmux list-sessions -F $'#{?#{W:#{P:#{@zipline-unread}}},1,0}\t#{session_id}\t#{session_name}\t#{@zipline-workspace}\t#{@zipline-sandbox}\t#{?#{W:#{P:#{@zipline-working}}},1,0}' 2>/dev/null || true
}

list_workspaces() {
    local root path
    # Freeze the session order at launch. Only IDs are needed for live updates.
    workspace_sessions | sort -srk1,1 | cut -f2
    for root in "${ZIPLINE_ROOTS[@]}"; do
        [[ -d "$root" ]] || continue
        find "$root" -mindepth 1 -maxdepth 1 -type d -print0
    done | sort -zu | while IFS= read -r -d '' path; do
        # Picker rows are newline separated, tab delimited and ANSI enabled.
        [[ $path != *[[:cntrl:]]* ]] || continue
        is_archived_context "$path" || printf '%s\n' "$path"
    done
}

render_workspaces() {
    workspace_sessions | awk -F '\t' '
        FILENAME == "-" {
            label = ($2 == ENVIRON["ZIPLINE_CURRENT_SESSION"] ? " \033[2m(current)\033[0m" : "")
            if ($4 == 1) mode = ($5 ~ /"network":"host"/ ? "networked" : "restricted")
            else mode = ($5 ? "legacy" : "host")
            if ($4 == 1 && $5 ~ /"kind":"directory"/ && $5 ~ /"policy":/) {
                mode = mode ":" ($5 ~ /"access":"read-only"/ ? "read-only" : "read-write")
                mode = mode ":" ($5 ~ /"agent":"off"/ ? "off" : "on")
            }
            indicator = ($1 ? "● " : $6 ? "○ " : "  ")
            sessions[$2] = "[session]\t" indicator "\t" label "\t" mode "\t" $2 "\t" $3
            next
        }
        /^\$[0-9]+$/ {
            if ($0 in sessions) print sessions[$0]
            next
        }
        { print "[dir]\t\t\tdir\t" $0 "\t" $0 }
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

# fzf runs transforms in a child shell. Keep the choice in the picker's
# private snapshot directory, separate from the live session list.
workspace_footer() {
    local mode=${1:-}
    if [[ $mode == *:* ]]; then
        local access agent
        IFS=: read -r mode access agent <<<"$mode"
        printf '%s  |  %s, agent %s\n' "$(workspace_footer "$mode")" "$access" "$agent"
        return
    fi
    case $mode in
        restricted) printf '\033[1;32m🔒 Restricted\033[0m\n'; return ;;
        networked)  printf '\033[1;33m🌐 Networked\033[0m\n'; return ;;
        host)       printf '\033[1;31m🔴 Host\033[0m\n'; return ;;
        legacy)     printf '\033[1;31m🔴 Legacy session (recreate)\033[0m\n'; return ;;
        dir) mode=$(<"$ZIPLINE_SNAPSHOT.mode") || return 1 ;;
        *) return 0 ;;
    esac
    if [[ ${2:-} == cycle ]]; then
        case $mode in
            restricted) mode=networked ;;
            networked) mode=host ;;
            host) mode=restricted ;;
            *) return 1 ;;
        esac
        printf '%s\n' "$mode" >"$ZIPLINE_SNAPSHOT.mode" || return 1
    fi
    case $mode in
        restricted) printf 'Tab: new session mode  |  \033[1;32m🔒 Restricted · Sandbox, no host network\033[0m  |  Ctrl-O: directory permissions\n' ;;
        networked)  printf 'Tab: new session mode  |  \033[1;33m🌐 Networked · Sandbox, filtered internet\033[0m  |  Ctrl-O: directory permissions\n' ;;
        host)       printf 'Tab: new session mode  |  \033[1;31m🔴 Host · Unsandboxed\033[0m\n' ;;
    esac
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
    printf 'restricted\n' >"$ZIPLINE_SNAPSHOT.mode" || die 'cannot initialize picker mode'

    local output session query='' header='ctrl-n: clone repository | ctrl-g: new context | ctrl-x: close session'
    local -a keys=(ctrl-n ctrl-g ctrl-x ctrl-o) picker_options=()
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
        # Field 5 is the action key (numeric ID or literal path). Field 6
        # is display text only. Never resolve a stale row by its old label.
        render_workspaces >"$ZIPLINE_SNAPSHOT.rows" || return 1
        # Defer expansion of action variables to fzf's child shell.
        # shellcheck disable=SC2016
        output=$(fzf --ansi --layout=default --no-sort --delimiter=$'\t' \
            --with-nth='{2}{6..}{3}' --accept-nth=$'{1}\t{5}' --id-nth=1,5 --bind='change:untrack-current' \
            --with-shell='bash -c' --bind='every(1):transform:source "$ZIPLINE_SCRIPT"; refresh_workspaces' \
            --footer=' ' --bind='focus:transform-footer:source "$ZIPLINE_SCRIPT"; workspace_footer {4}' \
            --bind='tab:transform-footer:source "$ZIPLINE_SCRIPT"; workspace_footer {4} cycle' \
            --info=hidden --bind='result:transform-prompt:echo "workspace [$FZF_MATCH_COUNT/$FZF_TOTAL_COUNT]> "' \
            --expect="$(IFS=,; echo "${keys[*]}")" \
            --header="$header" --print-query --query="$query" "${picker_options[@]}" \
            <"$ZIPLINE_SNAPSHOT.rows") || return 0
        [[ "$output" == *$'\n'* ]] || return 0
        query=${output%%$'\n'*}
        parse_fzf_output "${output#*$'\n'}" "${keys[@]}"
        [[ "$fzf_key" == ctrl-x ]] || break
        if [[ "$fzf_value" == $'[session]\t'* ]]; then
            session=${fzf_value#*$'\t'}
            request_session_close "$session" || :
        fi
    done
    case $(<"$ZIPLINE_SNAPSHOT.mode") in
        restricted) ZIPLINE_SANDBOX=workspace; ZIPLINE_SANDBOX_NETWORK=none ;;
        networked) ZIPLINE_SANDBOX=workspace; ZIPLINE_SANDBOX_NETWORK=host ;;
        host) ZIPLINE_SANDBOX=false; ZIPLINE_SANDBOX_NETWORK=none; ZIPLINE_SANDBOX_FORWARD='' ;;
        *) die 'invalid picker mode' ;;
    esac
    validate_session_config
    rm -rf -- "$snapshot_dir"
    trap - EXIT
    case "$fzf_key" in
        ctrl-n) create_repo_flow ;;
        ctrl-g) create_context_flow ;;
        ctrl-e) context_command '' ;;
        ctrl-o)
            if [[ $fzf_value != $'[dir]\t'* || $ZIPLINE_SANDBOX != workspace ]]; then
                printf 'Zipline: select a directory in Restricted or Networked mode first.\n' >&2
                dismiss_launch_error
            fi
            pick_directory_permissions "${fzf_value#*$'\t'}" ;;
        *)
            if [[ "$fzf_value" == $'[session]\t'* ]]; then
                # Existing sessions retain their pinned policy.
                # Tab controls launches, not navigation between open sessions.
                connect_tmux_session "${fzf_value#*$'\t'}"
            else
                handle_selected_dir "${fzf_value#*$'\t'}"
            fi
            ;;
    esac
)

# Ctrl-O is deliberately separate from Enter: never carry an explicit grant
# over to a different directory, a worktree picker or a context.
pick_directory_permissions() {
    local selected choice access agent
    selected=$(realpath -e -- "$1") || die 'cannot resolve directory'
    if find_context_root "$selected" >/dev/null || find_project_root "$selected" >/dev/null; then
        printf 'Zipline: Ctrl-O applies only to ordinary directories. Use Enter for worktrees and contexts.\n' >&2
        dismiss_launch_error
    fi
    choice=$(printf '%s\n' 'read-only   agent off' 'read-only   agent on' 'read-write  agent off' 'read-write  agent on' |
        fzf --no-sort --layout=reverse --prompt='directory permissions> ' \
            --header='Agent on allows model access even in Restricted mode.') || return 0
    read -r access _ agent <<<"$choice"
    open_tmux_session "$selected" directory "$access" "$agent"
}

handle_selected_dir() {
    local selected context root
    [[ -d "$1" ]] || die "not a directory: $1"
    selected=$(realpath -- "$1") || die "cannot resolve directory: $1"
    if context=$(find_context_root "$selected"); then
        open_tmux_session "$context"
    elif [[ -d "$selected/.bare" ]]; then
        open_worktree "$selected"
    elif [[ $ZIPLINE_SANDBOX == workspace ]]; then
        # Discover the linked worktree without running project Git on the host.
        if root=$(find_project_root "$selected"); then
            local relative=${selected#"$root/"}
            open_tmux_session "$root/${relative%%/*}"
        else
            open_tmux_session "$selected" directory
        fi
    else
        # A subdirectory of a registered worktree belongs to its root session.
        if root=$(zipline_git -C "$selected" rev-parse --show-toplevel 2>/dev/null) && is_worktree_dir "$root"; then
            selected=$root
        fi
        open_tmux_session "$selected"
    fi
}
