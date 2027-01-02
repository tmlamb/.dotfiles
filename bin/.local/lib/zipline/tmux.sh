session_name_for_dir() {
    local selected="$1"
    local parent base

    [[ $selected != *[[:cntrl:]]* ]] || return 1
    parent=${selected%/*}
    base=${selected##*/}
    base=${base//./_}
    if [[ -d $parent/.bare ]]; then base=${parent##*/}-$base; fi
    printf '%s\n' "${base//:/_}"
}

# Names are labels, not tmux target expressions. Resolve once, without tmux
# interpreting a dot, glob, numeric ID or other target syntax in the label.
session_id_for_name() {
    local id label
    while IFS=$'\t' read -r id label; do
        if [[ $label == "$1" && $id =~ ^\$[0-9]+$ ]]; then
            printf '%s\n' "$id"
            return 0
        fi
    done < <(tmux list-sessions -F $'#{session_id}\t#{session_name}' 2>/dev/null)
    return 1
}

context_session_id() {
    # A session can be renamed. Never target an unrelated session by basename.
    local id path name expected
    expected=$(session_name_for_dir "$1")
    while IFS=$'\t' read -r id name path; do
        [[ $id =~ ^\$[0-9]+$ && $path -ef $1 ]] || continue
        # For a renamed session, require Zipline's marker too. A host shell
        # that happens to start in this directory does not belong to us.
        if [[ $name == "$expected" ]] || [[ $(tmux show-environment -t "$id" ZIPLINE_SESSION 2>/dev/null) == ZIPLINE_SESSION=1 ]]; then
            printf '%s\n' "$id"
            return 0
        fi
    done < <(tmux list-sessions -F $'#{session_id}\t#{session_name}\t#{session_path}' 2>/dev/null)
    return 1
}

# The picker can stay open while another client renames or replaces a
# session. Never look up a destructive action by its displayed name.
request_session_close() {
    local id=$1 name reason answer commands
    [[ $id =~ ^\$[0-9]+$ ]] || return 1
    name=$(tmux display-message -pt "$id:" '#{session_name}') || return 1
    [[ -n $name ]] || return 1
    commands=$(tmux list-panes -s -t "$id" -F '#{pane_current_command}') || return 1
    # A VM pane may contain a foreground job invisible to tmux. Never
    # expose editor RPC to inspect its buffers. Make discarding them explicit.
    if ! reason=$(session_editors_clean "$id"); then
        printf 'Zipline: %s. Unsaved changes may be lost.\n' "$reason" >&2
    fi
    if [[ -n $reason || ! $commands =~ ^(bash|zsh|fish|sh)$ ]]; then
        printf 'Close %s (%s) and stop all its processes? ' "$name" "$id" >&2
        read -r -p '[y/N] ' answer </dev/tty || return 1
        [[ $answer == [yY] || $answer == yes ]] || return 1
    fi
    close_tmux_session "$id"
}

close_tmux_session() {
    local session=$1 socket
    [[ $session =~ ^\$[0-9]+$ ]] || return 1
    socket=$(tmux display-message -pt "$session:" '#{socket_path}') || return 1
    zipline_query close "$socket" "$session"
}

session_nvim_pids() {
    local panes
    panes=$(tmux list-panes -s -t "$1" -F '#{pane_pid}') || return 1
    [[ -n "$panes" ]] || return 1
    # Follow descendants, not just foreground commands. Neovim's TUI launches
    # a separate --embed process which owns the buffers and the RPC socket.
    ps -eo pid=,ppid=,comm=,args= | awk -v panes="$panes" '
        BEGIN { split(panes, ids); for (i in ids) pane[ids[i]] = 1 }
        { parent[$1] = $2 }
        $3 == "nvim" {
            editor[$1] = 1
            if ($5 == "--embed") tui[$2] = 1
        }
        END {
            for (pid in editor) {
                if (pid in tui) continue
                p = pid
                while (p && !(p in pane)) p = parent[p]
                if (p) print pid
            }
        }'
}

session_editors_clean() {
    local pids pid socket result
    pids=$(session_nvim_pids "$1") || { echo 'cannot inspect session processes'; return 1; }
    if [[ -n $pids && $(tmux show-options -qv -t "$1" @zipline-workspace) == 1 ]]; then
        echo 'close sandboxed Neovim first; its private buffers cannot be checked from the host'
        return 1
    fi
    for pid in $pids; do
        socket="${XDG_RUNTIME_DIR:-/run/user/$UID}/nvim.$pid.0"
        result=$(timeout --foreground -k 1s 2s nvim --server "$socket" --remote-expr \
            "getpid() == $pid ? len(getbufinfo({'bufmodified': 1})) : -1" </dev/null 2>&1) || result=''
        if [[ "$result" =~ ^[1-9][0-9]*$ ]]; then
            echo "Neovim (PID $pid) has unsaved buffers"; return 1
        elif [[ "$result" != 0 ]]; then
            echo "cannot verify Neovim buffers (PID $pid)"; return 1
        fi
    done
}

setup_project_windows() {
    local name=$1 selected=$2 context=$3 server sid first backend=host
    case $ZIPLINE_SANDBOX in
        workspace) backend=vm ;;
        lab) backend=lab ;;
    esac
    IFS=$'\t' read -r server sid first < <(tmux display-message -pt "$name:" $'#{socket_path}\t#{session_id}\t#{pane_id}') || die 'cannot identify session'
    zipline_query windows "$backend" "$server" "$sid" "$first" "$ZIPLINE_AGENT" "$ZIPLINE_EDITOR" \
        "$WORKSPACES" "$selected" "$context" "${4:-repository}" "${5:-null}" "$ZIPLINE_SANDBOX_FORWARD" "${delegation:-}" || die 'cannot create session windows'
}

setup_worktree_windows() { setup_project_windows "$1" "$2" '' member; }

setup_context_windows() { setup_project_windows "$1" "$2" "$2"; }

open_tmux_session() {
    local selected="$1" policy=null
    local selected_name worktree context launch="${2:-sync}" sandboxed=false

    [[ -d "$selected" ]] || die "selected directory does not exist: $selected"

    selected_name=$(session_name_for_dir "$selected") || die 'invalid session label'
    if [[ $ZIPLINE_SANDBOX == lab ]]; then selected_name=lab-$selected_name; fi
    if [[ $ZIPLINE_SANDBOX == workspace || $ZIPLINE_SANDBOX == lab ]]; then sandboxed=true; fi
    worktree=false
    context=false
    # Do not even run host Git discovery on the workspace launch path.
    if [[ $sandboxed == true ]]; then
        if [[ -f $selected/.git && -d ${selected%/*}/.bare ]]; then worktree=true; fi
    elif is_worktree_dir "$selected"; then
        worktree=true
    fi
    if is_context_dir "$selected"; then context=true; fi

    if [[ $sandboxed == true && $launch == directory ]]; then
        if ! policy=$(/usr/bin/bash -p "$lib/vm-paths.sh" directory "$selected" "${3:-on}"); then
            printf 'Zipline: directory launch refused. No session was changed.\n' >&2
            dismiss_launch_error
        fi
    fi
    local target
    if ! target=$(session_id_for_name "$selected_name"); then
        local -a initial=()
        if [[ $sandboxed == true ]]; then
            [[ $worktree == true || $context == true || $launch == directory ]] || die 'invalid Zipline worktree or context'
            initial=(/usr/bin/sleep infinity)
        elif [[ "$launch" == sync ]]; then
            if [[ "$context" == true ]]; then
                sync_context "$selected" || true
            elif [[ "$worktree" == true ]]; then
                sync_worktree "$selected" || true
            fi
        fi
        # Only the creator can roll back this exact session, never a reused name.
        target=$(
            local sid
            sid=$(tmux new-session -dPs "${selected_name//#/##}" -F '#{session_id}' -e ZIPLINE_SESSION=1 \
                -c "${selected//#/##}" "${initial[@]}") || die "failed to create tmux session: $selected_name"
            [[ $sid =~ ^\$[0-9]+$ ]] || die 'invalid tmux session ID'
            trap 'tmux kill-session -t "$sid" 2>/dev/null || :' EXIT
            tmux set-option -t "$sid" @zipline-initializing 1 || die 'cannot mark new session'
            if [[ $context == true ]]; then
                setup_context_windows "$sid" "$selected" || die 'cannot configure context'
            elif [[ $worktree == true ]]; then
                setup_worktree_windows "$sid" "$selected" || die 'cannot configure worktree'
            elif [[ $sandboxed == true && $launch == directory ]]; then
                setup_project_windows "$sid" "$selected" '' directory "$policy" || die 'cannot configure directory'
            fi
            if [[ -n ${delegation:-} ]]; then
                tmux set-option -t "$sid" @zipline-delegation "$delegation" || die 'cannot mark delegated session'
            fi
            tmux set-option -ut "$sid" @zipline-initializing || die 'cannot finish session setup'
            trap - EXIT
            printf '%s\n' "$sid"
        ) || {
            # The subshell has already removed its failed session. Keep the
            # original diagnostic visible in Ctrl-F's temporary window.
            printf 'Zipline: session setup failed. No workspace opened.\n' >&2
            dismiss_launch_error
        }
    elif [[ $launch == task ]]; then
        die 'task session already exists'
    elif [[ ${delegation:-} == orchestrator ]]; then
        [[ $(tmux show-options -qv -t "$target" @zipline-delegation) == orchestrator ]] || die 'not an orchestrator session'
    fi

    [[ $target =~ ^\$[0-9]+$ ]] || die 'session no longer exists'
    check_session_mode "$selected_name" "$launch" "$selected" "$policy" "$target"
    if [[ $launch == task ]]; then
        printf '%s\n' "$target"
        return
    fi
    connect_tmux_session "$target"
}

# Session names are shared; never silently cross the Host/Sandbox boundary.
check_session_mode() {
    local session=$1 target=${5:-} server
    if [[ -z $target ]]; then target=$(session_id_for_name "$session") || die 'session no longer exists'; fi
    server=$(tmux display-message -pt "$target:" '#{socket_path}') || die 'cannot inspect session'
    zipline_query session "$server" "$target" "$session" "$ZIPLINE_SANDBOX" "$WORKSPACES" \
        "${3:-}" "${2:-}" "${4:-null}" || dismiss_launch_error
}

dismiss_launch_error() {
    # Ctrl-F opens a temporary window. Keep the explanation visible until dismissed.
    if [[ -n ${TMUX_PANE:-} && -t 0 && -t 2 ]]; then
        printf '\nPress Enter to return.' >&2
        IFS= read -r _ || :
    fi
    exit 1
}

connect_tmux_session() {
    [[ $1 =~ ^\$[0-9]+$ ]] || die 'invalid session ID'
    local target="$1:" pending
    pending=$(tmux show-options -qv -t "$target" @zipline-initializing) || die 'cannot inspect session'
    [[ -z $pending ]] || die 'session still initializing'
    if [[ -n "${TMUX:-}" ]]; then
        tmux switch-client -t "$target" || die "failed to switch to tmux session: $1"
    else
        tmux attach-session -t "$target" || die "failed to attach to tmux session: $1"
    fi
}

add_editor_window() {
    local repo_root="$1"
    local worktree_dir="$2"
    local sid window_id label=${repo_root##*/}

    [[ -n ${TMUX_PANE:-} && -d $worktree_dir ]] || return 0
    sid=$(context_session_id "$3") || return 0
    [[ $(tmux display-message -pt "$TMUX_PANE" '#{session_id}') == "$sid" ]] || return 0
    if [[ $(tmux show-options -qv -t "$sid" @zipline-workspace) == 1 ]]; then
        printf 'zipline: membership changed; recreate the workspace to grant access\n' >&2
        return
    fi
    window_id=$(tmux new-window -d -P -F '#{window_id}' -t "$sid" -n "${label//#/##}" -c "${worktree_dir//#/##}") \
        || die "failed to add tmux window for ${repo_root##*/}"
    tmux send-keys -t "$window_id" "$ZIPLINE_EDITOR ." Enter
}
