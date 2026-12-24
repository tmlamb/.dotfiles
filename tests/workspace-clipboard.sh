#!/usr/bin/bash
# Isolated headless compositor: never read or overwrite the desktop clipboard.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
fixture=$(mktemp -d "$HOME/yank-test.XXXXXXXX")
tree=$fixture/repo/topic
state=$HOME/.local/state/sandbox/projects/$(printf %s "$tree" | sha256sum | cut -d' ' -f1)
t() { tmux -S "$tmp/server" -f /dev/null "$@"; }
# shellcheck disable=SC2329
cleanup() {
    t kill-server 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
    rm -rf -- "$tmp" "$fixture" "$state"
}
printf 'xwayland disable\n' >"$tmp/config"
XDG_RUNTIME_DIR="$tmp" WLR_BACKENDS=headless WLR_RENDERER=pixman sway -c "$tmp/config" >"$tmp/sway.log" 2>&1 &
pid=$!
trap cleanup EXIT
export WAYLAND_DISPLAY="$tmp/wayland-1"
for _ in {1..80}; do [[ ! -S $WAYLAND_DISPLAY ]] || break; sleep .05; done
[[ -S $WAYLAND_DISPLAY ]]
git init -q --bare "$fixture/repo/.bare"
git -C "$fixture/repo/.bare" worktree add -q --orphan -b topic "$tree"
python3 -ISB "$repo/tests/permission-matrix.py" "$tree"
touch "$fixture/repo/matrix-private"
export MATRIX_SECRET=canary NPM_TOKEN=canary
runner=(/usr/bin/bash -p "$repo/bin/.local/lib/zipline/sandbox-agent.sh")
scope=$("${runner[@]}" --describe "$fixture" "$tree" '' none)
t new-session -ds editor -c "$tree" -x 120 -y 36 "${runner[@]}" --editor "$scope" nvim
check_permissions() {
    local role=$1
    rm -f "$tree/matrix-$role" "$tree/probe-error"
    if [[ $role == editor ]]; then
        t send-keys -t editor ':lua vim.fn.system("python3 -ISB matrix.py editor " .. vim.fn.shellescape(vim.v.servername) .. " 2>probe-error")' Enter
    else
        t send-keys -t editor 'python3 -ISB matrix.py post-editor 2>probe-error' Enter
    fi
    for _ in {1..80}; do
        if [[ -f $tree/matrix-$role && -f $state/workspace/home/matrix-$role && -f $state/workspace/cache/matrix-$role ]]; then return 0; fi
        [[ ! -s $tree/probe-error ]] || break
        sleep .05
    done
    head -n 12 "$tree/probe-error" >&2
    return 1
}
check_yank() {
    local marker=$1
    for _ in {1..100}; do
        if [[ $(t capture-pane -pt editor) == *'🔒 Restricted'* ]]; then break; fi
        sleep .05
    done
    check_permissions editor
    printf '%s\n' "$marker" >"$tree/file.txt"
    t send-keys -t editor ':edit file.txt' Enter
    # Only the fixed write endpoint is visible, never the compositor.
    printf 'private text' | wl-copy
    rm -f "$tree/blocked"
    t send-keys -t editor ':lua if not vim.env.WAYLAND_DISPLAY and vim.fn.getreg("+") == "" then vim.fn.writefile({"ok"}, "blocked") end' Enter
    for _ in {1..40}; do [[ ! -e $tree/blocked ]] || break; sleep .05; done
    [[ -e $tree/blocked ]]
    t send-keys -t editor Space y y
    for _ in {1..50}; do
        if timeout 1 wl-paste -n >"$tmp/result" 2>/dev/null && cmp -s "$tree/file.txt" "$tmp/result"; then return 0; fi
        sleep .05
    done
    t capture-pane -pt editor >&2
    return 1
}
check_yank initial
t send-keys -t editor ':q' Enter
for _ in {1..100}; do
    [[ $(t capture-pane -pt editor) == *'❯'* ]] && break
    sleep .05
done
check_permissions post-editor
# A concurrent shell in the same worktree must not inherit the editor grant.
"$repo/bin/.local/scripts/sandbox" --workspace --worktree "$tree" -- bash -c \
    '[[ ! -e /run/agent/yank.sock && ! -e /opt/workspace/clipboard.py ]]'
# Exercise the mounted socket directly: the sender's size check alone cannot
# protect the host listener from other processes in the editor pane.
cat >"$tree/yank.py" <<'PY'
from pathlib import Path
import socket
import subprocess

limit = 1024 * 1024
payload = '✓'.encode() + b'x' * (limit - 3)
Path('expected').write_bytes(payload)
sender = ['python3', '-ISB', '/opt/workspace/clipboard.py']
for invalid in (b'', payload + b'x'):
    result = subprocess.run(sender, input=invalid, capture_output=True, timeout=5)
    assert result.returncode and b'at most 1 MiB' in result.stderr
subprocess.run(sender, input=payload, check=True, timeout=5)
for invalid in (b'', b'embedded\0nul', b'bad\xff', payload + b'x'):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(4)
        client.connect('/run/agent/yank.sock')
        client.sendall(invalid)
        client.shutdown(socket.SHUT_WR)
        assert client.recv(1) == b''
# Without a write-side EOF the listener must time out, not copy a prefix
# or block subsequent yanks indefinitely.
with socket.socket(socket.AF_UNIX) as stalled:
    stalled.settimeout(4)
    stalled.connect('/run/agent/yank.sock')
    stalled.sendall(b'unfinished')
    assert stalled.recv(1) == b''
Path('limits-ok').touch()
PY
t send-keys -t editor 'python3 -ISB yank.py 2>yank-error' Enter
for _ in {1..200}; do
    [[ ! -e $tree/limits-ok && ! -s $tree/yank-error ]] || break
    sleep .05
done
if [[ ! -e $tree/limits-ok ]]; then head -n 12 "$tree/yank-error" >&2; exit 1; fi
timeout 3 wl-paste -n >"$tmp/result"
cmp "$tree/expected" "$tmp/result"
t send-keys -t editor 'vim .' Enter
check_yank reopened
t source-file "$repo/tmux/.tmux.conf"
t copy-mode -t editor
t send-keys -t editor -X start-of-line
t send-keys -t editor v l l y
[[ -n $(t show-buffer) ]]
echo 'Clipboard limits, sibling isolation, editor relaunch and native tmux copy passed.'
