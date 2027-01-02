# shellcheck shell=bash
# The controller has a bounded shutdown budget inside the supervisor's deadline.
service_options=(-p KillMode=mixed -p "TimeoutStopSec=${shutdown_seconds}s" -p NoNewPrivileges=yes
    -p UMask=0077 -p "MemoryMax=${memory_gib}G" -p "CPUQuota=$((cpu_count * 100))%" -p "TasksMax=$tasks_max" -p ProtectSystem=strict)

# The systemd service owns the VMM. The tmux session owns the service.
# Pin a launch nonce as a restarted tmux server can reuse both socket and ID.
owner_alive() {
    local current id
    current=$(timeout 3 tmux -S "$server" display-message -p -t "$session:" \
        '#{session_id}:#{@zipline-vm}:#{@zipline-vm-owner}:#{ZIPLINE_VM_ID}:#{@zipline-sandbox}' 2>/dev/null) || return 1
    [[ $current == "$session:$key:$nonce:"* ]] || return 1
    if [[ $key =~ ^[0-9a-f]{64}$ ]]; then
        current=${current#"$session:$key:$nonce:"}
        id=${current%%:*}
        [[ ${current#*:} == "$expected_scope" && ( -z $pinned || $pinned == "$id" ) ]] || return 1
        pinned=$id
    fi
}

mark_owner() {
    tmux -S "$server" set-option -t "$session" @zipline-vm "$key" \; \
        set-option -t "$session" @zipline-vm-owner "$nonce"
}

# Watch outside Node so a stuck boot, import or guest command cannot leave
# an invisible VM. Losing the watcher itself also terminates the controller.
supervise() {
    local server=$1 session=$2 key=$3 nonce=$4 controller watcher first status=0
    shift 4
    local expected_scope='' pinned=''
    if [[ $key =~ ^[0-9a-f]{64}$ ]]; then
        expected_scope=${1:?missing owner scope}
        shift
        set -- workspace "$@" --socket "$server" --session "$session" --scope "$expected_scope"
    fi
    owner_alive || die 'VM owner session disappeared before boot'
    env -i HOME="$HOME" PATH=/usr/bin XDG_RUNTIME_DIR="/run/user/$UID" XDG_CACHE_HOME="$cache" \
        ZIPLINE_TRACE="${ZIPLINE_TRACE:-0}" WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" ZIPLINE_OWNER="$nonce" TMPDIR="$cache" NOTIFY_SOCKET="${NOTIFY_SOCKET:-}" "$node" "$lib/vm.mts" "$@" &
    controller=$!
    (while sleep 1 && owner_alive; do :; done) &
    watcher=$!
    trap ':' TERM INT
    wait -n -p first "$controller" "$watcher" || status=$?
    if [[ ${first-} == "$controller" ]]; then
        kill "$watcher" 2>/dev/null || :
        return "$status"
    fi
    # Bound graceful Docker shutdown. systemd reaps the remaining cgroup.
    kill -TERM "$controller" 2>/dev/null || :
    sleep "$((shutdown_seconds - 5))" &
    local deadline=$!
    wait -n -p first "$controller" "$deadline" || :
    kill "$deadline" 2>/dev/null || :
    [[ ${first-} == "$controller" && $key =~ ^[0-9a-f]{64}$ ]]
}

# Even short-lived maintenance VMs get visible, cancellable owner sessions.
vm_task() (
    local task=$1 writable=$2 nonce server session key
    shift 2
    local -a net=()
    if [[ $task == recovery || $task == prepare || $task == audit ]]; then net=(-p PrivateNetwork=yes); fi
    mkdir -p "$cache"
    nonce=$(< /proc/sys/kernel/random/uuid)
    key=$task-${nonce:0:8}
    IFS=$'\t' read -r server session < <(tmux new-session -dP -F $'#{socket_path}\t#{session_id}' \
        -s "zipline-$key" -c "$HOME" -n "$task" /usr/bin/sleep 1900)
    [[ $session =~ ^\$[0-9]+$ ]] || die 'cannot create VM owner session'
    mark_owner
    trap 'if owner_alive; then tmux -S "$server" kill-session -t "$session" 2>/dev/null || :; fi' EXIT
    tmux -S "$server" set-option -t "$session" @zipline-initializing 1 \; set-option -t "$session" default-command '/usr/bin/false'
    systemd-run --user --quiet --pipe --wait --collect --expand-environment=no --unit="zipline-vm-$key" --setenv="HOME=$HOME" \
        "${service_options[@]}" -p "ReadWritePaths=$writable $cache" \
        -p RuntimeMaxSec=30min "${net[@]}" /usr/bin/bash -p "$lib/vm.sh" supervise \
        "$server" "$session" "$key" "$nonce" "$task" "$@" </dev/null
)
