# shellcheck shell=bash disable=SC2154,SC2016
# Sourced only after zipline-vm.sh created a disposable, uniquely keyed VM.
# fallocate reserves guest extents, not 30 GiB of application writes. Bound
# actual data writes too, and require headroom even for two non-sparse images.
disk=$HOME/.local/state/sandbox/vms/$vmkey/root.ext4
[[ $tree == "$fixture/a repo/topic" && $fixture == "$HOME"/zipline-vm.???????? ]]
[[ $(jq -r .selected "$disk.origin.json") == "$tree" && $(stat -c %s "$disk") == "$workspace_bytes" ]]
(( $(df -B1 --output=avail "$disk" | awk 'NR==2 {print $1}') > 96 * 1024 ** 3 )) || {
    echo 'Full-root drill requires 96 GiB of free host space.' >&2; exit 1;
}
guest 'set -eu
    [[ $(stat -f -c %T /) == ext2/ext3 && $(stat -c %d /) == $(stat -c %d .) ]]
    echo before-full > rescue-me
    sync
    read -r blocks size < <(stat -f -c "%f %S" /)
    bytes=$((blocks * size - 64 * 1024 * 1024))
    (( bytes > 0 && bytes < 32 * 1024 ** 3 ))
    fallocate -l "$bytes" /zipline-ballast
    if dd if=/dev/zero of=/zipline-fill bs=4096 count=32768 conv=fsync 2>/run/zipline-enospc; then exit 1; fi
    grep -i "no space left" /run/zipline-enospc
    sync
    df -h /
    [[ $(cat rescue-me) == before-full ]]'
tmux kill-session -t lab
stopped "$vmkey"
# Exercise the documented unmounted-disk recovery path, not a back door
# into the running guest. Do not unpack an untrusted archive on the host.
before=$(stat -c '%i:%s:%y' "$disk")
tmux new-session -ds spectator /usr/bin/sleep infinity
TMUX="$test_socket,0,0" bin/.local/scripts/zipline vm-recover "$vmkey" >"$fixture/full.tar"
[[ $(tar -xOf "$fixture/full.tar" "${tree#/}/rescue-me") == before-full ]]
[[ $(stat -c '%i:%s:%y' "$disk") == "$before" && ! -e $tree/rescue-me ]]
echo 'Full guest root ENOSPC, shutdown and offline archive recovery passed; source image unchanged.'
