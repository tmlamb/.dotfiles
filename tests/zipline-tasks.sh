#!/usr/bin/bash
# Disposable orchestrator, two worktrees, one worker VM and a fake provider.
set -euo pipefail
cd "$(dirname "$0")/.."
fixture=$(mktemp -d "$HOME/workspaces/zipline-tasks.XXXXXXXX")
export ZIPLINE_WORKSPACES=$fixture XDG_CONFIG_HOME=$fixture/config
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset TMUX TMUX_PANE ZIPLINE_SANDBOX ZIPLINE_SANDBOX_BACKEND ZIPLINE_SANDBOX_NETWORK
lib=$fixture/tools/lib/zipline
socket=$fixture/server.sock
tmux() { command tmux -S "$socket" -f /dev/null "$@"; }
cleanup() {
    local key
    if [[ -n ${provider:-} ]]; then kill "$provider" 2>/dev/null || :; fi
    tmux list-sessions -F '#{@zipline-vm}' >"$fixture/keys" 2>/dev/null || :
    tmux kill-server 2>/dev/null || :
    while read -r key; do
        if [[ $key =~ ^[0-9a-f]{64}$ ]]; then
            systemctl --user stop "zipline-vm-$key" 2>/dev/null || :
            rm -rf -- "$HOME/.local/state/sandbox/vms/$key"
        fi
    done <"$fixture/keys"
    if [[ ${worker:-} =~ ^[a-f0-9]{64}$ ]]; then
        systemctl --user stop "zipline-vm-$worker" 2>/dev/null || :
        rm -rf -- "$HOME/.local/state/sandbox/vms/$worker"
    fi
    rm -rf -- "$fixture"
}
trap cleanup EXIT
mkdir -p "$fixture/tools/lib"
cp -R bin/.local/lib/zipline "$lib"
ln -sf "$PWD/bin/.local/lib/zipline/vm-profile.sh" "$lib/vm-profile.sh"
ln -s "$PWD/bin/.local/scripts" "$fixture/tools/scripts"
mv "$lib/vm-pi.mts" "$lib/real-pi.mts"
cp tests/vm-pi-fixture.mjs "$lib/vm-pi.mts"
node tests/vm-pi-server.mjs "$fixture/tools/lib/fake.sock" &
provider=$!
# Isolate the registry and use only fixture authorizations. The pane launcher
# still consumes the one-time prompt at its real host path.
mv "$lib/tasks.py" "$lib/real_tasks.py"
cat >"$lib/tasks.py" <<'PY'
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).parent))
import real_tasks as tasks
assert sys.argv[1] == 'serve'
root = Path(sys.argv[2])
assert root == tasks.LIB.parent.parent.parent
tasks.ALLOW = root / 'delegates'
tasks.STATE = root / 'records'
original = tasks.run
def launch(*args, **kwargs):
    if 'task-launch' in args:
        key = args[-2]
        dest = tasks.HOME / '.local/state/zipline/tasks'
        prompt = dest / (key + '.prompt')
        with prompt.open('x') as file:
            file.write((tasks.STATE / prompt.name).read_text())
        try:
            return original(*args, **kwargs)
        except Exception:
            prompt.unlink(missing_ok=True)
            raise
    return original(*args, **kwargs)
tasks.run = launch
tasks.serve(root, *sys.argv[3:])
PY
git init -qb main "$fixture/remote"
git -C "$fixture/remote" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm initial
for repo in client server; do
    node "$lib/bridge.mts" git clone "$fixture" "$fixture/remote" "$fixture/$repo"
done
printf 'client\nserver\n' >"$fixture/delegates"
tmux new-session -ds original -x 140 -y 40 /usr/bin/sleep infinity
tmux source-file tmux/.tmux.conf
tmux new-window -t original:1 /usr/bin/bash -p "$lib/host.sh" orchestrator
wait_screen() {
    for _ in {1..350}; do
        if [[ $(tmux capture-pane -pt "$1" 2>/dev/null) == *"$2"* ]]; then return; fi
        sleep .1
    done
    tmux capture-pane -pt "$1" >&2 || :
    return 1
}
wait_screen original:1 'Import this directory?'
tmux send-keys -t original:1 y Enter
wait_screen zipline-orchestrator: fixture
cli=$HOME/.local/state/sandbox/gondolin-$(jq -r .gondolin.version "$lib/runtime.json")/node_modules/.bin/gondolin
vm=$(tmux show-environment -t zipline-orchestrator ZIPLINE_VM_ID)
export XDG_CACHE_HOME=/run/user/$UID/zipline-vm
guest() { timeout 100 "$cli" exec --sock "${vm#*=}" -- "$@"; }
guest /run/tasks/task repos | jq -e '. == ["client", "server"]'
# shellcheck disable=SC2016 # The guest shell receives the request as data.
response=$(guest bash -ec 'printf "%s" "$1" | /run/tasks/task create client server' client 'first prompt $(false); "quoted"')
session=$(jq -er .session <<<"$response")
[[ $(tmux show-options -qv -t "$session" @zipline-delegation) =~ ^[0-9a-f]{16}$ ]]
[[ $(tmux show-options -qv -t "$session" @zipline-sandbox | jq '.worktrees | length') == 2 ]]
wait_screen "$session:" fixture-reply
guest /run/tasks/task list | jq -e 'length == 1 and .[0].state == "launched"'
[[ $(tmux display-message -pt original: '#{session_name}') == original ]]
worker=$(tmux show-options -qv -t "$session" @zipline-vm)
vm=$(tmux show-environment -t "$session" ZIPLINE_VM_ID)
mapfile -t paths < <(tmux show-options -qv -t "$session" @zipline-sandbox | jq -r '.context, .worktrees[]')
guest rm "${paths[0]}/pi-tool-result"
live=$(guest bash -ec "$(<"$lib/guest/task-audit")" live "${paths[@]}")
[[ $(grep -c '^agent/' <<<"$live") == 2 ]]
guest touch "${paths[2]}/unpublished"
if guest bash -ec "$(<"$lib/guest/task-audit")" live "${paths[@]}"; then exit 1; fi
guest rm "${paths[2]}/unpublished"
# Exercise the real reaper against disposable repositories and a private
# tmux server. Only GitHub is simulated; no real task registry is writable.
owner=$(tmux show-options -qv -t "$session" @zipline-vm-owner)
TMUX="$socket,0,0" python3 -ISB - "$lib" "$fixture" "$worker" "$owner" "${vm#*=}" <<'PY'
import json, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import task_cleanup as reaper
root, disk, owner, vm = Path(sys.argv[2]), *sys.argv[3:]
task = json.loads(next((root / 'records').glob('*.json')).read_text())
assert task['disk'] == disk and Path(task['selected']).parent == root
image = reaper.SANDBOX / 'vms' / disk / 'root.ext4'
origin = json.loads(Path(str(image) + '.origin.json').read_text())
assert origin['workspaces'] == str(root)
info = image.stat()
pin = dict(session=task['session'], disk=f'{info.st_dev}:{info.st_ino}', sources=origin['sources'], owner=owner, vm=vm)
Path(str(image) + '.owner.json').write_text(json.dumps(pin))
Path(str(image) + '.task.json').write_text('[{"repo":""}]')
real = reaper.bridge
calls = []
def fixture(*args, data=''):
    if args[0] != 'task-branches':
        return real(*args, data=data)
    assert len(json.loads(data)['heads']) == 2
    calls.append(args[1])
reaper.bridge = fixture
reaper.cleanup(root, task)
assert calls == ['verify', 'verify', 'remove']
assert not image.exists() and not Path(task['selected']).exists()
for tree in task['trees']:
    assert not Path(tree['worktree_dir']).exists()
    assert not reaper.git(tree['repo_root'], 'branch', '--list', task['branch'])
PY
echo 'Orchestrator transport, detached context, interactive Pi and independent disk audit passed.'
