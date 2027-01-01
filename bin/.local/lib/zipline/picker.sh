# shellcheck shell=bash
# Loaded alone by fzf on focus and periodic refresh.
workspace_sessions() {
    # Aggregate unread and working indicators across all panes.
    tmux list-sessions -F $'#{?#{W:#{P:#{@zipline-unread}}},1,0}\t#{session_id}\t#{session_name}\t#{@zipline-workspace}\t#{@zipline-sandbox}\t#{?#{W:#{P:#{@zipline-working}}},1,0}\t#{@zipline-vm}\t#{@zipline-config-warning}' 2>/dev/null || true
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
            if ($7 != "") mode = ($5 ~ /"profile":"lab"/ ? "lab-vm" : "vm")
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
        vm|lab-vm)
            if [[ $mode == lab-vm ]]; then workspace_footer lab | tr -d '\n'; else workspace_footer sandbox | tr -d '\n'; fi
            printf '  |  ctrl-x: close session  |  ctrl-alt-x: delete VM  |  ctrl-e: edit access configuration\n'; return ;;
        lab) printf '\033[1;36m🔵 Lab\033[0m\n'; return ;;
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
            host) mode=lab ;;
            lab) mode=sandbox ;;
            *) return 1 ;;
        esac
        printf '%s\n' "$mode" >"$ZIPLINE_SNAPSHOT.mode" || return 1
    fi
    printf 'Shift-Tab: toggle sandbox isolation  |  '
    workspace_footer "$mode" dir
}

