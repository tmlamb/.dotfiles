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
    # Aggregate unread and working indicators across all panes.
    tmux list-sessions -F $'#{?#{W:#{P:#{@zipline-unread}}},1,0}\t#{session_id}\t#{session_name}\t#{@zipline-workspace}\t#{@zipline-sandbox}\t#{?#{W:#{P:#{@zipline-working}}},1,0}\t#{@zipline-vm}\t#{@zipline-config-warning}' 2>/dev/null || true
}

list_workspaces() {
    local root path
    # Preserve the initial order. Sessions created later join the live list.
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
        function new_sessions(   i, id) {
            if (added) return
            added = 1
            for (i = 1; i <= count; i++) {
                id = order[i]
                if (!(id in seen)) print sessions[id]
            }
        }
        FILENAME == "-" {
            current = ($2 == ENVIRON["ZIPLINE_CURRENT_SESSION"])
            label = (current ? " \033[2m(current)\033[0m" : "")
            mode = ($4 == 1 || $5 ? "incomplete" : "host")
            if ($7 != "") mode = "vm"
            if ($4 == 1 && $5 ~ /"kind":"directory"/ && $5 ~ /"policy":/) {
                mode = mode ":read-write"
                mode = mode ":" ($5 ~ /"agent":"off"/ ? "off" : "on")
            }
            if ($8 == "failed") label = label " \033[33m[config update failed: check dotfiles]\033[0m"
            if ($8 == "unavailable") label = label " \033[33m[config sync unavailable: reopen VM]\033[0m"
            if ($7 != "" && ($7 !~ /^[a-f0-9]+$/ || length($7) != 64)) mode = "maintenance"
            indicator = ($1 ? "● " : $6 ? "○ " : "  ")
            row = "[session]\t" indicator "\t" label "\t" mode "\t" $2 "\t" $3
            # Empty queries follow input order. Let fzf rank all matches on search.
            if (current) print row
            else { order[++count] = $2; sessions[$2] = row }
            next
        }
        /^\$[0-9]+$/ {
            seen[$0] = 1
            if ($0 in sessions) print sessions[$0]
            next
        }
        { new_sessions(); print "[dir]\t\t\tdir\t" $0 "\t" $0 }
        END { new_sessions() }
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
        vm) printf '\033[1;32m🟢 Sandbox\033[0m  |  ctrl-x: close session  |  ctrl-alt-x: delete VM  |  ctrl-e: edit access configuration\n'; return ;;
        sandbox)    printf '\033[1;32m🟢 Sandbox\033[0m\n'; return ;;
        host)
            printf '\033[1;31m🔴 Host\033[0m'
            if [[ ${2:-} != dir ]]; then printf '     |  ctrl-x: close session'; fi
            printf '\n'; return ;;
        maintenance) printf 'Temporary VM task | Ctrl-X: cancel\n'; return ;;
        incomplete) printf '\033[1;31mIncomplete VM session (reopen)\033[0m\n'; return ;;
        dir) mode=$(<"$ZIPLINE_SNAPSHOT.mode") || return 1 ;;
        *) return 0 ;;
    esac
    if [[ ${2:-} == cycle ]]; then
        case $mode in
            sandbox) mode=host ;;
            host) mode=sandbox ;;
            *) return 1 ;;
        esac
        printf '%s\n' "$mode" >"$ZIPLINE_SNAPSHOT.mode" || return 1
    fi
    printf 'Shift-Tab: toggle sandbox isolation  |  '
    workspace_footer "$mode" dir
}

pick_workspace() (
    vm_refresh_profiles </dev/null >/dev/null 2>&1 &
    local -x ZIPLINE_SCRIPT
    ZIPLINE_SCRIPT=$(realpath "$0") || die 'cannot locate Zipline script'
    local -x ZIPLINE_SNAPSHOT ZIPLINE_CURRENT_SESSION=''
    local snapshot_dir
    snapshot_dir=$(mktemp -d) || die 'cannot create workspace list'
    trap 'rm -rf -- "$snapshot_dir"' EXIT
    ZIPLINE_SNAPSHOT="$snapshot_dir/order"
    list_workspaces >"$ZIPLINE_SNAPSHOT"
    printf 'sandbox\n' >"$ZIPLINE_SNAPSHOT.mode" || die 'cannot initialize picker mode'

    local output session query='' header='ctrl-n: clone repository | ctrl-g: new context'
    local -a keys=(ctrl-n ctrl-g ctrl-x) picker_options=()
    # Scope the visibility check to this fzf process, never to a submenu.
    if [[ -n ${TMUX_PANE:-} ]]; then
        local origin format='#{client_pid}:#{session_id}:#{window_id}'
        origin=$(tmux display-message -p -t "$TMUX_PANE" "$format" 2>/dev/null)
        if [[ $origin =~ ^[0-9]*:(\$[0-9]+):@[0-9]+$ ]]; then
            ZIPLINE_CURRENT_SESSION=${BASH_REMATCH[1]}
            if [[ $origin != :* ]]; then
                picker_options+=(--bind="every(0.5):transform:tmux list-clients -F '$format' | grep -Fxq '$origin' || echo abort")
            fi
        fi
    fi
    local context_edit='' nonce
    if [[ -n "$(current_contexts)" ]]; then context_edit=context; fi
    keys+=(ctrl-e ctrl-alt-x ctrl-r)
    local notice
    notice=$(bash -p "$lib/vm.sh" notice 2>/dev/null) || notice=''
    while true; do
        # Field 5 is the action key (numeric ID or literal path). Field 6
        # is display text only. Never resolve a stale row by its old label.
        render_workspaces >"$ZIPLINE_SNAPSHOT.rows" || return 1
        # Defer expansion of action variables to fzf's child shell.
        # shellcheck disable=SC2016
        output=$(fzf --ansi --layout=default --sort --delimiter=$'\t' \
            --with-nth='{2}{6..}{3}' --accept-nth=$'{1}\t{5}' --id-nth=1,5 --bind='change:untrack-current' \
            --with-shell='bash -c' --bind='every(1):transform:source "$ZIPLINE_SCRIPT"; refresh_workspaces' \
            --footer=' ' --bind='focus:transform-footer:source "$ZIPLINE_SCRIPT"; workspace_footer {4}' \
            --bind='btab:transform-footer:source "$ZIPLINE_SCRIPT"; workspace_footer {4} cycle' \
            --info=hidden --bind='result:transform-prompt:echo "workspace [$FZF_MATCH_COUNT/$FZF_TOTAL_COUNT]> "' \
            --expect="$(IFS=,; echo "${keys[*]}")" \
            --header="$header${notice:+$'\n'$notice}" --print-query --query="$query" "${picker_options[@]}" \
            <"$ZIPLINE_SNAPSHOT.rows") || return 0
        [[ "$output" == *$'\n'* ]] || return 0
        query=${output%%$'\n'*}
        parse_fzf_output "${output#*$'\n'}" "${keys[@]}"
        if [[ $fzf_key == ctrl-r ]]; then
            bash -p "$lib/vm.sh" review
            read -rp 'Press Enter to return. ' _ </dev/tty
            notice=$(bash -p "$lib/vm.sh" notice 2>/dev/null) || notice=''
            continue
        fi
        if [[ $fzf_key == ctrl-alt-x ]]; then
            [[ $fzf_value == $'[session]\t'* ]] || continue
            vm_delete_picker "${fzf_value#*$'\t'}" "$ZIPLINE_CURRENT_SESSION"
            continue
        fi
        if [[ $fzf_key == ctrl-e ]]; then
            if [[ $fzf_value == $'[session]\t'* ]]; then
                session=${fzf_value#*$'\t'}
                nonce=$(tmux show-options -qv -t "$session" @zipline-vm-owner 2>/dev/null) || continue
                if [[ -n $nonce ]]; then
                    vm_edit_network "$session" "$nonce" "$context_edit"
                    continue
                fi
            fi
            [[ -n $context_edit ]] || continue
        fi
        [[ "$fzf_key" == ctrl-x ]] || break
        if [[ "$fzf_value" == $'[session]\t'* ]]; then
            session=${fzf_value#*$'\t'}
            request_session_close "$session" || :
        fi
    done
    if [[ -z $fzf_key && $fzf_value == $'[dir]\t'* ]]; then
        handle_selected_dir "${fzf_value#*$'\t'}" picker
        return
    fi
    case $fzf_key in
        ctrl-n) create_repo_flow picker; return ;;
        ctrl-g) create_context_flow picker; return ;;
    esac
    finish_workspace_picker
    case "$fzf_key" in
        ctrl-e) context_command '' ;;
        # Existing sessions retain their pinned policy.
        *) connect_tmux_session "${fzf_value#*$'\t'}" ;;
    esac
)

finish_workspace_picker() {
    case $(<"$ZIPLINE_SNAPSHOT.mode") in
        sandbox) ZIPLINE_SANDBOX=workspace ;;
        host) ZIPLINE_SANDBOX=false; ZIPLINE_SANDBOX_FORWARD='' ;;
        *) die 'invalid picker mode' ;;
    esac
    validate_session_config
    rm -rf -- "$snapshot_dir"
    trap - EXIT
}

handle_selected_dir() {
    local selected context root
    [[ -d "$1" ]] || die "not a directory: $1"
    selected=$(realpath -- "$1") || die "cannot resolve directory: $1"
    if ! context=$(find_context_root "$selected") && [[ -d "$selected/.bare" ]]; then
        open_worktree "$selected" "${2:-}"
        return
    fi
    if [[ ${2:-} == picker ]]; then finish_workspace_picker; fi
    if [[ -n $context ]]; then
        open_tmux_session "$context"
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
