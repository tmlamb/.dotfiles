# shellcheck shell=bash
# Only the host picker calls this. Pin the random per-boot socket for the
# entire edit, even if the session dies while a confirmation is on screen.
vm_socket() {
    [[ $1 =~ ^[0-9a-f-]{36}$ ]] || return 1
    printf '/run/user/%s/zipline-vm/%s.sock\n' "$UID" "$1"
}

vm_edit_network() {
    local session=$1 socket name result
    socket=$(vm_socket "$2") || return 1
    name=$(tmux display-message -pt "$session:" '#{session_name}') || return 0
    result=$(zipline_query network-menu "$socket" "$name" "${3:-}") || dismiss_launch_error
    if [[ $result == context ]]; then context_command ''; fi
}

vm_delete_picker() {
    local session=$1 current=$2 disk nonce review
    disk=$(tmux show-options -qv -t "$session" @zipline-vm) || return
    nonce=$(tmux show-options -qv -t "$session" @zipline-vm-owner) || return
    [[ $disk =~ ^[a-f0-9]{64}$ && $nonce =~ ^[0-9a-f-]{36}$ ]] || return 0
    if [[ $session == "$current" ]]; then
        # The picker window would die with its owner. Give the review its
        # own short-lived host session, never a background deletion job.
        # Switching to review overwrites prefix-L. Save its destination by ID
        # before switching, so a rename or replacement cannot redirect us.
        local client previous
        IFS=$'\t' read -r client previous < <(tmux display-message -pt "$TMUX_PANE" \
            $'#{client_name}\t#{client_last_session}') || return 1
        [[ -n $client ]] || return 1
        previous=$(session_id_for_name "$previous") || previous=''
        # shellcheck disable=SC2016
        review=$(tmux new-session -dP -F '#{session_id}' -c "$HOME" -n 'Delete VM' \
            /usr/bin/bash -p -c 'source "$1/vm-menu.sh"; vm_delete_review "$@"' review \
            "$lib" "$session" "$disk" "$nonce" "$client" "$previous") || return
        tmux set-option -t "$review" detach-on-destroy off \; switch-client -c "$client" -t "$review" && exit 0
        tmux kill-session -t "$review"
        return 1
    fi
    bash -p "$lib/vm.sh" close-review "$session" "$disk" "$nonce"
    read -rp 'Press Enter to return. ' _ </dev/tty
}

vm_delete_review() {
    local lib=$1 session=$2 disk=$3 nonce=$4 client=$5 previous=$6 review
    review=$(tmux display-message -pt "$TMUX_PANE" '#{session_id}') || return 1
    bash -p "$lib/vm.sh" close-review "$session" "$disk" "$nonce"
    read -rp 'Press Enter to return. ' _
    # Don't pull a client back if it left during shutdown. On cancellation
    # the original session still exists. Otherwise prefer the saved prefix-L.
    tmux list-clients -t "$review" -F '#{client_name}' | grep -Fx -- "$client" >/dev/null || return 0
    tmux switch-client -c "$client" -t "$session" 2>/dev/null && return 0
    if [[ -n $previous ]]; then tmux switch-client -c "$client" -t "$previous" 2>/dev/null; fi
}

vm_network_request() {
    local socket
    socket=$(vm_socket "$1") || return 1
    shift
    /usr/bin/curl -qfsS --noproxy '*' --max-time 7 --unix-socket "$socket" "$@" http://localhost/
}

# Check each VM concurrently and recheck ownership before updating its label.
vm_refresh_profiles() {
    local session nonce id
    while IFS=$'\t' read -r session nonce id; do
        [[ $session =~ ^\$[0-9]+$ && $nonce =~ ^[0-9a-f-]{36}$ && $id =~ ^[0-9a-f-]{36}$ ]] || continue
        (
            local status warning=''
            status=$(vm_network_request "$nonce" -X POST --request-target /profile --max-time 15 -o /dev/null -w '%{http_code}') || :
            case $status in
                204) ;;
                500) warning=failed ;;
                *) warning=unavailable ;;
            esac
            [[ $(tmux show-options -qv -t "$session" @zipline-vm-owner) == "$nonce" ]] || exit 0
            tmux set-option -t "$session" @zipline-config-warning "$warning"
        ) &
    done < <(tmux list-sessions -F $'#{session_id}\t#{@zipline-vm-owner}\t#{ZIPLINE_VM_ID}' 2>/dev/null)
    wait
}
