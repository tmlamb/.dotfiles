#!/usr/bin/bash
# No real LAN listener, Wi-Fi changes, user tmux sessions or firewall changes.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1-} != --isolated ]]; then
    exec unshare -Urn bash tests/zipline-vm-lan.sh --isolated "$(readlink /proc/self/ns/net)"
fi
[[ $(readlink /proc/self/ns/net) != "$2" && $(ip -o link show | wc -l) == 1 ]]
ip link set lo up
ip link add zlan type dummy
ip addr add 192.168.71.1/24 dev zlan
ip addr add 192.168.71.2/32 dev lo
ip link set zlan up
fixture=$(mktemp -d)
nonce=$(< /proc/sys/kernel/random/uuid)
# The user is mapped to uid 0 inside the namespace. Use a private control socket.
control=$fixture/$nonce.sock
tmux() { command tmux -S "$fixture/tmux" -f /dev/null "$@"; }
version=$(jq -er .gondolin.version bin/.local/lib/zipline/runtime.json)
node tests/vm-lan.mjs "$HOME/.local/state/sandbox/gondolin-$version" "$control" >"$fixture/log" &
server=$!
cleanup() {
    tmux kill-server 2>/dev/null || :
    kill "$server" 2>/dev/null || :
    tail -n 4 "$fixture/log"
    rm -f "$control"
    rm -rf "$fixture"
}
trap cleanup EXIT
for _ in {1..100}; do [[ -S $control ]] && break; kill -0 "$server"; sleep .1; done
[[ -S $control ]]
# shellcheck disable=SC2016 # Expand the picker arguments in the tmux pane's Bash process.
tmux new-session -ds picker -x 132 -y 32 /usr/bin/bash -c '
    source bin/.local/scripts/zipline
    vm_socket() { echo "$socket_path"; }
    socket_path=$1
    vm_edit_network "$2" "$3"
' picker "$control" \$0 "$nonce"
wait_for() {
    for _ in {1..80}; do [[ $(tmux capture-pane -pt picker) == *"$1"* ]] && return; sleep .1; done
    tmux capture-pane -pt picker >&2
    exit 1
}
wait_for 'http://127.0.0.1:8081'
tmux send-keys -t picker Enter
wait_for 'Switch to local network'
tmux send-keys -t picker Down Enter
wait_for 'LAN interface'
tmux send-keys -t picker Enter
wait_for 'Confirm LAN'
tmux send-keys -t picker Escape
wait_for 'http://127.0.0.1:8081'
tmux send-keys -t picker 'local network' Enter
wait_for 'HTTP port'
tmux send-keys -t picker 8081 Enter
wait_for 'LAN interface'
tmux send-keys -t picker Enter
wait_for 'Confirm LAN'
tmux send-keys -t picker Enter
wait_for 'http://192.168.71.1:8081  [LAN]'
kill -USR2 "$server"
wait "$server"
