# shellcheck shell=bash
# Only the host picker calls this. Pin the random per-boot socket for the
# entire edit, even if the session dies while a confirmation is on screen.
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
    local nonce=$1
    shift
    [[ $nonce =~ ^[0-9a-f-]{36}$ ]] || return 1
    /usr/bin/curl -qfsS --noproxy '*' --max-time 3 --unix-socket "/run/user/$UID/zipline-vm/$nonce.sock" \
        "$@" http://localhost/
}

# Once per picker, not on every fzf redraw. A slow VM must not block the
# picker or other VMs. Recheck the launch nonce before marking a session.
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

vm_network_rows() {
    jq -r '.[] | select(.grant != "" or .denied or (.key | startswith("git:")) or .key == "web") |
        [ .key, .grant, (if (.key | startswith("port:")) then "Forwarding"
            elif .grant != "" then "Allowed (" + .grant + ")"
            elif .denied then "Blocked " + .denied.time + " UTC " + .denied.method + " x" + (.denied.count | tostring)
            else "Enable" end),
          (if .key == "web" then "ALL public HTTP(S) (no Git credentials)"
           elif (.key | startswith("port:")) then "http://" + (.address // "127.0.0.1") + ":" + (.key | ltrimstr("port:")) + (if (.address // "127.0.0.1") == "127.0.0.1" then "" else "  [LAN]" end)
           elif (.key | startswith("git:")) then (.key | split(":") | "GitHub read " + .[1] + " / push " + .[2])
           else .key end) ] | @tsv'
}

vm_lan_choice() {
    local nonce=$1 port=$2 addresses selected address
    addresses=$(vm_network_request "$nonce" --request-target /lan | jq -r '.[] | select(.action and .address) |
        [.action, .address, (.name + "  " + .address + "/" + (.prefix | tostring))] | @tsv') || return 1
    if [[ -z $addresses ]]; then
        printf 'No private IPv4 LAN available. Reopen older VM sessions for LAN support.\n' >&2
        dismiss_launch_error >&2
        return 1
    fi
    selected=$(fzf --layout=reverse --no-sort --delimiter=$'\t' --with-nth=3 --prompt='LAN interface > ' \
        --header='Choose a trusted private network | Esc cancels' <<<"$addresses") || return 1
    address=$(cut -f2 <<<"$selected")
    local warning="VM $3 | Anyone on this subnet can access the guest port. No TLS or authentication. Esc cancels"
    if [[ $port == 8081 ]]; then
        warning+=$'\n'"Expo: enter the URL manually, or restart Metro with REACT_NATIVE_PACKAGER_HOSTNAME=$address for QR."
    fi
    printf '%s\tExpose http://%s:%s to this subnet until VM stops\n' "${selected%%$'\t'*}" "$address" "$port" |
        fzf --layout=reverse --no-sort --delimiter=$'\t' --with-nth=2 --prompt='Confirm LAN > ' --header="$warning"
}

vm_edit_network() {
    local session=$1 nonce=$2 rows row key label action choice origin name
    name=$(tmux display-message -pt "$session:" '#{session_name}') || return 0
    printf -v name '%q' "$name"
    while true; do
        if ! rows=$(vm_network_request "$nonce" | vm_network_rows) || [[ -z $rows ]]; then
            printf 'Zipline: controls unavailable. Wait for startup, or reopen a pre-upgrade VM.\n' >&2
            dismiss_launch_error
            return 0
        fi
        row=$({ printf '%s\n' "$rows"; printf 'add\t\t+\tAdd exact origin\nforward\t\t+\tForward dev server to host loopback\nlan\t\t+\tForward dev server to local network (LAN)\n';
                if [[ ${3:-} == context ]]; then printf 'context\t\tEdit\tCurrent context\n'; fi; } |
            fzf --no-sort --layout=reverse --delimiter=$'\t' --with-nth=3.. --prompt="VM $name network > " \
                --header='Enter: edit | Ctrl-R: refresh | Esc: back | All guest processes share grants' --expect=ctrl-r) || return 0
        [[ $row != ctrl-r$'\n'* && $row != ctrl-r ]] || continue
        row=${row#*$'\n'}
        key=${row%%$'\t'*}
        label=${row##*$'\t'}
        case $key in
            context) context_command ''; return ;;
            forward|lan)
                read -rp 'HTTP port (1024-65535): ' origin || return 0
                [[ $origin =~ ^[1-9][0-9]{3,4}$ ]] && (( origin >= 1024 && origin <= 65535 )) || continue
                key=port:$origin
                label="http://127.0.0.1:$origin" ;;
            add)
                read -rp 'Exact origin (e.g. https://registry.npmjs.org): ' origin || return 0
                [[ $origin == *://* ]] || origin=https://$origin
                key=${origin%/}
                label=$key ;;
            '') continue ;;
        esac
        if [[ $row == forward$'\t'* ]]; then
            choice=$'session\tForward HTTP and WebSockets until VM stops'
        elif [[ $key == port:* ]]; then
            choice=$'revoke\tStop forwarding and disconnect clients'
            if [[ $label == *'[LAN]' ]]; then
                choice+=$'\nsession\tSwitch to host loopback only'
            else
                choice+=$'\nlan\tSwitch to local network (LAN)'
            fi
        elif [[ $row == *$'\tAllowed ('* ]]; then
            choice=$'revoke\tRevoke for future requests'
        else
            choice=$'session\tAllow until VM stops\nalways\tAlways allow for this workspace'
        fi
        action=lan
        if [[ $row != lan$'\t'* ]]; then
            action=$(fzf --layout=reverse --no-sort --delimiter=$'\t' --with-nth=2 --prompt='Confirm > ' \
                --header="${label} | VM $name | All guest processes | Esc cancels" <<<"$choice") || continue
        fi
        if [[ ${action%%$'\t'*} == lan ]]; then
            action=$(vm_lan_choice "$nonce" "${key#port:}" "$name") || continue
        fi
        if ! vm_network_request "$nonce" -X POST --url-query "key=$key" --url-query "action=${action%%$'\t'*}" >/dev/null; then
            printf 'Zipline: could not change permission. Check the origin, host port availability and running VM.\n' >&2
            dismiss_launch_error
        fi
    done
}
