session_name_for_dir() {
    local selected="$1"
    local parent base

    parent=$(basename "$(dirname "$selected")")
    base=$(basename "$selected" | tr . _)

    if [[ -d "$(dirname "$selected")/.bare" ]]; then
        printf '%s\n' "${parent}-${base}"
    else
        printf '%s\n' "$base"
    fi
}

context_session_id() {
    local name id path
    name=$(session_name_for_dir "$1")
    IFS=$'\t' read -r id path < <(tmux display-message -p -t "=$name:" \
        $'#{session_id}\t#{session_path}' 2>/dev/null) || return 1
    # A worktree or unrelated session can have the same normalized name.
    [[ -n "$id" && "$path" -ef "$1" ]] || return 1
    printf '%s\n' "$id"
}

close_tmux_session() {
    local session="$1" client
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
    local target=$1 selected=$2 context=$3
    # Mark the entire session before resolving grants. A failed setup must not
    # leave a shell that treats this as an ordinary, unsandboxed session.
    local session
    session=$(tmux display-message -pt "$target" '#{session_id}') || die 'cannot identify sandbox session'
    tmux set-option -t "$session" @zipline-sandbox pending || die 'cannot mark sandbox session'
    scope=$(/usr/bin/bash -p "$lib/sandbox-agent.sh" --describe "$WORKSPACES" "$selected" "$context" \
        "$ZIPLINE_SANDBOX_NETWORK" "${4:-repository}" "${5:-null}") || die 'cannot resolve sandbox scope'
    tmux set-option -t "$session" @zipline-sandbox "$scope" || die 'cannot save sandbox scope'
}

# Mark the startup pane. The additional Pi window launcher marks its own pane.
protect_primary_pi() {
    [[ $ZIPLINE_AGENT == pi ]] || return 0
    tmux set-option -pt "$1" @zipline-pi 1 || die 'cannot mark Pi pane'
}

start_agent_pane() {
    local target=$1 selected=$2 context=$3 scope
    protect_primary_pi "$target"
    if [[ $ZIPLINE_SANDBOX == false ]]; then
        tmux send-keys -t "$target" "set -o ignoreeof; $ZIPLINE_AGENT" Enter
        return
    fi
    set_session_scope "$target" "$selected" "$context"
    tmux set-option -w -t "$target" remain-on-exit on || die 'failed to configure sandbox pane'
    tmux respawn-pane -k -t "$target" -c "${context:-$selected}" \
        /usr/bin/bash -p "$lib/sandbox-agent.sh" --agent "$scope" "$ZIPLINE_AGENT" || die 'failed to start sandbox pane'
}

# A workspace starts with an inert placeholder, never a host login shell.
# Explicit argv for initial panes; plain new-window and split-window use the
# session default. The fixed command reads metadata as data, not shell text.
setup_workspace_windows() {
    local name=$1 selected=$2 context=$3 scope first="$1:1" target root tree
    local -a runner=(/usr/bin/bash -p "$lib/sandbox-agent.sh")
    # Install the sandbox entry point before grant validation. Even if a stale
    # manifest leaves a partially initialized session, new shells fail closed.
    # shellcheck disable=SC2016
    local shell_command='exec /usr/bin/bash -p "$HOME/.local/lib/zipline/sandbox-agent.sh" --shell "$ZIPLINE_SCOPE"'
    tmux set-option -t "$name" default-command "$shell_command" ';' \
        set-option -t "$name" default-shell /usr/bin/bash ';' \
        set-environment -t "$name" ZIPLINE_SCOPE pending || die 'cannot set workspace defaults'
    set_session_scope "$first" "$selected" "$context" "${4:-repository}" "${5:-null}"
    tmux set-environment -t "$name" ZIPLINE_SCOPE "$scope" ';' \
        set-option -t "$name" @zipline-workspace 1 ';' \
        set-option -w -t "$first" remain-on-exit on || die 'cannot configure workspace panes'
    if [[ $selected == "$context" ]]; then
        protect_primary_pi "$first"
        tmux rename-window -t "$first" "$ZIPLINE_AGENT"
        tmux respawn-pane -k -t "$first" -c "$context" "${runner[@]}" --agent "$scope" "$ZIPLINE_AGENT" || die 'cannot start agent'
        while IFS= read -r tree; do
            root=${tree%/*}
            tmux new-window -d -t "$name" -n "${root##*/}" -c "$tree" \
                "${runner[@]}" --editor "$scope" "$ZIPLINE_EDITOR" || die 'cannot start workspace editor'
        done < <(jq -r '.worktrees[]' <<<"$scope")
    else
        # Start as an editor, then allow normal shell command titles after :q.
        tmux set-option -wt "$first" @zipline-editor "$ZIPLINE_EDITOR" ';' \
            set-option -wt "$first" remain-on-exit failed || die 'cannot configure editor window'
        tmux respawn-pane -k -t "$first" -c "$selected" "${runner[@]}" --editor "$scope" "$ZIPLINE_EDITOR" || die 'cannot start workspace editor'
        if jq -e '.kind != "directory" or .policy.agent == "on"' <<<"$scope" >/dev/null; then
            target=$(tmux new-window -dP -F '#{pane_id}' -t "$name" -n "$ZIPLINE_AGENT" -c "${context:-$selected}" \
                "${runner[@]}" --agent "$scope" "$ZIPLINE_AGENT") || die 'cannot start agent'
            protect_primary_pi "$target"
        fi
    fi
    target=$(tmux new-window -dP -F '#{window_id}' -t "$name" -c "$selected" \
        "${runner[@]}" --shell "$scope" "$ZIPLINE_SANDBOX_FORWARD") || die 'cannot start workspace shell'
    if [[ $selected == "$context" ]]; then target=$first; fi
    tmux select-window -t "$target"
}

setup_worktree_windows() {
    local session_name="$1"
    local selected="$2"
    local context_dir agent_window shell_window

    context_dir=$(matching_context_for_worktree "$selected" 2>/dev/null || true)
    if [[ $ZIPLINE_SANDBOX == workspace ]]; then
        setup_workspace_windows "$session_name" "$selected" "$context_dir"
        return
    fi
    tmux send-keys -t "$session_name:1" "set -o ignoreeof; $ZIPLINE_EDITOR ." Enter
    agent_window=$(tmux neww -dP -F '#{window_id}' -t "$session_name" -n "$ZIPLINE_AGENT" -c "${context_dir:-$selected}") \
        || die "failed to create agent tmux window"
    start_agent_pane "$agent_window" "$selected" "$context_dir"

    shell_window=$(tmux neww -dP -F '#{window_id}' -t "$session_name" -c "$selected") \
        || die "failed to create shell tmux window"
    tmux select-window -t "$shell_window"
}

setup_context_windows() {
    local session_name="$1"
    local context_dir="$2"
    local context_file="$context_dir/.zipline.json"
    local repo_root worktree_dir window_name window_id

    if [[ $ZIPLINE_SANDBOX == workspace ]]; then
        setup_workspace_windows "$session_name" "$context_dir" "$context_dir"
        return
    fi
    tmux rename-window -t "$session_name:1" "$ZIPLINE_AGENT"
    start_agent_pane "$session_name:1" "$context_dir" "$context_dir"

    while IFS=$'\t' read -r repo_root worktree_dir; do
        [[ -n "$repo_root" && -n "$worktree_dir" ]] || continue
        [[ -d "$worktree_dir" ]] || continue

        window_name=$(basename "$repo_root")
        window_id=$(tmux new-window -d -P -F '#{window_id}' -t "$session_name" -n "$window_name" -c "$worktree_dir") \
            || die "failed to create tmux window for context repo: $repo_root"
        tmux send-keys -t "$window_id" "set -o ignoreeof; $ZIPLINE_EDITOR ." Enter
    done < <(jq -r '.repos[] | [.repo_root, .worktree_dir] | @tsv' "$context_file")

    tmux select-window -t "$session_name:1"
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

    selected_name=$(session_name_for_dir "$selected")
    worktree=false
    context=false
    # Do not even run host Git discovery on the workspace launch path.
    if [[ $ZIPLINE_SANDBOX == workspace ]]; then
        if [[ -f $selected/.git && -d ${selected%/*}/.bare ]]; then worktree=true; fi
    elif is_worktree_dir "$selected"; then
        worktree=true
    fi
    is_context_dir "$selected" && context=true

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
    if ! tmux has-session -t="$selected_name" 2>/dev/null; then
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
        tmux new-session -ds "$selected_name" -e ZIPLINE_SESSION=1 -c "$selected" "${initial[@]}" || die "failed to create tmux session: $selected_name"
        if [[ "$context" == true ]]; then
            setup_context_windows "$selected_name" "$selected"
        elif [[ "$worktree" == true ]]; then
            setup_worktree_windows "$selected_name" "$selected"
        elif [[ $ZIPLINE_SANDBOX == workspace && $launch == directory ]]; then
            setup_workspace_windows "$selected_name" "$selected" '' directory "$policy"
        fi
    fi

    check_session_mode "$selected_name" "$launch" "$selected" "$policy"
    connect_tmux_session "$selected_name"
}

# Session names are shared across modes. Never attach a Restricted request
# to a previously opened networked or unsandboxed workspace (or vice versa).
check_session_mode() {
    local session=$1 workspace_flag scope network requested=Host existing=Host
    workspace_flag=$(tmux show-options -qv -t "=$session:" @zipline-workspace) || die 'cannot inspect session'
    if [[ $ZIPLINE_SANDBOX == workspace ]]; then
        requested=Restricted
        if [[ $ZIPLINE_SANDBOX_NETWORK == host ]]; then requested=Networked; fi
    fi
    if [[ $workspace_flag == 1 ]]; then
        scope=$(tmux show-options -qv -t "=$session:" @zipline-sandbox) || die 'cannot inspect sandbox scope'
        network=$(jq -er '.network' <<<"$scope") || die 'invalid session network policy'
        case $network in
            none) existing=Restricted ;;
            host) existing=Networked ;;
            *) die 'invalid session network policy' ;;
        esac
    fi
    if [[ $requested == "$existing" ]]; then
        # Different parents can contain a directory with the same basename.
        if [[ ${2:-} == directory && $workspace_flag == 1 ]] &&
            ! jq -e --arg path "$3" --argjson policy "$4" '.kind == "directory" and .selected == $path and .policy == $policy' <<<"$scope" >/dev/null; then
            printf 'Zipline: session %s has a different scope. Close it with Ctrl-X or select its session row.\n' "$session" >&2
            dismiss_launch_error
        fi
        return 0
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
    local selected_name="$1"
    if [[ -n "${TMUX:-}" ]]; then
        tmux switch-client -t "=$selected_name" || die "failed to switch to tmux session: $selected_name"
    else
        tmux attach-session -t "=$selected_name" || die "failed to attach to tmux session: $selected_name"
    fi
}

add_editor_window() {
    local repo_root="$1"
    local worktree_dir="$2"
    local session_name window_id

    [[ -n "${TMUX:-}" ]] || return 0
    [[ -d "$worktree_dir" ]] || return 0

    session_name=$(tmux display-message -p '#S') || return 0
    [[ "$session_name" == "$(session_name_for_dir "$3")" ]] || return 0
    if [[ $(tmux show-options -qv -t "$session_name" @zipline-workspace) == 1 ]]; then
        printf 'zipline: membership changed; recreate the workspace to grant access\n' >&2
        return
    fi
    window_id=$(tmux new-window -d -P -F '#{window_id}' -t "$session_name" -n "$(repo_alias "$repo_root")" -c "$worktree_dir") \
        || die "failed to add tmux window for $(repo_alias "$repo_root")"
    tmux send-keys -t "$window_id" "$ZIPLINE_EDITOR ." Enter
}
