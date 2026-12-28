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
    local id=$1 name reason answer record commands
    [[ $id =~ ^\$[0-9]+$ ]] || return 1
    name=$(tmux display-message -pt "$id:" '#{session_name}') || return 1
    [[ -n $name ]] || return 1
    record=$(tmux show-options -qv -t "$id" @zipline-docker) || return 1
    commands=$(tmux list-panes -s -t "$id" -F '#{pane_current_command}') || return 1
    # A bwrap pane may contain a foreground job invisible to tmux. Never
    # expose editor RPC to inspect its buffers. Make discarding them explicit.
    if ! reason=$(session_editors_clean "$id"); then
        printf 'Zipline: %s. Unsaved changes may be lost.\n' "$reason" >&2
    fi
    if [[ -n $reason || -n $record || ! $commands =~ ^(bash|zsh|fish|sh)$ ]]; then
        if [[ -n $record ]]; then printf 'Temporary Docker data will be lost.\n' >&2; fi
        printf 'Close %s (%s) and stop all its processes? ' "$name" "$id" >&2
        read -r -p '[y/N] ' answer </dev/tty || return 1
        [[ $answer == [yY] || $answer == yes ]] || return 1
    fi
    close_tmux_session "$id"
}

close_tmux_session() {
    local session="$1" client
    [[ $session =~ ^\$[0-9]+$ ]] || return 1
    # Prefer each client's prefix-L destination. Without one, let tmux choose
    # the most recently active remaining session rather than detaching.
    tmux set-option -t "$session" detach-on-destroy off || return 1
    while IFS= read -r client; do
        tmux switch-client -c "$client" -l 2>/dev/null || true
    done < <(tmux list-clients -t "$session" -F '#{client_name}')
    tmux kill-session -t "$session"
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

set_session_scope() {
    local target=$1 selected=$2 context=$3 scope
    # Mark the entire session before resolving grants. A failed setup must not
    # leave a shell that treats this as an ordinary, unsandboxed session.
    local session
    session=$(tmux display-message -pt "$target" '#{session_id}') || die 'cannot identify sandbox session'
    tmux set-option -t "$session" @zipline-sandbox pending || die 'cannot mark sandbox session'
    scope=$(/usr/bin/bash -p "$lib/sandbox-agent.sh" --describe "$WORKSPACES" "$selected" "$context" \
        "$ZIPLINE_SANDBOX_NETWORK" "${4:-repository}" "${5:-null}") || die 'cannot resolve sandbox scope'
    # The session option is the only source of grants. Pin its original digest
    # for new panes and respawns so editing the option cannot change policy.
    local digest
    digest=$(printf %s "$scope" | sha256sum) || die 'cannot pin sandbox scope'
    tmux set-option -t "$session" @zipline-sandbox "$scope" ';' \
        set-environment -t "$session" ZIPLINE_SCOPE_ID "${digest%% *}" || die 'cannot save sandbox scope'
    printf '%s\n' "$scope"
}

# Mark the startup pane. The additional Pi window launcher marks its own pane.
protect_primary_pi() {
    [[ $ZIPLINE_AGENT == pi ]] || return 0
    tmux set-option -pt "$1" @zipline-pi 1 || die 'cannot mark Pi pane'
}

start_host_agent() {
    protect_primary_pi "$1"
    tmux send-keys -t "$1" "set -o ignoreeof; $ZIPLINE_AGENT" Enter || die 'cannot start host agent'
}

# A workspace starts with an inert placeholder, never a host login shell.
# Explicit argv for initial panes; plain new-window and split-window use the
# session default. The fixed command reads metadata as data, not shell text.
setup_workspace_windows() {
    local name=$1 selected=$2 context=$3 scope first target root tree
    # tmux expands formats in -c and -n, even when passed as separate argv.
    local start=${context:-$selected}
    first=$(tmux display-message -pt "$name:" '#{pane_id}') || die 'cannot identify initial pane'
    local -a runner=(/usr/bin/bash -p "$lib/sandbox-agent.sh")
    # Install the sandbox entry point before grant validation. Even if a stale
    # manifest leaves a partially initialized session, new shells fail closed.
    # shellcheck disable=SC2016
    local shell_command='exec /usr/bin/bash -p "$HOME/.local/lib/zipline/sandbox-agent.sh" --session-shell'
    tmux set-option -t "$name" default-command "$shell_command" ';' \
        set-option -t "$name" default-shell /usr/bin/bash ';' \
        set-environment -t "$name" ZIPLINE_SCOPE_ID pending || die 'cannot set workspace defaults'
    scope=$(set_session_scope "$first" "$selected" "$context" "${4:-repository}" "${5:-null}") || die 'cannot initialize workspace scope'
    tmux set-option -t "$name" @zipline-workspace 1 ';' \
        set-option -w -t "$first" remain-on-exit on || die 'cannot configure workspace panes'
    if [[ $selected == "$context" ]]; then
        protect_primary_pi "$first"
        tmux rename-window -t "$first" "$ZIPLINE_AGENT" || die 'cannot name agent window'
        tmux respawn-pane -k -t "$first" -c "${context//#/##}" "${runner[@]}" --session-agent "$ZIPLINE_AGENT" || die 'cannot start agent'
        while IFS= read -r tree; do
            root=${tree%/*}
            root=${root##*/}
            tmux new-window -d -t "$name" -n "${root//#/##}" -c "${tree//#/##}" \
                "${runner[@]}" --session-editor "$ZIPLINE_EDITOR" || die 'cannot start workspace editor'
        done < <(jq -r '.worktrees[]' <<<"$scope")
    else
        # Start as an editor, then allow normal shell command titles after :q.
        tmux set-option -wt "$first" @zipline-editor "$ZIPLINE_EDITOR" ';' \
            set-option -wt "$first" remain-on-exit failed || die 'cannot configure editor window'
        tmux respawn-pane -k -t "$first" -c "${selected//#/##}" "${runner[@]}" --session-editor "$ZIPLINE_EDITOR" || die 'cannot start workspace editor'
        if jq -e '.kind != "directory" or .policy.agent == "on"' <<<"$scope" >/dev/null; then
            target=$(tmux new-window -dP -F '#{pane_id}' -t "$name" -n "$ZIPLINE_AGENT" -c "${start//#/##}" \
                "${runner[@]}" --session-agent "$ZIPLINE_AGENT") || die 'cannot start agent'
            protect_primary_pi "$target"
        fi
    fi
    target=$(tmux new-window -dP -F '#{window_id}' -t "$name" -c "${selected//#/##}" \
        "${runner[@]}" --session-shell "$ZIPLINE_SANDBOX_FORWARD") || die 'cannot start workspace shell'
    if [[ $selected == "$context" ]]; then target=$first; fi
    tmux select-window -t "$target"
}

setup_worktree_windows() {
    local session_name="$1"
    local selected="$2"
    local context_dir agent_window shell_window

    context_dir=$(matching_context_for_worktree "$selected") || die 'cannot determine context membership'
    if [[ $ZIPLINE_SANDBOX == workspace ]]; then
        setup_workspace_windows "$session_name" "$selected" "$context_dir"
        return
    fi
    if [[ -n $context_dir ]]; then
        context_snapshot "$WORKSPACES" "$context_dir" >/dev/null || die 'invalid context membership'
    fi
    tmux send-keys -t "$session_name:" "set -o ignoreeof; $ZIPLINE_EDITOR ." Enter || die 'cannot start editor'
    local start=${context_dir:-$selected}
    agent_window=$(tmux neww -dP -F '#{window_id}' -t "$session_name" -n "$ZIPLINE_AGENT" -c "${start//#/##}") \
        || die "failed to create agent tmux window"
    start_host_agent "$agent_window"

    shell_window=$(tmux neww -dP -F '#{window_id}' -t "$session_name" -c "${selected//#/##}") \
        || die "failed to create shell tmux window"
    tmux select-window -t "$shell_window"
}

setup_context_windows() {
    local session_name="$1"
    local context_dir="$2"
    local entries repo_root worktree_dir window_name window_id

    if [[ $ZIPLINE_SANDBOX == workspace ]]; then
        setup_workspace_windows "$session_name" "$context_dir" "$context_dir"
        return
    fi
    entries=$(context_entries "$WORKSPACES" "$context_dir") || die 'invalid context membership'
    local first
    first=$(tmux display-message -pt "$session_name:" '#{pane_id}') || die 'cannot identify initial pane'
    tmux rename-window -t "$first" "$ZIPLINE_AGENT" || die 'cannot name agent window'
    start_host_agent "$first"

    while IFS=$'\t' read -r repo_root worktree_dir; do
        [[ -n "$repo_root" && -n "$worktree_dir" ]] || continue
        [[ -d "$worktree_dir" ]] || continue

        window_name=$(basename "$repo_root")
        window_id=$(tmux new-window -d -P -F '#{window_id}' -t "$session_name" -n "${window_name//#/##}" -c "${worktree_dir//#/##}") \
            || die "failed to create tmux window for context repo: $repo_root"
        tmux send-keys -t "$window_id" "set -o ignoreeof; $ZIPLINE_EDITOR ." Enter
    done <<<"$entries"

    tmux select-window -t "$first"
}

confirm_directory_policy() {
    local selected=$1 policy=$2 response
    printf '\nZipline: sensitive directory %q\n' "$selected" >&2
    jq -r --arg network "${ZIPLINE_SANDBOX_NETWORK/host/internet}" \
        '"  \(.class): \(.access), agent \(.agent), network \($network)"' <<<"$policy" >&2 || return 1
    printf 'Files are visible to editor and shell processes. Writes can affect host tools.\n' >&2
    printf 'Networking or an enabled agent can transmit file contents off this machine.\n' >&2
    [[ -t 0 && -t 2 ]] || die 'interactive approval required for this directory'
    printf 'Open with these permissions? [y/N] ' >&2
    IFS= read -r response && [[ $response == [yY] ]]
}

open_tmux_session() {
    local selected="$1" policy=null approval=false
    local selected_name worktree context launch="${2:-sync}"

    [[ -d "$selected" ]] || die "selected directory does not exist: $selected"

    selected_name=$(session_name_for_dir "$selected") || die 'invalid session label'
    worktree=false
    context=false
    # Do not even run host Git discovery on the workspace launch path.
    if [[ $ZIPLINE_SANDBOX == workspace ]]; then
        if [[ -f $selected/.git && -d ${selected%/*}/.bare ]]; then worktree=true; fi
    elif is_worktree_dir "$selected"; then
        worktree=true
    fi
    if is_context_dir "$selected"; then context=true; fi

    if [[ $ZIPLINE_SANDBOX == workspace && $launch == directory ]]; then
        # Check before creating even an inert tmux session. The launcher repeats
        # the checks at mount time; this is for early, visible diagnostics only.
        local -a options=(--network "$ZIPLINE_SANDBOX_NETWORK" --access "${3:-auto}" --agent "${4:-auto}")
        if [[ -n $ZIPLINE_SANDBOX_FORWARD ]]; then options+=(--forward "$ZIPLINE_SANDBOX_FORWARD"); fi
        if ! policy=$("$lib/../../scripts/sandbox" --check-directory "$selected" "${options[@]}") ||
            ! approval=$(jq -er '.approval | select(type == "boolean") | tostring' <<<"$policy"); then
            printf 'Zipline: directory launch refused. No session was changed.\n' >&2
            dismiss_launch_error
        fi
    fi
    local target
    if ! target=$(session_id_for_name "$selected_name"); then
        local -a initial=()
        if [[ $ZIPLINE_SANDBOX == workspace ]]; then
            [[ $worktree == true || $context == true || $launch == directory ]] || die 'invalid Zipline worktree or context'
            if [[ $approval == true ]]; then
                confirm_directory_policy "$selected" "$policy" || return 1
            fi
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
            elif [[ $ZIPLINE_SANDBOX == workspace && $launch == directory ]]; then
                setup_workspace_windows "$sid" "$selected" '' directory "$policy" || die 'cannot configure directory'
            fi
            tmux set-option -ut "$sid" @zipline-initializing || die 'cannot finish session setup'
            trap - EXIT
            printf '%s\n' "$sid"
        ) || die 'session setup failed'
    fi

    [[ $target =~ ^\$[0-9]+$ ]] || die 'session no longer exists'
    check_session_mode "$selected_name" "$launch" "$selected" "$policy" "$target"
    connect_tmux_session "$target"
}

# Session names are shared across modes. Never attach a Restricted request
# to a previously opened networked or unsandboxed workspace (or vice versa).
check_session_mode() {
    local session=$1 workspace_flag scope network requested=Host existing=Host
    local selected=${3:-} expected context='' kind=repository target=${5:-}
    if [[ -z $target ]]; then target=$(session_id_for_name "$session") || die 'session no longer exists'; fi
    target+=:
    [[ -z $(tmux show-options -qv -t "$target" @zipline-initializing) ]] || die 'session still initializing'
    workspace_flag=$(tmux show-options -qv -t "$target" @zipline-workspace) || die 'cannot inspect session'
    scope=$(tmux show-options -qv -t "$target" @zipline-sandbox) || die 'cannot inspect sandbox scope'
    if [[ $ZIPLINE_SANDBOX != false ]]; then
        requested=Restricted
        if [[ $ZIPLINE_SANDBOX_NETWORK == host ]]; then requested=Networked; fi
    fi
    if [[ -n $scope || $workspace_flag == 1 ]]; then
        [[ $workspace_flag == 1 ]] || die 'legacy or incomplete sandbox session; close and recreate it in workspace mode'
        network=$(jq -er '.network' <<<"$scope") || die 'invalid session network policy'
        case $network in
            none) existing=Restricted ;;
            host) existing=Networked ;;
            *) die 'invalid session network policy' ;;
        esac
    fi
    if [[ $requested == "$existing" ]]; then
        [[ -n $selected ]] || return 0
        if [[ $existing == Host ]]; then
            [[ $(tmux display-message -pt "$target" '#{session_path}') == "$selected" ]] && return 0
        else
            if [[ ${2:-} == directory ]]; then
                kind=directory
            elif is_context_dir "$selected"; then
                context=$selected
            else
                context=$(matching_context_for_worktree "$selected") || die 'cannot check context membership'
            fi
            expected=$(/usr/bin/bash -p "$lib/sandbox-agent.sh" --describe "$WORKSPACES" "$selected" "$context" \
                "$ZIPLINE_SANDBOX_NETWORK" "$kind" "${4:-null}") || die 'cannot verify requested scope'
            [[ $scope == "$expected" ]] && return 0
        fi
        printf 'Zipline: session %s has a different scope. Close it with Ctrl-X or select its session row.\n' "$session" >&2
        dismiss_launch_error
    fi

    printf '\nZipline: session mode conflict for %s\n\n' "$session" >&2
    printf '  Requested: %s\n  Running:   %s\n\n' "$requested" "$existing" >&2
    printf 'The running session was left unchanged.\nSelect its session row to reconnect in %s mode.\n' "$existing" >&2
    printf 'To use %s, save your work, close the session with Ctrl-X, then reopen it.\n' "$requested" >&2
    dismiss_launch_error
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
        || die "failed to add tmux window for $(repo_alias "$repo_root")"
    tmux send-keys -t "$window_id" "$ZIPLINE_EDITOR ." Enter
}
