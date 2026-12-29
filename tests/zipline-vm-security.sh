# shellcheck shell=bash disable=SC2154,SC2034,SC2016
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname "$0")/zipline-vm.sh" --security
fi

security_prepare() {
    local tracer=${ZIPLINE_TEST_STRACE:-} launcher=$lib/test-node
    if [[ -z $tracer ]]; then tracer=$(command -v strace || :); fi
    [[ $tracer == /* && -x $tracer ]] || { echo 'Install strace for VM egress qualification.' >&2; exit 1; }
    # Follow workers and QEMU, not other services. No read/write payloads,
    # command arguments, authentication or model requests in the trace.
    printf '#!/usr/bin/bash\nexec %q -D -f -qq -s 0 -e trace=socket,connect -o "${4%%/*}/network.trace" %q "$@"\n' \
        "$tracer" "$HOME/.local/bin/node" >"$launcher"
    chmod 700 "$launcher"
    printf '\nif [[ ${1-} == supervise ]]; then node=%q; fi\n' "$launcher" >>"$lib/vm-owner.sh"
    mkdir -p "$fixture/.ssh" "$fixture/.aws" "$fixture/.pi/agent"
    for path in .ssh/id_ed25519 .aws/credentials .pi/agent/auth.json .git-credentials; do
        echo host-only >"$fixture/$path"
    done
    echo ignored >"$tree/ignored.canary"
    echo ignored.canary >>"$(git -C "$tree" rev-parse --path-format=absolute --git-path info/exclude)"
}

security_check() {
    local unit=zipline-vm-$vmkey.service dir=$HOME/.local/state/sandbox/vms/$vmkey
    local control=/run/user/$UID/zipline-vm/$nonce.sock file=$dir/network.trace offset sid
    property() { systemctl --user show "$unit" -p "$1" --value; }
    [[ $(property MemoryMax) == 8589934592 && $(property TasksMax) == 512 ]]
    [[ $(property CPUQuotaPerSecUSec) == 4s && $(property NoNewPrivileges) == yes ]]
    [[ $(property ProtectSystem) == strict && $(property KillMode) == mixed ]]
    # The service must run the maintained host emulator, not a private bundle.
    local pid
    pid=$(pgrep --cgroup "$(property ControlGroup)" -x qemu-system-x86)
    [[ $pid =~ ^[0-9]+$ && /proc/$pid/exe -ef /usr/bin/qemu-system-x86_64 ]]
    [[ -S $control && -S $test_socket && -e $fixture/.ssh/id_ed25519 ]]
    guest "set -- '$fixture' '$control' '$test_socket' '$HOME' '$dir' '$UID';"'
        test "$(id -u)" = 0
        test "$(nproc)" = 4
        for f in "$1"/{secret,.ssh/id_ed25519,.aws/credentials,.pi/agent/auth.json,.git-credentials} \
                 "$2" "$3" "$4/.ssh" "$4/.pi/agent/auth.json" "$5/root.ext4" \
                 "/run/user/$6/bus" "/run/user/$6/docker.sock" /root/.pi/agent/auth.json ignored.canary; do
            test ! -e "$f" || { echo "Unexpected guest path: $f"; exit 1; }
        done
        test -z "${TMUX-}${SSH_AUTH_SOCK-}${GITHUB_TOKEN-}${GH_TOKEN-}${AWS_SECRET_ACCESS_KEY-}${DOCKER_HOST-}"
        test "$(stat -f -c %T .)" = ext2/ext3
        test -S /var/run/docker.sock
        test "$(docker info --format "{{.Name}}")" = "$(hostname)"
        echo guest >ignored.canary
        echo guest >"$1/secret"
        git config --local guest.canary yes'
    [[ $(<"$fixture/secret") == private && $(<"$tree/ignored.canary") == ignored ]]
    if git -C "$tree" config --local --get guest.canary; then exit 1; fi
    echo 'Guest root, host canaries, tmux, service limits and private Docker passed.'

    # A second owner cannot acquire this disk or replace its live grants.
    sid=$(tmux new-session -ds contender -P -F '#{session_id}' /usr/bin/sleep infinity)
    tmux set-option -t contender @zipline-sandbox "$scope"
    if bash -p "$lib/vm.sh" start "$test_socket" "$sid" "$scope" '' 2>"$fixture/busy"; then exit 1; fi
    grep -q 'VM busy' "$fixture/busy"
    [[ -z $(tmux show-options -qv -t contender @zipline-vm) ]]
    tmux kill-session -t contender
    mark() { offset=$(stat -c %s "$file"); }
    observed() { tail -c "+$((offset+1))" "$file" | grep -E 'socket\(AF_INET|connect\(.*sa_family=AF_INET|/run/systemd/resolve'; }
    quiet() {
        if observed; then echo 'Unexpected host network activity' >&2; exit 1; fi
    }
    mark
    guest '
        for url in http://example.com https://example.com; do
            test "$(curl -qsS -o /dev/null --max-time 6 -w "%{http_code}" "$url")" = 403
        done
        python3 -ISB - <<"PY"
import socket
# Synthetic resolution is expected. Never infer egress from a handshake.
socket.getaddrinfo("zipline-canary.invalid", 80)
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
    s.sendto(b"fixture", ("192.0.2.1", 45678))
try:
    with socket.create_connection(("192.0.2.1", 45678), timeout=2) as s:
        s.sendall(b"fixture")
        assert not s.recv(1)
except OSError:
    pass
PY'
    quiet
    grant https://example.com
    mark
    guest 'test "$(curl -qsS -o /dev/null --max-time 5 -w "%{http_code}" https://example.org/)" = 403'
    quiet
    mark
    guest 'curl -qfsS --max-time 12 -o /dev/null https://example.com/'
    observed >"$fixture/positive"
    grep -q 'connect(.*sa_family=AF_INET.*htons(443)' "$fixture/positive"
    grant https://example.com revoke
    grant web
    mark
    guest '
        for host in 127.0.0.1 192.0.2.1; do
            if curl -qfsS --max-time 3 -o /dev/null "http://$host:45678/" 2>/dev/null; then exit 1; fi
        done'
    quiet
    grant web revoke
    mark
    # A new hostname catches stale prefetch permissions even with warm DNS caches.
    guest 'for host in example.com example.net; do
        test "$(curl -qsS -o /dev/null --max-time 5 -w "%{http_code}" "https://$host/")" = 403
    done'
    quiet
    echo 'Concurrent owner refusal, default-deny DNS/TCP/UDP/HTTP(S), grant and revoke passed.'
    tmux kill-server
    stopped "$vmkey"
    [[ ! -e $control ]]
    # A damaged saved policy must not be ignored, even on an existing disk.
    printf "not-json\n" >"$dir/root.ext4.network.json"
    sid=$(tmux new-session -ds broken -P -F '#{session_id}' /usr/bin/sleep infinity)
    tmux set-option -t broken @zipline-sandbox "$scope"
    if bash -p "$lib/vm.sh" start "$test_socket" "$sid" "$scope" '' 2>"$fixture/failure"; then exit 1; fi
    grep -q 'VM startup failed' "$fixture/failure"
    stopped "$vmkey"
    if tmux show-environment -t broken ZIPLINE_VM_ID 2>/dev/null; then exit 1; fi
    echo 'Failed policy setup and control socket cleanup passed.'

    # Two clients race to reopen the same stopped disk. The loser must not
    # steal ownership or disturb the winner when its tmux session disappears.
    rm "$dir/root.ext4.network.json"
    local owner pid winner='' loser='' replacement
    local -A launches=()
    for owner in left right; do
        sid=$(tmux new-session -ds "$owner" -P -F '#{session_id}' /usr/bin/sleep infinity)
        tmux set-option -t "$owner" @zipline-sandbox "$scope"
        bash -p "$lib/vm.sh" start "$test_socket" "$sid" "$scope" '' 2>"$fixture/$owner" &
        launches[$owner]=$!
    done
    for owner in left right; do
        pid=${launches[$owner]}
        if wait "$pid"; then
            [[ -z $winner ]]
            winner=$owner
        else
            grep -Eq 'VM busy|another VM operation' "$fixture/$owner"
            loser=$owner
        fi
    done
    [[ -n $winner && -n $loser ]]
    tmux kill-session -t "$loser"
    replacement=$(tmux show-options -qv -t "$winner" @zipline-vm-owner)
    [[ -n $replacement && $replacement != "$nonce" ]]
    if grant web 2>/dev/null; then exit 1; fi
    vm_network_request "$replacement" | jq -e 'all(.[]; .grant == "")' >/dev/null
    tmux kill-session -t "$winner"
    stopped "$vmkey"
    echo 'Simultaneous reopen produced one owner; stale grant socket rejected.'
}
