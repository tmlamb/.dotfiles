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

start_agent_pane() {
    local target=$1 selected=$2 context=$3
    if [[ $ZIPLINE_SANDBOX == false ]]; then
        tmux send-keys -t "$target" "$ZIPLINE_AGENT" Enter
        return
    fi
    # Mark the entire session before resolving grants. A failed setup must not
    # leave a shell that treats this as an ordinary, unsandboxed session.
    local session scope
    session=$(tmux display-message -pt "$target" '#{session_id}') || die 'cannot identify sandbox session'
    tmux set-option -t "$session" @zipline-sandbox pending || die 'cannot mark sandbox session'
    scope=$(/usr/bin/bash -p "$lib/sandbox-agent.sh" --describe "$WORKSPACES" "$selected" "$context" \
        "$ZIPLINE_SANDBOX_NETWORK") || die 'cannot resolve sandbox scope'
    tmux set-option -t "$session" @zipline-sandbox "$scope" || die 'cannot save sandbox scope'
    tmux set-option -w -t "$target" remain-on-exit on || die 'failed to configure sandbox pane'
    tmux respawn-pane -k -t "$target" -c "${context:-$selected}" \
        /usr/bin/bash -p "$lib/sandbox-agent.sh" --agent "$scope" "$ZIPLINE_AGENT" || die 'failed to start sandbox pane'
}

setup_worktree_windows() {
    local session_name="$1"
    local selected="$2"
    local context_dir agent_window shell_window

    tmux send-keys -t "$session_name:1" "$ZIPLINE_EDITOR ." Enter

    context_dir=$(matching_context_for_worktree "$selected" 2>/dev/null || true)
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

    tmux rename-window -t "$session_name:1" "$ZIPLINE_AGENT"
    start_agent_pane "$session_name:1" "$context_dir" "$context_dir"

    while IFS=$'\t' read -r repo_root worktree_dir; do
        [[ -n "$repo_root" && -n "$worktree_dir" ]] || continue
        [[ -d "$worktree_dir" ]] || continue

        window_name=$(basename "$repo_root")
        window_id=$(tmux new-window -d -P -F '#{window_id}' -t "$session_name" -n "$window_name" -c "$worktree_dir") \
            || die "failed to create tmux window for context repo: $repo_root"
        tmux send-keys -t "$window_id" "$ZIPLINE_EDITOR ." Enter
    done < <(jq -r '.repos[] | [.repo_root, .worktree_dir] | @tsv' "$context_file")

    tmux select-window -t "$session_name:1"
}

open_tmux_session() {
    local selected="$1"
    local selected_name worktree context sync_mode="${2:-sync}"

    [[ -d "$selected" ]] || die "selected directory does not exist: $selected"

    selected_name=$(session_name_for_dir "$selected")
    worktree=false
    context=false
    is_worktree_dir "$selected" && worktree=true
    is_context_dir "$selected" && context=true

    if ! tmux has-session -t="$selected_name" 2>/dev/null; then
        if [[ "$sync_mode" == sync ]]; then
            if [[ "$context" == true ]]; then
                sync_context "$selected" || true
            elif [[ "$worktree" == true ]]; then
                sync_worktree "$selected" || true
            fi
        fi
        tmux new-session -ds "$selected_name" -c "$selected" || die "failed to create tmux session: $selected_name"
        if [[ "$context" == true ]]; then
            setup_context_windows "$selected_name" "$selected"
        elif [[ "$worktree" == true ]]; then
            setup_worktree_windows "$selected_name" "$selected"
        fi
    fi

    connect_tmux_session "$selected_name"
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
    window_id=$(tmux new-window -d -P -F '#{window_id}' -t "$session_name" -n "$(repo_alias "$repo_root")" -c "$worktree_dir") \
        || die "failed to add tmux window for $(repo_alias "$repo_root")"
    tmux send-keys -t "$window_id" "$ZIPLINE_EDITOR ." Enter
}
