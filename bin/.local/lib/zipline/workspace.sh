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

list_workspaces() {
    # Preserve the initial order. Sessions created later join the live list.
    workspace_sessions | sort -srk1,1 | cut -f2
    zipline_query workspaces "${ZIPLINE_ROOTS[@]}"
}

# Called only inside pick_workspace's subshell, where the snapshot locals
# are still in scope. Clean up before handing off to the selected session.
finish_workspace_picker() {
    case $(<"$ZIPLINE_SNAPSHOT.mode") in
        sandbox) ZIPLINE_SANDBOX=workspace ;;
        lab) ZIPLINE_SANDBOX=lab ;;
        host) ZIPLINE_SANDBOX=false; ZIPLINE_SANDBOX_FORWARD='' ;;
        *) die 'invalid picker mode' ;;
    esac
    validate_session_config
    rm -rf -- "$snapshot_dir"
    trap - EXIT
}

pick_workspace() (
    vm_refresh_profiles </dev/null >/dev/null 2>&1 &
    local -x ZIPLINE_PICKER="$lib/picker.sh"
    local -x ZIPLINE_SNAPSHOT ZIPLINE_CURRENT_SESSION=''
    local snapshot_dir
    snapshot_dir=$(mktemp -d) || die 'cannot create workspace list'
    trap 'rm -rf -- "$snapshot_dir"' EXIT
    ZIPLINE_SNAPSHOT="$snapshot_dir/order"
    list_workspaces >"$ZIPLINE_SNAPSHOT" || return 1
    printf '%s\n' "${1:-sandbox}" >"$ZIPLINE_SNAPSHOT.mode" || die 'cannot initialize picker mode'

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
            --with-shell='bash -c' --bind='every(1):transform:source "$ZIPLINE_PICKER"; refresh_workspaces' \
            --footer=' ' --bind='focus:transform-footer:source "$ZIPLINE_PICKER"; workspace_footer {4}' \
            --bind='btab:transform-footer:source "$ZIPLINE_PICKER"; workspace_footer {4} cycle' \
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
    elif [[ $ZIPLINE_SANDBOX == workspace || $ZIPLINE_SANDBOX == lab ]]; then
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
