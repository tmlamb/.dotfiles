#!/usr/bin/bash
# Native disk test. Pass --docker to also exercise temporary web grants and
# Compose persistence. --pitcher PATH runs a full cold build of a trusted
# Probable Pitcher HEAD in a disposable VM, with a loopback listener on 3000.
# No model calls or user sessions.
set -euo pipefail
cd "$(dirname "$0")/.."
zl=bin/.local/scripts/zipline
source bin/.local/scripts/zipline
source bin/.local/lib/zipline/vm-disks.sh
unset TMUX TMUX_PANE ZIPLINE_SANDBOX ZIPLINE_SANDBOX_BACKEND ZIPLINE_SANDBOX_NETWORK
base=$HOME
if [[ ${1-} == --agent-off || ${1-} == --directory ]]; then base=$HOME/workspaces; fi
fixture=$(mktemp -d "$base/zipline-vm.XXXXXXXX")
export ZIPLINE_WORKSPACES=$fixture XDG_CONFIG_HOME=$fixture/config
export ZIPLINE_AGENT=bash ZIPLINE_EDITOR=nvim ZIPLINE_SANDBOX_FORWARD=''
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
tree="$fixture/a repo/topic"
test_socket=$fixture/test.sock
tmux() { command tmux -S "$test_socket" -f /dev/null "$@"; }
vmkey=''
cleanup() {
    if [[ -n ${browser_pid:-} ]]; then kill "$browser_pid" 2>/dev/null || :; wait "$browser_pid" || :; fi
    if [[ -n ${broker_pid:-} ]]; then kill "$broker_pid" 2>/dev/null || :; fi
    tmux kill-server 2>/dev/null || :
    if [[ $vmkey =~ ^[a-f0-9]{64}$ ]]; then
        systemctl --user stop "zipline-vm-$vmkey" 2>/dev/null || :
        rm -rf -- "$HOME/.local/state/sandbox/vms/$vmkey" "$HOME/.local/state/sandbox/vm-backups/$vmkey".*
    fi
    rm -rf -- "$fixture"
}
trap cleanup EXIT
load_config
# shellcheck disable=SC2031 # load_config above sets this in the current shell.
[[ $ZIPLINE_SANDBOX == workspace ]]
if (ZIPLINE_SANDBOX_BACKEND=invalid; load_config) 2>"$fixture/error"; then exit 1; fi
if (ZIPLINE_SANDBOX_NETWORK=host; load_config) 2>"$fixture/error"; then exit 1; fi
git init -qb main "$fixture/main"
echo original >"$fixture/main/file"
case ${1-} in
    --docker)
        cp tests/zipline-vm-compose.yml "$fixture/main/compose.yaml"
        cp tests/zipline-vm-ca.sh "$fixture/main/ca.sh"
        ;;
    --pitcher)
        git -C "${2:?missing Probable Pitcher path}" archive HEAD >"$fixture/main/source.tar"
        cp tests/zipline-vm-pitcher.sh "$fixture/main/test.sh"
        ZIPLINE_SANDBOX_FORWARD=3000 ;;
    --git|--pi|--browser|--toolchains|--security)
        if [[ $1 == --toolchains ]]; then cp tests/zipline-vm-toolchains.sh "$fixture/main/toolchains.sh"; fi
        if [[ $1 == --browser ]]; then cp tests/vm-browser-fixture.mjs "$fixture/main/dev.mjs"; fi
        # Only the disposable controller uses a mock transport.
        mkdir -p "$fixture/lib"
        cp -R "$lib" "$fixture/lib/zipline"
        ln -sf "$lib/vm-profile.sh" "$fixture/lib/zipline/vm-profile.sh"
        ln -s "$PWD/bin/.local/scripts" "$fixture/scripts"
        lib=$fixture/lib/zipline
        if [[ $1 == --git ]]; then
            # Resolve working Neovim config from the real checkout, not the mock controller.
            ln -sf "$PWD/bin/.local/lib/zipline/vm-profile.mts" "$lib/vm-profile.mts"
            mv "$lib/vm-github.mts" "$lib/policy.mts"
            cp tests/vm-github-fixture.mjs "$lib/vm-github.mts"
            mv "$lib/vm-desktop.mts" "$lib/real-desktop.mts"
            cat >"$lib/vm-desktop.mts" <<'JS'
import { writeFileSync } from 'node:fs';
import * as desktop from './real-desktop.mts';
const record = suffix => value => writeFileSync(`${process.argv[4]}.${suffix}`, value);
export const browserHook = repos => desktop.browserHook(repos, record('opened'));
export const clipboardHook = () => desktop.clipboardHook(() => true, record('copied'));
JS
        else
            mv "$lib/vm-pi.mts" "$lib/real-pi.mts"
            cp tests/vm-pi-fixture.mjs "$lib/vm-pi.mts"
            fake=$fixture/lib/fake.sock
            node tests/vm-pi-server.mjs "$fake" &
            broker_pid=$!
        fi ;;
    --profile)
        # Exercise live dotfile edits without modifying the user's configuration.
        config=$fixture/dotfiles
        mkdir -p "$config/bin/.local/lib" "$config/zsh" "$config/personal/.config/personal"
        cp -R "$lib" "$config/bin/.local/lib/zipline"
        ln -sf "$lib/vm-profile.sh" "$config/bin/.local/lib/zipline/vm-profile.sh"
        ln -s "$PWD/bin/.local/scripts" "$config/bin/.local/scripts"
        lib=$config/bin/.local/lib/zipline
        # Redirect only the personal config reader, not the VM runtime home.
        mv "$lib/vm-profile.mts" "$lib/real-profile.mts"
        cat >"$lib/vm-profile.mts" <<'JS'
import { personalConfig as read } from './real-profile.mts';
export * from './real-profile.mts';
export const personalConfig = () => read(undefined, import.meta.dirname);
JS
        git config --file "$lib/.gitconfig" user.name 'Fixture Author'
        git config --file "$lib/.gitconfig" user.email 'fixture@example.invalid'
        git config --file "$lib/.gitconfig" pull.ff only
        git config --file "$lib/.gitconfig" core.pager delta
        git config --file "$lib/.gitconfig" interactive.diffFilter 'delta --color-only'
        git config --file "$lib/.gitconfig" delta.navigate true
        git config --file "$lib/.gitconfig" delta.dark true
        git config --file "$lib/.gitconfig" credential.helper '!not-for-guests'
        cp -R nvim "$config/"
        cp zsh/{.zshrc,.p10k.zsh} "$config/zsh/"
        cp personal/.config/personal/alias "$config/personal/.config/personal/"
        echo 'vim.g.removed_probe = true' >"$config/nvim/.config/nvim/lua/removed.lua"
        ;;
    --metro)
        echo 22.21.1 >"$fixture/main/.nvmrc"
        echo '{"name":"zipline-metro","private":true,"main":"index.js","dependencies":{"expo":"54.0.36","react":"19.1.0","react-native":"0.81.5"}}' >"$fixture/main/package.json"
        echo '{"expo":{"name":"Zipline","slug":"zipline","version":"1.0.0"}}' >"$fixture/main/app.json"
        printf '%s\n' 'import {registerRootComponent} from "expo";' 'import {Text} from "react-native";' \
            'registerRootComponent(() => <Text>zipline-before</Text>);' >"$fixture/main/index.js" ;;
    --full-root|--delete|--context|--directory|--agent-off|--faults|--network|--recovery|'') ;;
    *) exit 2 ;;
esac
git -C "$fixture/main" add .
git -C "$fixture/main" -c user.name=Test -c user.email=test@example.invalid commit -qm initial
git clone -q --bare "$fixture/main" "$fixture/a repo/.bare"
git -C "$fixture/a repo/.bare" worktree add -qb topic "$tree"
if [[ ${1-} == --git ]]; then
    git -C "$tree" remote set-url origin git@github.com:fixture/private.git
fi
echo private >"$fixture/secret"
if [[ ${1-} == --security ]]; then
    source tests/zipline-vm-security.sh
    security_prepare
fi
# Reject a dirty first import before starting a service or consuming a bundle.
scope=$(bash -p "$lib/sandbox-agent.sh" --describe "$fixture" "$tree" '' repository)
# Keep the disposable key even when setup fails before tmux publishes it.
vmkey=$(vm_key <<<"$scope")
echo staged >"$tree/new"
git -C "$tree" add new
if bash -p "$lib/vm.sh" start "$test_socket" '$0' "$scope" '' 2>"$fixture/error"; then exit 1; fi
grep -q 'first VM launch requires a clean worktree' "$fixture/error"
[[ $(git -C "$tree" show :new) == staged ]]
git -C "$tree" restore --staged new
rm "$tree/new"
start() {
    tmux new-session -ds lab -x 130 -y 32 -c "$tree" /usr/bin/sleep infinity
    tmux source-file tmux/.tmux.conf
    tmux move-window -s lab:0 -t lab:1
    setup_worktree_windows lab "$tree"
    [[ $(tmux show-options -qv -t lab @zipline-vm) == "$vmkey" ]]
    nonce=$(tmux show-options -qv -t lab @zipline-vm-owner)
}
grant() {
    vm_network_request "$nonce" -X POST --url-query "key=$1" --url-query "action=${2:-session}" >/dev/null
}
# Probe the guest shell without depending on a particular prompt theme.
wait_shell() {
    local target=$1 attempt
    for ((attempt=0; attempt<120; attempt++)); do
        [[ $(tmux capture-pane -pt "$target") == *[![:space:]]* ]] && break
        sleep .1
    done
    # shellcheck disable=SC2016
    tmux send-keys -t "$target" '[[ $ZIPLINE_VM == 1 && -n $ZSH_VERSION ]] && echo shell-""ready' Enter
    wait_screen "$target" shell-ready
    [[ $(tmux capture-pane -pt "$target") != *'[VM]'* ]]
}
wait_screen() {
    local attempt
    for ((attempt=0; attempt<${3:-120}; attempt++)); do
        if [[ $(tmux capture-pane -pt "$1") == *"$2"* ]]; then return 0; fi
        sleep .1
    done
    tmux capture-pane -pt "$1" >&2
    return 1
}
guest() {
    local id
    id=$(tmux show-environment -t lab ZIPLINE_VM_ID)
    XDG_CACHE_HOME=/run/user/$UID/zipline-vm \
        "$HOME/.local/state/sandbox/gondolin-$gondolin_version/node_modules/.bin/gondolin" exec \
        --sock "${id#*=}" --cwd "$tree" -- bash -ec "$1"
}
stopped() {
    for _ in {1..350}; do
        if [[ $(systemctl --user show "zipline-vm-$1.service" -p LoadState --value) == not-found ]]; then return; fi
        sleep .1
    done
    echo "VM still running after owner vanished: $1" >&2
    return 1
}
if [[ ${1-} == --context ]]; then
    ctx=$fixture/pair
    mkdir "$ctx"
    git clone -q --bare "$fixture/main" "$fixture/second/.bare"
    git -C "$fixture/second/.bare" worktree add -qb topic "$fixture/second/topic"
    jq -n --arg first "${tree%/*}" --arg second "$fixture/second" '
        {version:1,type:"context",name:"pair",branch:"topic",repos:([$first,$second] |
            map({repo_root:.,worktree_dir:(. + "/topic")}))}' >"$ctx/.zipline.json"
    initial_context=$(context_snapshot "$WORKSPACES" "$ctx")
    save_context "$ctx" "$initial_context" "$initial_context"
    touch "$ctx/not-for-guest"
    tmux new-session -ds lab -x 130 -y 32 -c "$ctx" /usr/bin/sleep infinity
    tmux source-file tmux/.tmux.conf
    tmux move-window -s lab:0 -t lab:1
    setup_context_windows lab "$ctx"
    vmkey=$(tmux show-options -qv -t lab @zipline-vm)
    original_key=$vmkey
    wait_shell lab:4
    for index in 2 3; do
        wait_screen lab:$index 'file'
        tmux send-keys -t lab:$index ':call writefile(["edited"], "editor-probe")' Enter
    done
    tmux send-keys -t lab:4 '[[ -s AGENTS.md && -f .zipline.json && ! -e not-for-guest ]] && echo context-""ready' Enter
    wait_screen lab:4 context-ready
    guest 'grep -qx edited editor-probe && grep -qx edited ../../second/topic/editor-probe'
    [[ ! -e $tree/editor-probe && ! -e $fixture/second/topic/editor-probe ]]
    tmux kill-server
    stopped "$vmkey"
    start
    [[ $vmkey == "$original_key" ]]
    wait_shell lab:3
    tmux send-keys -t lab:3 '[[ -f editor-probe ]] && echo member-""ready' Enter
    wait_screen lab:3 member-ready
    wait_screen lab:1 'file'
    [[ $(tmux display-message -pt lab:1 '#{T:automatic-rename-format}') == nvim ]]
    split=$(tmux split-window -dP -F '#{pane_id}' -t lab:1)
    wait_shell "$split"
    [[ $(tmux display-message -pt "$split" '#{T:automatic-rename-format}') == zsh ]]
    tmux send-keys -t lab:1.0 ':qa' Enter
    for _ in {1..120}; do
        [[ $(tmux display-message -pt lab:1.0 '#{pane_title}') == zipline-zsh ]] && break
        sleep .1
    done
    [[ $(tmux display-message -pt lab:1.0 '#{T:automatic-rename-format}') == zsh ]]
    guest 'grep -qx edited editor-probe && grep -qx edited ../../second/topic/editor-probe'
    echo 'Two guest editors, context scope and reopen through member worktree passed.'
    exit 0
fi
if [[ ${1-} == --directory ]]; then
    tree=$fixture/plain
    mkdir -p "$tree/.ssh"
    echo local >"$tree/.hidden"
    policy=$(bash -p "$lib/vm-paths.sh" directory "$tree" off)
    scope=$(bash -p "$lib/sandbox-agent.sh" --describe "$fixture" "$tree" '' directory "$policy")
    vmkey=$(vm_key <<<"$scope")
    sid=$(tmux new-session -ds lab -P -F '#{session_id}' /usr/bin/sleep infinity)
    tmux set-option -t lab @zipline-sandbox "$scope"
    launch=(/usr/bin/bash -p "$lib/vm.sh" start "$test_socket" "$sid" "$scope" '')
    if "${launch[@]}" </dev/null 2>"$fixture/error"; then exit 1; fi
    grep -q 'credential metadata' "$fixture/error"
    rmdir "$tree/.ssh"
    if "${launch[@]}" </dev/null 2>"$fixture/error"; then exit 1; fi
    grep -q 'interactive confirmation required' "$fixture/error"
    printf -v cmd '%q ' "${launch[@]}"
    if printf 'n\n' | SHELL=/usr/bin/bash script -qec "$cmd" /dev/null; then exit 1; fi
    [[ ! -f $HOME/.local/state/sandbox/vms/$vmkey/root.ext4 ]]
    printf 'y\n' | SHELL=/usr/bin/bash script -qec "$cmd" /dev/null
    guest 'grep -qx local .hidden; echo changed >.hidden; test ! -e /run/agent/pi-broker.sock'
    grep -qx local "$tree/.hidden"
    echo 'Plain directory rejection, cancellation, confirmed copy and host isolation passed.'
    exit 0
fi
if [[ ${1-} == --agent-off ]]; then
    git clone --no-local "$tree" "$fixture/lab"
    tree=$fixture/lab
    policy=$(bash -p "$lib/vm-paths.sh" directory "$tree" off)
    scope=$(bash -p "$lib/sandbox-agent.sh" --describe "$fixture" "$tree" '' directory "$policy")
    vmkey=$(vm_key <<<"$scope")
    tmux new-session -ds launcher -x 130 -y 32 -c "$tree" /usr/bin/sleep infinity
    tmux source-file tmux/.tmux.conf
    tmux new-window -dt launcher:2 "$PWD/$zl" --no-agent "$tree"
    for _ in {1..300}; do
        if [[ $(tmux show-options -qv -t lab @zipline-vm 2>/dev/null) == "$vmkey" &&
              -z $(tmux show-options -qv -t lab @zipline-initializing) ]]; then break; fi
        sleep .1
    done
    [[ $(tmux show-options -qv -t lab @zipline-vm) == "$vmkey" ]]
    wait_shell lab:2
    [[ $(tmux list-windows -t lab | wc -l) == 2 ]]
    # Gondolin can acknowledge a TCP handshake before denying the stream.
    guest 'test ! -e /run/agent/pi-broker.sock
        test ! -e /run/agent/bin/pi
        test ! -e /root/.pi/agent/AGENTS.md
        if curl --max-time 3 -fsS http://broker.internal:9000/models; then exit 1; fi'
    echo 'Agent-off VM has no Pi profile, broker socket or working model endpoint.'
    exit 0
fi
# Sessions created while the picker is open must appear above ordinary paths.
ZIPLINE_SNAPSHOT=$fixture/order
printf '%s\n' "$tree" >"$ZIPLINE_SNAPSHOT"
start
wait_shell lab:3
if [[ ${1-} == --full-root ]]; then
    source tests/zipline-vm-full-root.sh
    exit 0
fi
if [[ ${1-} == --delete ]]; then
    guest 'git update-ref refs/remotes/origin/topic HEAD; echo edit >file; git stash -q; git commit -qm local --allow-empty; echo new >untracked'
    tmux new-session -ds picker -x 130 -y 32 -c "$fixture" "$PWD/bin/.local/scripts/zipline"
    wait_screen picker 'workspace ['
    tmux send-keys -t picker lab
    wait_screen picker 'ctrl-alt-x: delete VM'
    tmux send-keys -t picker M-C-x
    wait_screen picker 'Close session now?'
    tmux send-keys -t picker n Enter
    wait_screen picker 'Press Enter to return'
    tmux has-session -t lab
    tmux send-keys -t picker Enter
    wait_screen picker 'ctrl-alt-x: delete VM'
    tmux send-keys -t picker M-C-x
    wait_screen picker 'Close session now?'
    tmux send-keys -t picker y Enter
    wait_screen picker '1 changed/untracked, 1 stashes, 1 local-only commits' 400
    tmux send-keys -t picker d
    wait_screen picker 'Type DELETE'
    tmux send-keys -t picker "DELETE ${vmkey:0:12}" Enter
    wait_screen picker 'disk deleted'
    [[ ! -e $HOME/.local/state/sandbox/vms/$vmkey/root.ext4 && $(<"$tree/file") == original ]]
    # The picker must survive deleting its own session, too. Start a fresh
    # disk, using a real client on the disposable server for switch-client.
    tmux kill-server
    start
    wait_shell lab:3
    guest 'test ! -e untracked'
    mkfifo "$fixture/input"
    tmux new-session -ds before-delete /usr/bin/sleep infinity
    TERM=xterm-256color script -qec "tmux -S '$test_socket' attach -t before-delete" /dev/null <>"$fixture/input" >"$fixture/client" &
    client_pid=$!
    for _ in {1..50}; do [[ -n $(tmux list-clients -t before-delete) ]] && break; sleep .1; done
    tmux switch-client -t lab
    tmux new-window -t lab:6 "$PWD/bin/.local/scripts/zipline"
    wait_screen lab:6 'ctrl-alt-x: delete VM'
    tmux send-keys -t lab:6 M-C-x
    for _ in {1..70}; do
        review=$(tmux list-clients -F '#{session_id}')
        [[ $review == '$'* && $review != "$(tmux display-message -pt lab: '#{session_id}')" ]] && break
        sleep .1
    done
    wait_screen "$review:" 'Close session now?'
    tmux send-keys -t "$review:" y Enter
    wait_screen "$review:" 'Back up and delete' 400
    wait_screen "$review:" '/vm-backups/'
    tmux send-keys -t "$review:" d
    wait_screen "$review:" 'Type DELETE'
    tmux send-keys -t "$review:" "DELETE ${vmkey:0:12}" Enter
    wait_screen "$review:" 'disk deleted'
    # A more recently active session must not override the client's history.
    tmux rename-session -t before-delete renamed
    tmux new-session -ds unrelated /usr/bin/sleep infinity
    wait_screen "$review:" 'Press Enter to return'
    tmux send-keys -t "$review:" Enter
    for _ in {1..50}; do [[ $(tmux list-clients -F '#{session_name}') == renamed ]] && break; sleep .1; done
    [[ $(tmux list-clients -F '#{session_name}') == renamed ]]
    tmux detach-client -s renamed
    wait "$client_pid" || :
    disk=$HOME/.local/state/sandbox/vms/$vmkey/root.ext4
    [[ ! -e $disk ]]
    # Cancel an unpublished import during QEMU startup.
    sid=$(tmux new-session -ds cancel -P -F '#{session_id}' /usr/bin/sleep infinity)
    tmux set-option -t "$sid" @zipline-sandbox "$scope"
    bash -p "$lib/vm.sh" start "$test_socket" "$sid" "$scope" '' >"$fixture/start" 2>&1 &
    launcher=$!
    for _ in {1..100}; do [[ -s $disk.importing ]] && break; sleep .05; done
    [[ -s $disk.importing ]]
    tmux kill-session -t "$sid"
    if wait "$launcher"; then exit 1; fi
    stopped "$vmkey"
    [[ ! -e $disk.importing && ! -e $disk && ! -e $disk.origin.json ]]
    echo 'Picker deletion (including own session), cancellation, Git snapshot, host isolation and unpublished import cleanup passed.'
    exit 0
fi
rows=$(render_workspaces)
[[ $rows == '[session]'*$'\tvm\t'*$'\tlab\n[dir]'* && $rows != *'[VM]'* ]]
[[ $($zl vm-list) == *"${vmkey:0:12} "*busy*current* ]]
for op in vm-backup vm-reset; do
    if $zl "$op" "$vmkey" </dev/null 2>"$fixture/error"; then exit 1; fi
    grep -q 'VM busy' "$fixture/error"
done
if [[ ${1-} == --security ]]; then
    security_check
    exit 0
fi
if [[ ${1-} == --toolchains ]]; then
    tmux send-keys -t lab:3 'bash toolchains.sh >toolchains.log 2>&1 && echo versions-""ready || tail -15 toolchains.log' Enter
    wait_screen lab:3 versions-ready || { guest 'tail -40 toolchains.log'; exit 1; }
    # Test the startup editor, not a subprocess with a synthetic PATH.
    tmux send-keys -t lab:1 ':cd pitcher/packages/app' Enter ':call writefile([systemlist("node -v")[0],systemlist("pnpm -v")[0]], "editor-versions")' Enter
    guest 'timeout 8 sh -c "until test -s pitcher/packages/app/editor-versions; do sleep .1; done"
        grep -qx v22.21.1 pitcher/packages/app/editor-versions
        grep -qx 10.20.0 pitcher/packages/app/editor-versions
        echo 99.0.0 >.nvmrc'
    tmux new-window -dt lab:4 -c "$tree" /usr/bin/bash -p "$lib/sandbox-agent.sh" --pi-window
    wait_screen lab:4 fixture
    tmux send-keys -t lab:4 'first prompt check toolchains' Enter
    wait_screen lab:4 fixture-reply
    guest 'grep -qx v22.21.1 pi-versions; grep -qx 10.20.0 pi-versions; grep -qx v24.22.0 pi-versions; grep -qx 12.14.0 pi-versions'
    vm_network_request "$nonce" | jq -e 'all(.[]; .denied == null and .grant == "")'
    echo 'Offline Node and pnpm pins, lifecycle scripts, nested selection, editor and Pi passed.'
    exit 0
fi
if [[ ${1-} == --metro ]]; then
    source tests/zipline-vm-metro.sh
    exit 0
fi
if [[ ${1-} == --browser ]]; then
    source tests/zipline-vm-browser.sh
    exit 0
fi
if [[ ${1-} == --pi ]]; then
    guest 'curl -fsS --unix-socket /run/agent/pi-broker.sock http://localhost/models | grep -F fixture
        grep -q fixture /root/.pi/agent/settings.json
        test -f /run/agent/extensions/mentor/index.ts
        test -f /run/agent/skills/expo-router/SKILL.md
        test ! -e /root/.pi/agent/auth.json'
    wait_flag() {
        local value
        for _ in {1..100}; do
            value=$(tmux show-options -pqv -t "$1" "@zipline-$2")
            if [[ $value == "$3" ]]; then return; fi
            sleep .05
        done
        echo "Expected $1 $2=$3, got $value" >&2
        tmux capture-pane -pt "$1" >&2
        return 1
    }
    tmux new-window -dt lab:4 -c "$tree" /usr/bin/bash -p "$lib/sandbox-agent.sh" --session-agent pi --session-id testvm
    tmux new-window -dt lab:5 -c "$tree" /usr/bin/bash -p "$lib/sandbox-agent.sh" --pi-window
    wait_screen lab:4 fixture
    wait_screen lab:5 fixture
    wait_screen lab:4 'mentor, plan-mode, zipline.ts'
    tmux send-keys -t lab:4 '/skill:tea'
    wait_screen lab:4 'skill:teach'
    tmux send-keys -t lab:4 Escape C-u
    tmux send-keys -t lab:4 'first prompt' Enter
    wait_flag lab:4 working 1
    wait_flag lab:5 working ''
    wait_screen lab:4 fixture-reply
    guest 'grep -qx from-pi pi-tool-result'
    wait_flag lab:4 unread 1
    wait_flag lab:4 working ''
    wait_flag lab:5 unread ''
    tmux set-hook -pRt lab:4 pane-focus-in
    wait_flag lab:4 unread ''
    tmux send-keys -t lab:5 'second prompt' Enter
    wait_flag lab:5 working 1
    tmux send-keys -t lab:5 Escape
    wait_flag lab:5 working ''
    wait_flag lab:5 unread ''
    kill "$broker_pid"; wait "$broker_pid" || :
    rm -f "$fake"
    node tests/vm-pi-server.mjs "$fake" &
    broker_pid=$!
    for _ in {1..100}; do [[ ! -S $fake ]] || break; sleep .05; done
    tmux send-keys -t lab:5 'after restart' Enter
    wait_flag lab:5 working 1
    wait_flag lab:5 unread 1
    wait_screen lab:5 fixture-reply
    tmux kill-window -t lab:5
    guest 'node -e "const fs=require(\"node:fs\"),file=\"/root/.pi/agent/settings.json\"; const settings=require(file); settings.tuiMode=\"compact\"; settings.editorPaddingX=2; fs.writeFileSync(file,JSON.stringify(settings))"'
    vm_network_request "$nonce" | jq -e 'all(.[]; .grant == "" and .denied == null)'
    echo 'Real Pi TUI, independent working/unread indicators, focus, cancellation and broker restart passed.'
fi
if [[ ${1-} == --profile ]]; then
    # The installed editor must work without network, host Mason or host parsers.
    tmux send-keys -t lab:3 '(( $+functions[p10k] )) && alias gst && whence fzf && echo shell-""ready' Enter
    wait_screen lab:3 shell-ready
    prompt=$config/zsh/.p10k.zsh
    # shellcheck disable=SC2016 # Inspect a real guest commit and configuration.
    guest 'git commit --allow-empty -qm identity
        test "$(git log -1 --format="%an:%ae:%cn:%ce")" = "Fixture Author:fixture@example.invalid:Fixture Author:fixture@example.invalid"
        test "$(git config pull.ff)" = only
        if git config --get credential.helper; then exit 1; fi
        test "$(git var GIT_PAGER)" = delta
        test "$(git config interactive.diffFilter)" = "delta --color-only"
        test "$(git config delta.navigate)" = true && test "$(git config delta.dark)" = true
        delta --version && less --version >/dev/null
        echo highlighted >file
        TERM=xterm-256color GIT_TRACE=$PWD/pager.trace script -qec "git -c delta.paging=never diff -- file" /dev/null </dev/null >pager-output
        grep -q highlighted pager-output || { tail -30 pager-output; exit 1; }
        grep -q "run_command:.*delta" pager.trace || { tail -30 pager.trace; exit 1; }
        echo y | GIT_TRACE=$PWD/filter.trace git -c color.ui=always add -p -- file >patch-output
        grep -q "delta --color-only" filter.trace || { tail -30 filter.trace; exit 1; }
        test "$(git show :file)" = highlighted
        git restore --staged --worktree file'
    [[ $(guest 'sha256sum /opt/workspace/host-p10k.zsh' | cut -d' ' -f1) == "$(sha256sum "$prompt" | cut -d' ' -f1)" ]]
    if grep -q '^# Generated by Powerlevel10k' "$prompt"; then
        # shellcheck disable=SC2016 # Inspect the real running guest prompt.
        tmux send-keys -t lab:3 '[[ $POWERLEVEL9K_CONFIG_FILE == */host-p10k.zsh && $HOME == /root ]] && echo personal-""prompt' Enter
        wait_screen lab:3 personal-prompt
        wait_screen lab:3 'a repo topic'
        tmux send-keys -t lab:3 'mkdir -p apps/mobile && cd apps/mobile' Enter
        wait_screen lab:3 'a repo/apps/mobile topic'
        tmux send-keys -t lab:3 'cd ../.. && rmdir apps/mobile apps && echo back-""home' Enter
        wait_screen lab:3 back-home
    fi
    # shellcheck disable=SC2016 # Resolve PATH inside the guest.
    guest 'export PATH=/opt/workspace/tools/bin:$PATH XDG_CONFIG_HOME=/opt/workspace
        test -x /usr/bin/gopls && test -x /usr/bin/lua-language-server
        echo "const num: number = true" >probe.ts
        echo "{}" >tsconfig.json
        nvim --headless probe.ts "+lua assert(vim.o.relativenumber); assert(require(\"cmp\")); assert(require(\"telescope\")); assert(vim.treesitter.get_parser(0, \"typescript\")); assert(vim.wait(20000, function() return #vim.diagnostic.get(0, {severity=vim.diagnostic.severity.ERROR}) > 0 end)); vim.fn.writefile({\"passed\"}, \"lsp-ok\")" +qa
        grep -qx passed lsp-ok
        readlink /opt/workspace >before-refresh
        printf "# Instructions\n\n**Example**\n" >AGENTS.md
        nvim --headless AGENTS.md "+lua assert(vim.treesitter.get_parser(0, \"markdown\")); assert(vim.treesitter.language.add(\"markdown_inline\"))" +qa >markdown.log 2>&1
        test ! -s markdown.log || { cat markdown.log; exit 1; }
        cp /opt/workspace/software.digest before-software
        cp /opt/workspace/defaults/config.digest before-config
        grep -Eq "^[a-f0-9]{64}$" before-software
        grep -Eq "^[a-f0-9]{64}$" before-config
        test -f /opt/workspace/nvim/lua/removed.lua
        for file in /opt/workspace/{.zshrc,zshrc,alias,host-p10k.zsh,gitconfig,nvim/init.lua} /run/agent/{bin/pi,broker.ts,extensions/zipline.ts}; do
            test -f "$file"
            if (echo accidental >>"$file") 2>error; then exit 1; fi
            grep -qi "read-only file system" error
        done
        if touch /opt/workspace/nvim/lua/guest.lua 2>error; then exit 1; fi
        grep -qi "read-only file system" error
        echo export PERSONAL_PROBE=stale > /root/.zshrc.local'
    vm_network_request "$nonce" | jq -e 'if all(.[]; .denied == null and .grant == "") then true else error(tostring) end'
fi
if [[ ${1-} == --network ]]; then
    # Drive the real picker from a host session on this test's private server.
    request='curl -sS --max-time 10 -o /dev/null -w "%{http_code}" https://example.com/'
    [[ $(guest "$request?secret=hidden") == 403 ]]
    [[ $(vm_network_request "$nonce") != *hidden* ]]
    tmux new-session -ds picker -x 130 -y 32 -c "$fixture" "$PWD/$zl"
    wait_screen picker 'workspace ['
    tmux send-keys -t picker lab
    wait_screen picker 'ctrl-e: edit access configuration'
    tmux send-keys -t picker C-e
    wait_screen picker 'https://example.com'
    wait_screen picker 'Blocked'
    tmux send-keys -t picker Enter
    wait_screen picker 'Allow until VM stops'
    tmux send-keys -t picker Enter
    wait_screen picker 'Allowed (session)'
    [[ $(guest "$request") == 200 ]]
    [[ $(guest "${request/https:/http:}") == 403 ]]
    tmux send-keys -t picker C-r
    wait_screen picker 'http://example.com'
    tmux send-keys -t picker 'https://example.com' Enter
    wait_screen picker 'Revoke for future requests'
    tmux send-keys -t picker Enter
    wait_screen picker 'network >'
    [[ $(guest "$request") == 403 ]]
    tmux kill-session -t picker
    grant https://example.com always
    grant https://example.org
    echo 'Ctrl-E blocked request, grant, retry, refresh and revoke passed.'
fi
if [[ ${1-} == --docker || ${1-} == --pitcher ]]; then grant web; fi
if [[ ${1-} == --docker ]]; then
    # shellcheck disable=SC2016 # Expanded inside the guest.
    guest '
        [[ $(docker info -f "{{.CgroupVersion}}") == 2 ]]
        mkdir www; echo served >www/index.html
        docker compose -p fixture up -d --build web
        curl -fsS --retry 5 --retry-all-errors http://127.0.0.1:8080 | grep -qx served
        [[ $(docker compose -p fixture run --rm --no-deps client) == served ]]
        docker compose -p fixture exec -T web sh -c "echo durable >/data/marker"
        echo changed >www/index.html
        curl -fsS http://127.0.0.1:8080 | grep -qx changed
        bash ca.sh online
    '
    grant web revoke
    guest 'bash ca.sh blocked'
elif [[ ${1-} == --pitcher ]]; then
    guest 'bash test.sh cold'
    curl --noproxy '*' -fsS --max-time 10 http://127.0.0.1:3000/api/trpc/meta.health | grep '"status":"ok"' >/dev/null
    systemctl --user show "zipline-vm-$vmkey" -p MemoryPeak
elif [[ ${1-} == --git ]]; then
    private=$HOME/.local/state/sandbox/vms/$vmkey/fixture/private.git
    git clone -q --bare --no-hardlinks "$fixture/main" "$private"
    tmux send-keys -t lab:3 'nvim --headless file "+1GBrowse" "+normal gg0v4l y" "+sleep 1" +qa' Enter
    disk=$HOME/.local/state/sandbox/vms/$vmkey/root.ext4
    for _ in {1..100}; do [[ -s $disk.opened && -s $disk.copied ]] && break; sleep .1; done
    [[ $(<"$disk.opened") == https://github.com/fixture/private/blob/*/file#L1 ]]
    printf origi | cmp - "$disk.copied" || { tmux capture-pane -pt lab:3 >&2; exit 1; }
    guest '
        git remote get-url origin | grep -Fx https://github.com/fixture/private.git
        head -c 2097152 /dev/urandom >sample.bin
        echo offline >local.txt; git add local.txt sample.bin; git commit -qm offline
        if GIT_TERMINAL_PROMPT=0 git push >/tmp/denied 2>&1; then exit 1; fi
        grep 403 /tmp/denied
    '
    if git -C "$private" show-ref --verify --quiet refs/heads/topic; then exit 1; fi
else
    [[ $(tmux display-message -pt lab:3 '#{E:status-right}') == '#[fg=green]🟢 Sandbox#[default] '* ]]
fi
# shellcheck disable=SC2016 # Expand in the guest, not on the host.
tmux send-keys -t lab:3 '[[ $(git branch --show-current) == topic && ! -e ../../secret && $(stat -f -c %T .) == ext2/ext3 ]] && echo read""y' Enter
wait_screen lab:3 ready
# The shell holds a lock and watches the file. A second pane must contend for
# the same lock and wake the watcher, without writing through to the host.
tmux send-keys -t lab:3 "flock lock node -e 'require(\"fs\").watch(\"file\",()=>{console.log(\"event\"+42);process.exit()}); console.log(\"watch\"+42)'" Enter
wait_screen lab:3 watch42
tmux send-keys -t lab:2 'if ! flock -n lock true; then echo guest >file; fi' Enter
wait_screen lab:3 event42
if [[ -z ${1-} ]]; then
    pane=$(tmux split-window -hdP -F '#{pane_id}' -t lab:3)
    wait_shell "$pane"
    tmux resize-pane -t "$pane" -x 52
    tmux send-keys -t "$pane" 'grep -qx guest file && echo split-""ready' Enter
    wait_screen "$pane" split-ready
    old_token=$(tmux show-options -pqv -t "$pane" @zipline-policy)
    tmux respawn-pane -kt "$pane"
    wait_shell "$pane"
    tmux send-keys -t "$pane" 'grep -qx guest file && echo respawn-""ready' Enter
    wait_screen "$pane" respawn-ready
    [[ -n $old_token && $(tmux show-options -pqv -t "$pane" @zipline-policy) != "$old_token" ]]
    [[ $(tmux display-message -pt "$pane" '#{E:status-right}') == '#[fg=green]🟢 Sandbox#[default] '* ]]
    tmux kill-pane -t "$pane"
    echo 'Default tmux split, resize and respawn stayed inside the workspace VM.'
fi
[[ $(<"$tree/file") == original && ! -e $tree/lock ]]
TMUX="$test_socket,0,0" bin/.local/scripts/zipline vm-export lab >"$fixture/review.tar"
[[ $(tar -xOf "$fixture/review.tar" "${tree#/}/file") == guest ]]
old=$(tmux show-environment -t lab ZIPLINE_VM_ID)
guest 'echo unsaved >untracked; mkdir -p /root/.pi/agent/sessions; echo probe >/root/.pi/agent/sessions/test.jsonl'
if [[ ${1-} == --faults ]]; then
    # Exercise ENOSPC in a bounded guest filesystem, never fill a host disk.
    guest 'mkdir /mnt/tiny; mount -t tmpfs -o size=1M tmpfs /mnt/tiny
        if dd if=/dev/zero of=/mnt/tiny/full bs=1M count=2 2>/tmp/full; then exit 1; fi
        grep -qi "no space left" /tmp/full; umount /mnt/tiny; sync'
    systemctl --user kill --kill-whom=all --signal=KILL "zipline-vm-$vmkey.service"
    systemctl --user reset-failed "zipline-vm-$vmkey.service" 2>/dev/null || :
fi
tmux kill-server
stopped "$vmkey"
disk=$HOME/.local/state/sandbox/vms/$vmkey/root.ext4
[[ -f $disk ]]
# Reject a stale generation before boot. A noninteractive launch must never reset.
cp "$disk.origin.json" "$fixture/origin"
jq '.generation = 0' "$fixture/origin" >"$disk.origin.json"
tmux new-session -ds stale /usr/bin/sleep infinity
if bash -p "$lib/vm.sh" start "$test_socket" stale "$scope" '' </dev/null 2>"$fixture/error"; then exit 1; fi
grep -q 'incompatible workspace VM' "$fixture/error"
grep -q 'interactive confirmation required' "$fixture/error"
[[ -f $disk ]]
cp "$fixture/origin" "$disk.origin.json"
if [[ ${1-} == --profile ]]; then
    { echo 'export PERSONAL_PROBE=updated'; tail -n +1 zsh/.zshrc; } >"$config/zsh/.zshrc"
    printf '\nalias probealias=true\n' >>"$config/personal/.config/personal/alias"
    printf '\nvim.g.profile_probe = 42\n' >>"$config/nvim/.config/nvim/init.lua"
    rm "$config/nvim/.config/nvim/lua/removed.lua"
    ln -s "$fixture/secret" "$config/nvim/.config/nvim/lua/secret.lua"
fi
if [[ ${1-} == --faults ]]; then
    refuse() {
        if bash -p "$lib/vm.sh" start "$test_socket" stale "$scope" '' </dev/null 2>"$fixture/error"; then exit 1; fi
        grep -q "$1" "$fixture/error"
    }
    git -C "$tree" branch -m renamed
    refuse 'identity changed'
    git -C "$tree" branch -m topic
    mv "$disk" "$disk.initializing.saved"
    refuse 'workspace disk missing'
    # A temporary launcher window must survive rollback with the original
    # explanation visible. Enter dismisses only that window, not its caller.
    launch_error() {
        tmux new-window -dt stale:5 -e "ZIPLINE_SANDBOX_FORWARD=${2:-}" "$PWD/$zl" "$tree"
        wait_screen stale:5 'Press Enter to return.' 600
        wait_screen stale:5 "$1"
        [[ $(tmux list-sessions -F '#{session_name}') == stale ]]
        tmux send-keys -t stale:5 Enter
        for _ in {1..40}; do
            [[ $(tmux list-windows -t stale -F '#{window_index}') == 0 ]] && return 0
            sleep .1
        done
        return 1
    }
    launch_error 'workspace disk missing'
    [[ $($zl vm-list) == *"${vmkey:0:12} "*missing* ]]
    truncate -s "$workspace_bytes" "$disk"
    refuse 'invalid VM image'
    rm "$disk"
    # Exercise a real controller failure after the guest has started.
    mv "$disk.initializing.saved" "$disk"
    tmux respawn-pane -k -t stale:0 node -e 'const s=require("node:net").createServer();s.listen(0,"127.0.0.1",()=>require("node:fs").writeFileSync(process.argv[1],String(s.address().port)))' "$fixture/port"
    for _ in {1..50}; do [[ ! -s $fixture/port ]] || break; sleep .05; done
    launch_error 'journalctl --user -u zipline-vm-' "$(<"$fixture/port")"
    stopped "$vmkey"
    echo 'Import and boot failures remained visible until dismissal; no fallback session.'
    # Simulate death between durable metadata publication and image rename.
    mv "$disk" "$disk.initializing"
fi
tmux kill-server
if [[ ${1-} == --recovery || ${1-} == --docker ]]; then
    # Restore a real disk without relying on the host checkout. The isolated
    # tmux server remains alive so we can watch the temporary recovery owner.
    $zl vm-backup "$vmkey"
    backup=$($zl vm-backups | awk -v id="${vmkey:0:12}." 'index($1,id)==1 {print $1}')
    [[ -n $backup ]]
    mv "$tree" "$tree-away"
    tmux new-session -ds spectator /usr/bin/sleep infinity
    TMUX="$test_socket,0,0" $zl vm-recover "$vmkey" >"$fixture/rescue.tar" &
    recovery=$!
    for _ in {1..200}; do
        [[ $(render_workspaces) == *$'\tmaintenance\t'*'zipline-recovery-'* ]] && break
        sleep .05
    done
    [[ $(render_workspaces) == *$'\tmaintenance\t'*'zipline-recovery-'* ]]
    wait "$recovery"
    [[ $(render_workspaces) != *$'\tmaintenance\t'* ]]
    [[ $(tar -xOf "$fixture/rescue.tar" "${tree#/}/untracked") == unsaved ]]
    tmux kill-server
    if $zl vm-restore "$backup" 2>"$fixture/error"; then exit 1; fi
    grep -q 'never replaces' "$fixture/error"
    rm -- "$disk" "$disk.origin.json"
    $zl vm-restore "$backup"
    mv "$tree-away" "$tree"
fi
# Reopening must not check or reimport the host working tree.
touch "$tree/host-only"

ZIPLINE_SANDBOX_FORWARD=''
start
[[ $(tmux show-environment -t lab ZIPLINE_VM_ID) != "$old" ]]
wait_shell lab:3
# shellcheck disable=SC2016
tmux send-keys -t lab:3 '[[ $(cat file) == guest && ! -e host-only ]] && echo per""sisted' Enter
wait_screen lab:3 persisted
if [[ ${1-} == --pi ]]; then
    tmux new-window -dt lab:4 -c "$tree" /usr/bin/bash -p "$lib/sandbox-agent.sh" --session-agent pi --session testvm
    wait_screen lab:4 'first prompt'
    wait_screen lab:4 fixture-reply
    guest 'node -e "const assert=require(\"node:assert\"), s=require(\"/root/.pi/agent/settings.json\"); assert.equal(s.editorPaddingX,2); assert.equal(s.tuiMode,\"regular\")"'
    vm_network_request "$nonce" | jq -e 'all(.[]; .grant == "" and .denied == null)'
    echo 'Pi session resume after VM restart passed.'
fi
if [[ ${1-} == --profile ]]; then
    # shellcheck disable=SC2016 # Expand paths inside the guest.
    guest 'readlink /opt/workspace | cmp - before-refresh
        cmp /opt/workspace/software.digest before-software
        if cmp -s /opt/workspace/defaults/config.digest before-config; then exit 1; fi
        grep -qx passed lsp-ok
        cd /opt/workspace/nvim
        test ! -e lua/removed.lua && test ! -e lua/secret.lua && test ! -e lua/tom/lazy/copilot.lua
        XDG_CONFIG_HOME=/opt/workspace nvim --headless "+lua if vim.g.profile_probe ~= 42 then vim.cmd.cquit() end" +qa'
    # shellcheck disable=SC2016
    tmux send-keys -t lab:3 '[[ $PERSONAL_PROBE == updated && -f /root/.zshrc.local ]] && probealias && echo auto-""updated' Enter
    wait_screen lab:3 auto-updated
    [[ $(tmux capture-pane -pt lab:3) != *'prompt_vcs:'* ]]
    guest 'readlink /opt/workspace >after-refresh'
    # A real picker refreshes the running VM, not just the picker session.
    open_picker() {
        tmux new-session -ds picker -x 150 -y 32 -c "$fixture" "$PWD/$zl"
        wait_screen picker 'workspace ['
    }
    git config --file "$lib/.gitconfig" user.name 'Updated Author'
    git config --file "$lib/.gitconfig" --unset pull.ff
    printf '\nvim.g.profile_probe = 84\n' >>"$config/nvim/.config/nvim/init.lua"
    printf '\nexport LIVE_PROBE=online\n' >>"$config/personal/.config/personal/alias"
    open_picker
    guest 'timeout 8 sh -c "until grep -q LIVE_PROBE /opt/workspace/alias; do sleep .1; done"
        readlink /opt/workspace | cmp - after-refresh
        git config user.name | grep -qx "Updated Author"
        if git config --get pull.ff; then exit 1; fi
        readlink /run/zipline-current >live
        XDG_CONFIG_HOME=/opt/workspace nvim --headless "+lua if vim.g.profile_probe ~= 84 then vim.cmd.cquit() end" +qa
        if touch /opt/workspace/nvim/unexpected 2>error; then exit 1; fi
        grep -qi read-only error'
    tmux kill-session -t picker
    tmux new-window -dt lab:6
    wait_shell lab:6
    # shellcheck disable=SC2016
    tmux send-keys -t lab:6 '[[ $LIVE_PROBE == online ]] && echo live-""updated' Enter
    wait_screen lab:6 live-updated
    # shellcheck disable=SC2016
    tmux send-keys -t lab:3 '[[ -z $LIVE_PROBE ]] && echo still-""running' Enter
    wait_screen lab:3 still-running
    echo 'not valid lua !!!' >"$config/nvim/.config/nvim/lua/incomplete.lua"
    open_picker
    wait_screen picker 'config update failed'
    guest 'readlink /run/zipline-current | cmp - live'
    tmux kill-session -t picker
    rm "$config/nvim/.config/nvim/lua/incomplete.lua"
    # Removing an entire managed file must not resurrect its boot contents.
    mv "$config/personal/.config/personal/alias" "$fixture/removed-alias"
    open_picker
    guest 'timeout 8 sh -c "while test -s /opt/workspace/alias; do sleep .1; done"'
    tmux kill-session -t picker
    mv "$fixture/removed-alias" "$config/personal/.config/personal/alias"
    # Restore boot inputs, then retry. The software install must not change.
    git config --file "$lib/.gitconfig" user.name 'Fixture Author'
    git config --file "$lib/.gitconfig" pull.ff only
    head -n -2 "$config/nvim/.config/nvim/init.lua" >"$fixture/init.lua"
    mv "$fixture/init.lua" "$config/nvim/.config/nvim/init.lua"
    head -n -2 "$config/personal/.config/personal/alias" >"$fixture/alias"
    mv "$fixture/alias" "$config/personal/.config/personal/alias"
    open_picker
    guest 'timeout 8 sh -c "until test -s /opt/workspace/alias; do sleep .1; done"; ! grep -q LIVE_PROBE /opt/workspace/alias'
    [[ -z $(tmux show-options -qv -t lab @zipline-config-warning) ]]
    echo 'Live picker refresh, new shell and editor, read-only copies and failure warning passed.'
    tmux kill-server
    stopped "$vmkey"
    start
    guest 'readlink /opt/workspace | cmp - after-refresh'
    tmux kill-server
    stopped "$vmkey"
    # A half-written host edit must not strand an existing workspace.
    echo 'not valid lua !!!' >"$config/nvim/.config/nvim/lua/incomplete.lua"
    start
    guest 'readlink /opt/workspace | cmp - after-refresh; test ! -e /opt/workspace/nvim/lua/incomplete.lua'
    rm "$config/nvim/.config/nvim/lua/incomplete.lua"
    # Simulate an older workspace without a profile, then reopen normally.
    guest 'unlink /opt/workspace'
    tmux kill-server
    stopped "$vmkey"
    start
    wait_shell lab:3
    guest 'test -f /opt/workspace/version && grep -qx passed lsp-ok
        cmp /opt/workspace/software.digest before-software
        if readlink /opt/workspace | cmp -s - before-refresh; then exit 1; fi
        readlink /opt/workspace >repaired'
    tmux kill-server
    stopped "$vmkey"
    $zl vm-profile "$vmkey"
    start
    guest 'if readlink /opt/workspace | cmp -s - repaired; then exit 1; fi
        grep -qx passed lsp-ok && docker info >/dev/null'
    [[ ! -e $disk.refresh ]]
    vm_network_request "$nonce" | jq -e 'all(.[]; .denied == null and .grant == "")'
    echo 'Read-only profile, host edits, unchanged boot, invalid edit rollback and missing profile repair passed.'
fi
if [[ ${1-} == --network ]]; then
    [[ $(guest "$request") == 200 ]]
    [[ $(guest "${request/example.com/example.org}") == 403 ]]
    grant https://example.com revoke
    [[ $(guest "$request") == 403 ]]
fi
guest 'grep -qx unsaved untracked && grep -qx probe /root/.pi/agent/sessions/test.jsonl'
if [[ ${1-} == --git ]]; then
    guest 'if GIT_TERMINAL_PROMPT=0 git push; then exit 1; fi'
    vm_network_request "$nonce" | jq -e 'any(.[]; .key == "git:fixture/private:topic" and .denied != null)'
    grant git:fixture/private:topic
    # shellcheck disable=SC2016 # Expand ref in the guest.
    guest '
        export GIT_TERMINAL_PROMPT=0
        git push
        for ref in HEAD:refs/heads/main HEAD:refs/heads/other HEAD:refs/tags/tag :refs/heads/topic; do
            if git push --force origin "$ref" > /tmp/denied 2>&1; then exit 1; fi
            grep 403 /tmp/denied
        done
        echo granted >>local.txt; git commit -qam granted
        if git push origin HEAD:refs/heads/topic HEAD:refs/heads/unrelated >/tmp/denied 2>&1; then exit 1; fi
        grep 403 /tmp/denied
    '
    [[ $(git -C "$private" show topic:local.txt) == offline ]]
    [[ $(git -C "$private" cat-file -s topic:sample.bin) == 2097152 ]]
    [[ $(git -C "$private" for-each-ref --format='%(refname)') == $'refs/heads/main\nrefs/heads/topic' ]]
    git clone -qb topic "$private" "$fixture/another"
    echo upstream >"$fixture/another/upstream"
    git -C "$fixture/another" add upstream
    git -C "$fixture/another" -c user.name=Test -c user.email=test@example.invalid commit -qm upstream
    git -C "$fixture/another" push -q
    guest '
        git fetch origin
        if git push; then exit 1; fi
        git pull --no-rebase --no-ff --no-edit
        grep -qx upstream upstream
        git push
    '
    [[ $(git -C "$private" show topic:local.txt) == $'offline\ngranted' ]]
    [[ $(git -C "$private" show topic:upstream) == upstream ]]
    [[ $(git -C "$private" rev-parse main) == "$(git -C "$tree" rev-parse HEAD)" ]]
    [[ ! -e $tree/local.txt && ! -e $tree/upstream ]]
    echo 'Offline commit, live Git grant, push/fetch/pull, divergence and branch policy passed.'
else
    [[ $(tmux display-message -pt lab:3 '#{E:status-right}') == '#[fg=green]🟢 Sandbox#[default] '* ]]
fi
if [[ ${1-} == --docker ]]; then
    # shellcheck disable=SC2016 # Expanded inside the guest.
    guest '
        docker compose -p fixture up --no-build --pull never -d web
        [[ $(docker compose -p fixture exec -T web cat /data/marker) == durable ]]
        [[ $(docker compose -p fixture run --rm --no-deps --pull never client) == changed ]]
        [[ $(curl -s -o /dev/null -w "%{http_code}" http://example.com) == 403 ]]
        if docker compose -p fixture exec -T web wget -T 5 -O- http://example.com >/tmp/request 2>&1; then exit 1; fi
        grep -q 403 /tmp/request
        bash ca.sh blocked
    '
    echo 'Compose build, bridge, DNS, bind mount, guest port, volume and default-deny egress passed.'
elif [[ ${1-} == --pitcher ]]; then
    guest 'bash test.sh reopen'
    echo 'Probable Pitcher integration, hot reload, ingress and offline database restart passed.'
fi
if [[ ${1-} == --faults ]]; then
    # On the last boot of this disposable disk, make Docker fail immediately
    # while the other boot tasks are still running. Never publish readiness.
    guest 'chmod -x /usr/bin/dockerd; sync'
fi
[[ $(<"$tree/file") == original ]]
# Rename and detach preserve ownership. Ctrl-X uses this exact close handler.
sid=$(tmux display-message -pt lab: '#{session_id}')
tmux new-session -ds spectator /usr/bin/sleep infinity
tmux rename-session -t lab renamed
sleep 2
systemctl --user is-active -q "zipline-vm-$vmkey"
[[ $(render_workspaces) == *$'\tvm\t'*$'\trenamed'* ]]
printf 'y\n' | SHELL=/usr/bin/bash TMUX="$test_socket,0,0" script -qec \
    "source bin/.local/scripts/zipline; request_session_close '$sid'" /dev/null
tmux has-session -t spectator
stopped "$vmkey"
[[ $(render_workspaces) != *$'\tvm\t'* ]]
if [[ ${1-} == --faults ]]; then
    sid=$(tmux new-session -ds broken -P -F '#{session_id}' /usr/bin/sleep infinity)
    tmux set-option -t "$sid" @zipline-sandbox "$scope"
    if bash -p "$lib/vm.sh" start "$test_socket" "$sid" "$scope" '' 2>"$fixture/failure"; then exit 1; fi
    grep -q 'VM startup failed' "$fixture/failure"
    stopped "$vmkey"
    if tmux show-environment -t broken ZIPLINE_VM_ID 2>/dev/null; then exit 1; fi
    [[ -s $disk && -s $disk.origin.json ]]
    echo 'Parallel Docker failure did not publish a ready workspace.'
fi
# Kill an owner while the VMM is booting. A replacement with the same name
# must neither adopt it nor be killed when the aborted service exits.
if [[ $# == 0 ]]; then
    sid=$(tmux new-session -ds bootstrap -P -F '#{session_id}' /usr/bin/sleep infinity)
    tmux set-option -t "$sid" @zipline-sandbox "$scope"
    bash -p "$lib/vm.sh" start "$test_socket" "$sid" "$scope" '' >"$fixture/start" 2>&1 &
    launcher=$!
    for _ in {1..100}; do
        group=$(systemctl --user show "zipline-vm-$vmkey" -p ControlGroup --value)
        if [[ -n $group ]] && pid=$(pgrep --cgroup "$group" -x qemu-system-x86); then break; fi
        sleep .05
    done
    [[ ${pid-} =~ ^[0-9]+$ ]]
    tmux kill-session -t "$sid"
    tmux new-session -ds bootstrap /usr/bin/sleep infinity
    if wait "$launcher"; then echo 'unexpected startup success' >&2; exit 1; fi
    stopped "$vmkey"
    # The service can unload a few milliseconds before PID 1 reaps QEMU.
    for _ in {1..40}; do [[ ! -e /proc/$pid ]] && break; sleep .05; done
    [[ ! -e /proc/$pid ]]
    tmux has-session -t bootstrap
fi
echo 'Shared VM, picker ownership, teardown, native events, locks, isolation, export and persistence passed.'
