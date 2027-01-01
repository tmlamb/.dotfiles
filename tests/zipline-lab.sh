#!/usr/bin/bash
# Hardware integration: real picker, private tmux, fake GitHub, clipboard and inference.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
unset TMUX TMUX_PANE
case ${1:-} in
    ''|--dotfiles|--ansible) ;;
    *) echo 'Usage: zipline-lab.sh [--dotfiles|--ansible]' >&2; exit 2 ;;
esac
work=$(mktemp -d "$HOME/arch-test.XXXXXXXX")
lib=$work/lib/zipline
server=$work/mux
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null XDG_CONFIG_HOME=$work/config
export ZIPLINE_WORKSPACES=$work/projects ZIPLINE_AGENT=pi ZIPLINE_EDITOR=nvim ZIPLINE_SANDBOX_FORWARD=''
tree=$ZIPLINE_WORKSPACES/sample/topic
session=lab-sample-topic
tmux() { command tmux -S "$server" -f /dev/null "$@"; }
cleanup() {
    tmux kill-server 2>/dev/null || :
    if [[ ${key:-} =~ ^[a-f0-9]{64}$ ]]; then
        systemctl --user stop "zipline-vm-$key" 2>/dev/null || :
        rm -rf -- "$HOME/.local/state/sandbox/vms/$key"
    fi
    if [[ -n ${client:-} ]]; then kill "$client" 2>/dev/null || :; fi
    if [[ -n ${broker:-} ]]; then kill "$broker" 2>/dev/null || :; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
mkdir -p "$work/lib" "$work/scripts" "$XDG_CONFIG_HOME/zipline" "$ZIPLINE_WORKSPACES/sample"
# shellcheck disable=SC2016
printf '%s\n' 'ZIPLINE_ROOTS=("$ZIPLINE_WORKSPACES")' >"$XDG_CONFIG_HOME/zipline/config"
git init -qb main "$work/source"
echo original >"$work/source/file"
if [[ ${1:-} == --dotfiles ]]; then
    # A single synthetic commit, not the host repository or its Git history.
    git archive HEAD -- .gitignore arch bin nvim personal/.config/personal/{alias,env} pi pi-broker tests tmux zsh |
        tar -xf - -C "$work/source"
    echo new >"$work/source/bin/.local/scripts/new-link"
    printf '#!/bin/bash\ntouch /tmp/ran-installer\n' >"$work/source/install"
    chmod +x "$work/source/install"
fi
git -C "$work/source" add .
git -C "$work/source" -c user.name=test -c user.email=test@example.org commit -qm initial
git clone -q --bare "$work/source" "$ZIPLINE_WORKSPACES/sample/.bare"
git -C "$ZIPLINE_WORKSPACES/sample/.bare" worktree add -qb topic "$tree"
git -C "$tree" remote set-url origin git@github.com:fixture/private.git
cp -R bin/.local/lib/zipline "$lib"
cp bin/.local/scripts/zipline "$work/scripts/"
if [[ ${1:-} == --dotfiles ]]; then
    printf '%s\n' '{"fixture/private":".dotfiles"}' >"$lib/lab/home-links.json"
elif [[ ${1:-} == --ansible ]]; then
    printf '%s\n' '{"fixture/private":"ansible"}' >"$lib/lab/home-links.json"
fi
# Only the disposable controller sees mocks. Never route to live services.
printf '\nservice_options+=(-p PrivateNetwork=yes)\n' >>"$lib/vm-owner.sh"
mv "$lib/vm-github.mts" "$lib/policy.mts"
cp tests/vm-github-fixture.mjs "$lib/vm-github.mts"
mv "$lib/vm-pi.mts" "$lib/real-pi.mts"
cp tests/vm-pi-fixture.mjs "$lib/vm-pi.mts"
mv "$lib/vm-desktop.mts" "$lib/real-desktop.mts"
cat >"$lib/vm-desktop.mts" <<'JS'
import { writeFileSync } from 'node:fs';
import * as desktop from './real-desktop.mts';
export const browserHook = repos => desktop.browserHook(repos, async () => { throw Error('No browser'); });
export const clipboardHook = attached => desktop.clipboardHook(attached,
  async text => writeFileSync(`${process.argv[4]}.copied`, text));
JS
node tests/vm-pi-server.mjs "$work/lib/fake.sock" &
broker=$!
tmux new-session -ds anchor -x 130 -y 40 /usr/bin/sleep infinity
tmux source-file tmux/.tmux.conf
tmux set-option -g default-shell /usr/bin/bash
wait_screen() {
    local screen
    for _ in {1..600}; do
        screen=$(tmux capture-pane -pt "$1" 2>/dev/null || :)
        [[ $screen == *"$2"* ]] && return 0
        sleep .1
    done
    printf '%s\n' "$screen" >&2
    return 1
}
open_lab() {
    local pane
    pane=$(tmux new-window -dt anchor -P -F '#{pane_id}' /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$work/scripts/zipline" "$@")
    wait_screen "$pane" 'workspace ['
    tmux send-keys -t "$pane" sample
    wait_screen "$pane" ']> sample'
    if (( $# == 0 )); then
        wait_screen "$pane" '🟢 Sandbox'
        tmux send-keys -t "$pane" BTab
        wait_screen "$pane" '🔴 Host'
        tmux send-keys -t "$pane" BTab
    fi
    wait_screen "$pane" '🔵 Lab'
    tmux send-keys -t "$pane" Enter
    wait_screen "$pane" 'sample worktree>'
    wait_screen "$pane" 'topic'
    wait_screen "$pane" '🔵 Lab'
    tmux send-keys -t "$pane" Enter
    for _ in {1..100}; do
        key=$(tmux show-options -qv -t "$session" @zipline-vm 2>/dev/null || :)
        [[ $key =~ ^[0-9a-f]{64}$ ]] && break
        sleep .1
    done
    [[ $key =~ ^[0-9a-f]{64}$ ]] || { tmux capture-pane -pt "$pane" >&2; exit 1; }
    wait_screen "$session:" '🔵 Lab sample-topic'
    [[ $(tmux list-windows -t "$session" -F '#{window_name}') == Lab ]]
    guest 'tmux has-session -t =lab
        for _ in {1..100}; do tmux capture-pane -pt lab:pi | grep -q fixture && exit 0; sleep .1; done
        tmux capture-pane -pt lab:pi >&2; exit 1'
    [[ $(tmux display-message -pt "$session:" '#{E:status-right}') == '#[fg=blue]Ctrl-] host picker#[default]' ]]
    # shellcheck disable=SC2016 # Inspect the actual running guest panes.
    guest '
        tmux show-environment -g ZIPLINE_TMUX_STATUS | grep -qx ZIPLINE_TMUX_STATUS=1
        test "$(tmux display-message -pt lab:3 "#{E:status-right}")" = "#[fg=blue]🔵 Lab#[default] sample-topic"
        for _ in {1..100}; do tmux capture-pane -pt lab:3 | grep -q topic && break; sleep .1; done
        tmux capture-pane -pt lab:3 | grep -q topic
        for pane in 1 pi 3; do
            screen=$(tmux capture-pane -pt lab:$pane)
            if grep -Eq "Arch Lab|🔴 Host|🟢 Sandbox|🔵 Lab" <<<"$screen"; then echo "$screen" >&2; exit 1; fi
        done
    '
    nonce=$(tmux show-options -qv -t "$session" @zipline-vm-owner)
}
stop_lab() {
    tmux kill-session -t "$session"
    for _ in {1..100}; do
        [[ $(systemctl --user show -p LoadState --value "zipline-vm-$key.service") == not-found ]] && return
        sleep .5
    done
    return 1
}
guest() {
    local id runtime
    id=$(tmux show-environment -t "$session" ZIPLINE_VM_ID)
    runtime=$HOME/.local/state/sandbox/gondolin-$(jq -er .gondolin.version "$lib/runtime.json")
    XDG_CACHE_HOME=/run/user/$UID/zipline-vm "$HOME/.local/bin/node" "$runtime/node_modules/.bin/gondolin" \
        exec --sock "${id#*=}" --cwd "$tree" -- runuser -u tom -- env HOME=/home/tom XDG_RUNTIME_DIR=/run/user/1000 \
        PATH=/home/tom/.local/bin:/home/tom/.local/scripts:/usr/local/bin:/usr/bin PI_OFFLINE=1 ZIPLINE_VM=1 \
        GIT_TERMINAL_PROMPT=0 bash -ec "$1"
}
control() { curl -qfsS --unix-socket "/run/user/$UID/zipline-vm/$nonce.sock" "$@"; }
open_lab
dir=$HOME/.local/state/sandbox/vms/$key
remote=$dir/fixture/private.git
git clone -q --bare --no-hardlinks "$work/source" "$remote"
if [[ ${1:-} == --dotfiles ]]; then
    # shellcheck disable=SC2016 # Check guest paths and the guest Git checkout.
    guest '
        [[ -L ~/.dotfiles && ~/.dotfiles -ef . && ! -e /tmp/ran-installer ]]
        [[ ~/.zshrc -ef zsh/.zshrc && ~/.tmux.conf -ef tmux/.tmux.conf ]]
        [[ ~/.local/scripts/zipline -ef bin/.local/scripts/zipline ]]
        [[ ~/.local/scripts/new-link -ef bin/.local/scripts/new-link ]]
        [[ -d pi/node_modules && -z $(git status --porcelain) ]]
        echo edited >>bin/.local/scripts/new-link
    '
else
    # shellcheck disable=SC2016
    guest 'test ! -L ~/.dotfiles; test -z "$(git -C ~/.dotfiles remote)"'
fi
if [[ ${1:-} == --ansible ]]; then
    guest 'test -L ~/ansible; test ~/ansible -ef .'
else
    # shellcheck disable=SC2016
    guest 'test ! -L ~/ansible; test -z "$(git -C ~/ansible remote)"'
fi
# shellcheck disable=SC2016 # Expanded by the guest shell only.
guest '
    test "$(id -un)" = tom; sudo -n true
    test "$(</proc/1/comm)" = systemd
    systemctl is-system-running; systemctl --user is-system-running
    test -L ~/.zshrc; test -L ~/.local/scripts/zipline
    test ! -e ~/.ssh/authorized_keys
    if systemctl is-active --quiet sshd; then exit 1; fi
    test "$(git branch --show-current)" = topic
    test "$(git remote get-url origin)" = https://github.com/fixture/private.git
    echo guest >file; git -c user.name=Test -c user.email=test@example.org commit -qam offline
    if git push; then exit 1; fi
    if [[ -e ~/.pi/agent/auth.json ]]; then jq -e "length == 0" ~/.pi/agent/auth.json; fi
    docker info --format "{{.ServerVersion}}"; docker compose version; docker buildx version
    pnpm -v; go version; delta --version
    curl -fsS --unix-socket /run/agent/pi-broker.sock http://localhost/models | grep -q fixture
    test "$(curl -sS -o /dev/null -w "%{http_code}" https://example.invalid)" = 403
    test "$(curl -sS --data-binary detached -o /dev/null -w "%{http_code}" http://clipboard.internal/copy)" = 502
    cd /tmp; pi --no-session -p "first prompt" | grep -q fixture-reply; grep -qx from-pi pi-tool-result
'
[[ ! -e $dir/root.ext4.copied && $(<"$tree/file") == original ]]
control http://localhost/ | jq -e 'any(.[]; .key == "https://example.invalid" and .denied.count > 0)' >/dev/null
control -X POST 'http://localhost/?key=git:fixture/private:topic&action=session' >/dev/null
guest 'git push; if git push origin HEAD:refs/heads/main; then exit 1; fi'
[[ $(git -C "$remote" show topic:file) == guest && $(git -C "$remote" show main:file) == original ]]
control -X POST 'http://localhost/?key=git:fixture/private:topic&action=revoke' >/dev/null
guest 'if git push; then exit 1; fi'
mkfifo "$work/input"
TERM=xterm-256color script -qec "tmux -S '$server' attach -t $session" /dev/null <>"$work/input" >"$work/client" &
client=$!
for _ in {1..50}; do
    [[ $(tmux display-message -pt "$session:" '#{session_attached}') == 1 ]] && break
    sleep .1
done
guest 'curl -fsS --data-binary arch-copy http://clipboard.internal/copy'
# Send input through a real outer client, not send-keys (which bypasses bindings).
exec 4>"$work/input"
printf '\002d' >&4
wait_screen "$session:" 'Guest tmux detached'
printf '\r' >&4
wait_screen "$session:" '🔵 Lab sample-topic'
printf '\002c' >&4
wait_screen "$session:" '4:'
guest 'tmux list-windows -t lab | wc -l | grep -qx 4; tmux kill-window -t lab:4'
guest 'mkdir ~/workspaces/nested-probe
    cd ~/.dotfiles/bin/.local/scripts; mv zipline zipline.orig
    printf "%s\n" "#!/usr/bin/bash" "touch /tmp/edited-launcher" "exec ~/.dotfiles/bin/.local/scripts/zipline.orig" >zipline
    chmod +x zipline'
printf '\006' >&4
wait_screen "$session:" 'workspace ['
guest 'test -f /tmp/edited-launcher; cd ~/.dotfiles/bin/.local/scripts; mv zipline.orig zipline'
[[ $(tmux list-windows -t "$session" -F '#{window_name}') == Lab ]]
printf 'nested-probe' >&4
wait_screen "$session:" ']> nested-probe'
printf '\r' >&4
wait_screen "$session:" 'Import this directory?'
printf 'y\r' >&4
wait_screen "$session:" '🟢 Sandbox'
guest 'tmux show-environment -t nested-probe ZIPLINE_VM_ID | grep -q ^ZIPLINE_VM_ID=; tmux kill-session -t nested-probe'
wait_screen "$session:" '🔵 Lab sample-topic'
printf '\035' >&4
wait_screen "$session:" 'workspace ['
[[ $(tmux list-windows -t "$session" | wc -l) == 2 ]]
printf '\033' >&4
exec 4>&-
grep -qx arch-copy "$dir/root.ext4.copied"
tmux detach-client -s "$session"
wait "$client"
unset client
TMUX="$server,0,0" "$work/scripts/zipline" vm-export "$session" >"$work/live.tar"
[[ $(tar -xOf "$work/live.tar" "${tree#/}/file") == guest ]]
stop_lab
# Changes to the host mapping must not reconfigure an existing disk.
printf '%s\n' '{}' >"$lib/lab/home-links.json"
open_lab lab
if [[ ${1:-} == --dotfiles ]]; then
    guest 'test ~/.dotfiles -ef .; grep -qx edited ~/.local/scripts/new-link'
elif [[ ${1:-} == --ansible ]]; then
    guest 'test ~/ansible -ef .; grep -qx guest ~/ansible/file'
fi
guest 'grep -qx guest file; if git push; then exit 1; fi; cd ~/.dotfiles; bash tests/zipline-vm.sh --agent-off'
stop_lab
TMUX="$server,0,0" "$work/scripts/zipline" vm-recover "$key" >"$work/stopped.tar"
[[ $(tar -xOf "$work/stopped.tar" "${tree#/}/file") == guest ]]
echo 'PASS: Lab, guest tmux, edited Ctrl-F launcher, nested Sandbox, Ctrl-] host picker, fake Pi and clipboard, scoped Git, restart, nested agent-off, export and recovery'
