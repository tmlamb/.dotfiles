#!/usr/bin/bash
set -euo pipefail
source "$(dirname "$0")/../bin/.local/scripts/zipline"
fixture=$(mktemp -d "$HOME/workspace-test.XXXXXXXX")
export ZIPLINE_WORKSPACES="$fixture/work spaces" XDG_CONFIG_HOME=$fixture/config
export ZIPLINE_AGENT=bash ZIPLINE_EDITOR=nvim ZIPLINE_SANDBOX=workspace ZIPLINE_SANDBOX_NETWORK=none ZIPLINE_SANDBOX_FORWARD=''
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset TMUX TMUX_PANE
load_config
tmux() { command tmux -f /dev/null -S "$fixture/server" "$@"; }
connect_tmux_session() { :; }
states=()
sensitive=''
cleanup() {
    tmux kill-server 2>/dev/null || true
    if [[ -n ${listener:-} ]]; then kill "$listener" 2>/dev/null || true; fi
    for state in "${states[@]}"; do rm -rf -- "$state"; done
    rm -rf -- "$fixture"
    if [[ -n ${sensitive:-} ]]; then rm -rf -- "$sensitive"; fi
}
trap cleanup EXIT
remember() {
    local hash path
    hash=$(sha256sum)
    path=$HOME/.local/state/sandbox/projects/${hash%% *}
    [[ ! -e $path ]]
    states+=("$path")
}
wait_for() {
    local target=$1 file=$2
    for _ in {1..120}; do [[ ! -f $file ]] || return 0; sleep .05; done
    printf 'Timeout waiting for %s from %s\n' "$file" "$target" >&2
    tmux capture-pane -pt "$target" >&2 || true
    return 1
}
probe_shell() {
    local pane=$1 root=$2 marker=$3
    tmux send-keys -t "$pane" "[[ ! -S /run/agent/yank.sock ]] && bash probe && touch $marker" Enter
    wait_for "$pane" "$root/$marker"
}
probe_editor() {
    local pane=$1 root=$2 marker=$3
    # Wait for plugin initialization before injecting interactive keystrokes.
    for _ in {1..100}; do
        [[ $(tmux capture-pane -pt "$pane") != *'0,0-1'* ]] || break
        sleep .05
    done
    tmux send-keys -t "$pane" Escape ":lua if vim.env.ZIPLINE_TMUX_STATUS == '1' and not vim.o.statusline:find('Restricted',1,true) then vim.fn.system({'bash','probe'}) if vim.v.shell_error==0 then vim.fn.writefile({'ok'},'$marker') end end" Enter
    wait_for "$pane" "$root/$marker"
}
ctx=$WORKSPACES/pair
a=$WORKSPACES/first/topic
b=$WORKSPACES/second/topic
remember < <(printf %s "$a")
remember < <(printf 'context\0%s\0%s\0%s\0' "$ctx" "$a" "$b")
mkdir -p "$ctx"
touch "$fixture/secret"
python3 -u -c 'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(); print(s.getsockname()[1]); time.sleep(60)' >"$fixture/port" &
listener=$!
for _ in {1..80}; do [[ ! -s $fixture/port ]] || break; sleep .05; done
port=$(<"$fixture/port")
[[ $port =~ ^[0-9]+$ ]]
for tree in "$a" "$b"; do
    root=${tree%/*}
    git init -q --bare "$root/.bare"
    git -C "$root/.bare" worktree add -q --orphan -b topic "$tree"
    ln -s "$fixture/secret" "$tree/canary"
    # The child shell, not the host, must expand these canaries.
    # shellcheck disable=SC2016
    printf '%s\n' 'set -eu' '[[ $ZIPLINE_SANDBOX == workspace && $ZIPLINE_SANDBOX_NETWORK == none ]]' \
        '[[ ! -e canary && ! -e /var/lib/pi-agent && ! -e /opt/pi && ! -e /opt/pi-profile ]]' \
        '[[ ! -e /run/agent/pi-broker.sock && ! -e /run/agent/zipline-unread && ! -v TMUX ]]' \
        '[[ ! -w .git && ! -e ../.bare/config && ! -e ~/agent-state ]]' \
        '[[ ! -v WAYLAND_DISPLAY && ! -v DISPLAY && ! -e /opt/workspace/env && ! -e ~/.zsh_profile ]]' \
        '[[ ! -w /opt/workspace/nvim/lua && ! -w /opt/workspace/mason && ! -w /opt/workspace/zshrc ]]' \
        '[[ ! -e /opt/workspace/lazy/lazy.nvim/.git/config && ! -e /opt/workspace/omz/.git ]]' \
        '[[ $npm_config_cache == /var/cache/agent/npm ]]' \
        "if (: >/dev/tcp/127.0.0.1/$port) 2>/dev/null; then exit 1; fi" >"$tree/probe"
done
tmux new-session -ds bootstrap -c "$fixture" /usr/bin/sleep 90
tmux source-file "$lib/../../../../tmux/.tmux.conf"
# Drive the real binding through a client attached only to this private server.
# Use an empty host Zsh profile and synthetic Git identity, never personal config.
mkdir "$fixture/zdot"
touch "$fixture/zdot/.zshrc"
tmux set-environment -g ZDOTDIR "$fixture/zdot"
reject_host_git() {
    local session=$1 dir=$2 marker=$fixture/refused-$3
    # Capture refusal from the real session environment without attaching a client.
    # shellcheck disable=SC2016
    tmux new-window -d -t "$session" -c "$dir" /usr/bin/bash -c \
        '/usr/bin/bash -p "$1" --session-host-git || touch "$2"' test "$lib/sandbox-agent.sh" "$marker"
    wait_for "$session:" "$marker"
}
host_git() {
    local origin=$1 tree=$2 session=${1%:*} client target
    tmux select-window -t "$origin"
    client=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX -u TMUX_PANE \
        TERM=screen-256color /usr/bin/tmux -S "$fixture/server" attach-session -t "$session")
    for _ in {1..100}; do
        [[ $(tmux display-message -pt "$origin" '#{session_attached}') == 0 ]] || break
        sleep .05
    done
    tmux send-keys -t "$client" C-b g
    for _ in {1..100}; do
        target=$(tmux display-message -pt "$session:" '#{pane_id}')
        [[ $(tmux display-message -pt "$target" '#{pane_current_command}') != zsh ]] || break
        sleep .05
    done
    [[ $(tmux display-message -pt "$target" '#{pane_current_command}') == zsh ]]
    [[ $(tmux display-message -pt "$target" '#{pane_current_path}') == "$tree" ]]
    [[ $(tmux display-message -pt "$target" '#{E:status-right}') == *'🔴 Host'* ]]
    [[ $(tmux capture-pane -pt "$target") != *'HOST Git: unsandboxed shell'* ]]
    tmux send-keys -t "$target" 'git add probe && git -c user.name=Test -c user.email=test@example.invalid commit -qm fixture && touch committed' Enter
    wait_for "$target" "$tree/committed"
    tmux send-keys -t "$target" exit Enter
    tmux detach-client -s "$session"
    tmux send-keys -t "$origin" 'git show HEAD:probe >/dev/null && ! git add canary 2>/dev/null && touch observed' Enter
    wait_for "$origin" "$tree/observed"
}
# A plain directory grants neither its parent nor a symlink target. All three
# panes use the pinned directory policy without requiring a Git checkout.
plain=$fixture/.agents
for network in none host; do
    remember < <(printf 'directory\0%s\0%s\0%s\0%s' "$plain" read-write on "$network")
done
mkdir "$plain"
ln -s "$fixture/secret" "$plain/canary"
cp "$a/probe" "$plain/probe"
# This fixture is outside the development roots. Exercise the explicit grant;
# the real confirmation prompt is tested separately below.
open_test_directory() (
    confirm_directory_policy() { jq -e '.class == "unknown" and .approval' <<<"$2" >/dev/null; }
    open_tmux_session "$plain" directory read-write on
)
# Roll back only the newly created placeholder on a synchronous setup error.
if (setup_workspace_windows() { die 'simulated setup failure'; }; open_test_directory); then exit 1; fi
if tmux has-session -t '=_agents' 2>/dev/null; then exit 1; fi
tmux has-session -t '=bootstrap'
open_test_directory
scope=$(tmux show-options -qv -t _agents @zipline-sandbox)
jq -e --arg path "$plain" '.kind == "directory" and .selected == $path and .worktrees == [] and .network == "none"' <<<"$scope" >/dev/null
# Pane commands must not carry a second copy of the policy. Respawning a
# startup pane goes through the same session lookup as a split or new window.
for index in 1 2 3; do
    start=$(tmux display-message -pt "_agents:$index" '#{pane_start_command}')
    [[ $start == *--session-* && $start != *workspaces* && $start != *"$plain"* ]]
done
probe_shell _agents:3 "$plain" from-shell
reject_host_git _agents "$plain" directory
[[ $(tmux capture-pane -pt _agents:3 -S -) != *'sandbox: read-write directory'* ]]
badge=$(tmux display-message -pt _agents:3 '#{E:status-right}')
[[ $badge == *'🔒 Restricted'* && $badge != *' · RO'* && $badge != *' · No agent'* ]]
probe_editor _agents:1 "$plain" from-editor
# shellcheck disable=SC2016
tmux send-keys -t _agents:2 '[[ $HOME == /home/agent && ! -e ../secret && ! -e canary ]] && touch from-agent' Enter
wait_for _agents:2 "$plain/from-agent"
mkdir -p "$fixture/other/.agents"
if (handle_selected_dir "$fixture/other/.agents"); then exit 1; fi
if (open_tmux_session "$plain" directory read-only off); then exit 1; fi
[[ $(tmux show-options -qv -t _agents @zipline-sandbox) == "$scope" ]]
tmux kill-session -t _agents
# No dependency on this workstation's base-index 1 setting.
tmux set-option -g base-index 0
ZIPLINE_SANDBOX_NETWORK=host open_test_directory
tmux send-keys -t _agents:2 "[[ \$ZIPLINE_SANDBOX_NETWORK == host && ! -e ../secret ]] && ! bash -c ': >/dev/tcp/127.0.0.1/$port' && touch networked" Enter
wait_for _agents:2 "$plain/networked"
# Session option drift must block the default shell before any launch.
tmux set-option -t _agents @zipline-sandbox "$scope"
# Capture the default command's error in the fixture, not the dying PTY.
entry=$(tmux show-options -qv -t _agents default-command)
tmux new-window -d -t _agents -c "$plain" "$entry 2>scope-error"
for _ in {1..60}; do
    [[ ! -s $plain/scope-error ]] || break
    sleep .05
done
grep -q 'sandbox scope changed' "$plain/scope-error"
tmux set-option -wt _agents:2 remain-on-exit failed
tmux respawn-pane -kt _agents:2
for _ in {1..60}; do
    [[ $(tmux display-message -pt _agents:2 '#{pane_dead}') != 1 ]] || break
    sleep .05
done
[[ $(tmux display-message -pt _agents:2 '#{pane_dead_status}') == 1 ]]
tmux kill-session -t _agents
tmux set-option -g base-index 1
mv "$plain" "$fixture/original"
ln -s "$fixture/original" "$plain"
if /usr/bin/bash -p "$lib/sandbox-agent.sh" --agent "$scope" true; then exit 1; fi
open_tmux_session "$a"
tmux send-keys -t first-topic:2 'touch ~/agent-state' Enter
wait_for first-topic:2 "${states[0]}/home/agent-state"
probe_shell first-topic:3 "$a" from-shell
host_git first-topic:3 "$a"
[[ $(tmux display-message -pt first-topic:3 '#{pane_current_command}') == bwrap ]]
probe_editor first-topic:1 "$a" from-editor
[[ $(tmux display-message -pt first-topic:1 '#{E:status-right}') == *'🔒 Restricted'* ]]
[[ $(tmux capture-pane -pt first-topic:3 -S -) != *'sandbox: writable checkout'* ]]
[[ $(tmux capture-pane -pt first-topic:3 -S -) != *'🔒 Restricted'* ]]
# Networked tools cannot reach host loopback and get the same filesystem,
# credential and socket restrictions. Only contact our test-owned listener.
# shellcheck disable=SC2016
"$lib/../../scripts/sandbox" --workspace --repo "$a" --network host bash -ec '
    [[ $ZIPLINE_SANDBOX_NETWORK == host && $HOME == /home/agent ]]
    [[ ! -e canary && ! -e "$1" && ! -w .git && ! -e ../.bare/config ]]
    [[ ! -v TMUX && ! -v SSH_AUTH_SOCK && ! -v WAYLAND_DISPLAY ]]
    [[ ! -e /run/agent/pi-broker.sock && ! -e /var/lib/pi-agent && ! -e /var/run/docker.sock ]]
    if (: >"/dev/tcp/127.0.0.1/$2") 2>/dev/null; then exit 1; fi
' test "$b" "$port"
# A direct, networked invocation in a host pane must not inherit the session's
# Restricted badge. Use only a fixed sleep command, never project code.
host_pane=$(tmux new-window -dP -F '#{pane_id}' -t first-topic -c "$a" /usr/bin/bash --norc)
[[ $(tmux display-message -pt "$host_pane" '#{E:status-right}') == *'🔴 Host'* ]]
tmux send-keys -t "$host_pane" "'$lib/../../scripts/sandbox' --network host /usr/bin/sleep 10" Enter
for _ in {1..80}; do
    [[ $(tmux display-message -pt "$host_pane" '#{E:status-right}') != *'🌐 Networked'* ]] || break
    sleep .05
done
[[ $(tmux display-message -pt "$host_pane" '#{E:status-right}') == *'🌐 Networked'* ]]
[[ $(tmux capture-pane -pt "$host_pane") == *'sandbox: network internet'* ]]
# A pane respawn can retain old options. Even with bwrap in the foreground,
# neither a malformed token nor one belonging to a previous PID is trusted.
registration=$(tmux show-options -pqv -t "$host_pane" @zipline-policy)
pane_pid=$(tmux display-message -pt "$host_pane" '#{pane_pid}')
[[ $registration == "host:$pane_pid:"* ]]
for stale in "none:$pane_pid:broken" "none:0:${registration##*:}" "host:0:${registration##*:}" "${registration}:invalid"; do
    tmux set-option -pt "$host_pane" @zipline-policy "$stale"
    [[ $(tmux display-message -pt "$host_pane" '#{E:status-right}') == *'🔴 Host'* ]]
done
# Reloading the status format must preserve the mode of older Docker panes.
tmux set-option -pt "$host_pane" @zipline-policy "${registration}:docker"
badge=$(tmux display-message -pt "$host_pane" '#{E:status-right}')
[[ $badge == *'🌐 Networked'* && $badge != *' · Docker'* ]]
tmux set-option -pt "$host_pane" @zipline-policy "${registration}:ro"
badge=$(tmux display-message -pt "$host_pane" '#{E:status-right}')
[[ $badge == *'🌐 Networked · RO'* && $badge != *'No agent'* ]]
tmux set-option -pt "$host_pane" @zipline-policy "${registration}:no-agent"
[[ $(tmux display-message -pt "$host_pane" '#{E:status-right}') == *'🌐 Networked · No agent'* ]]
tmux set-option -pt "$host_pane" @zipline-policy "$registration"
[[ $(tmux display-message -pt "$host_pane" '#{E:status-right}') == *'🌐 Networked'* ]]
tmux send-keys -t "$host_pane" C-c
for _ in {1..80}; do
    [[ -n $(tmux show-options -pqv -t "$host_pane" @zipline-policy) ]] || break
    sleep .05
done
[[ -z $(tmux show-options -pqv -t "$host_pane" @zipline-policy) ]]
[[ $(tmux display-message -pt "$host_pane" '#{E:status-right}') == *'🔴 Host'* ]]
tmux kill-pane -t "$host_pane"
# shellcheck disable=SC2016
tmux send-keys -t first-topic:3 '[[ ! -e /run/agent/yank.sock && $HISTFILE == $HOME/.zsh_history && $ZSH == /opt/workspace/omz && $aliases[vim] == nvim ]] && (( $+functions[p10k] && $+functions[_zsh_autosuggest_start] && $+functions[fzf-file-widget] )) && touch shell-profile' Enter
wait_for first-topic:3 "$a/shell-profile"
tmux send-keys -t first-topic:1 Escape ":lua if vim.g.colors_name == 'rose-pine' and vim.fn.maparg(' y','n') ~= '' and vim.fn.exepath('gopls'):find('/opt/workspace/mason/',1,true) and require('telescope') and require('harpoon') then vim.fn.writefile({'ok'},'editor-profile') end" Enter
wait_for first-topic:1 "$a/editor-profile"
# Exercise the real fzf bindings with no host or networked workload. Stop at
# directory dispatch and inspect the policy passed to the next picker.
# The name must survive fzf transforms as data, not expanded shell syntax.
# shellcheck disable=SC2016
literal='picker-literal $(printf expanded); $HOME'
mkdir -p "$fixture/config/zipline" "$fixture/roots/$literal" \
    "$fixture/roots/"$'bad\nextra-row' "$fixture/roots/"$'bad\tfield' "$fixture/roots/"$'bad\e[31m'
rows=$(ZIPLINE_ROOTS=("$fixture/roots"); list_workspaces)
[[ $rows == *"$literal"* && $rows != *bad* && $rows != *extra-row* ]]
# shellcheck disable=SC2016
printf '%s\n' 'ZIPLINE_ROOTS=("$XDG_CONFIG_HOME/../roots")' 'ZIPLINE_SANDBOX=false' \
    'handle_selected_dir() { echo "$ZIPLINE_SANDBOX:$ZIPLINE_SANDBOX_NETWORK:${1##*/}" >"$XDG_CONFIG_HOME/picked"; }' \
    >"$fixture/config/zipline/config"
tabs=()
for expected in '🔒 Restricted workspace:none' '🌐 Networked workspace:host' '🔴 Host false:none' '🔒 Restricted workspace:none'; do
    label=${expected% *}
    picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
    for _ in {1..60}; do
        [[ $(tmux capture-pane -pt "$picker") == *'workspace ['* ]] && break
        sleep .05
    done
    tmux send-keys -t "$picker" picker-literal
    for _ in {1..60}; do
        [[ $(tmux capture-pane -pt "$picker") == *'Tab: new session mode'*'Restricted · Sandbox'* ]] && break
        sleep .05
    done
    ((${#tabs[@]} == 0)) || tmux send-keys -t "$picker" "${tabs[@]}"
    for _ in {1..60}; do
        screen=$(tmux capture-pane -pt "$picker")
        [[ $screen == *"$label · "* && $screen == *']> picker-literal'* ]] && break
        sleep .05
    done
    [[ $screen == *"$label · "* && $screen == *']> picker-literal'* ]]
    tmux send-keys -t "$picker" Enter
    wait_for "$picker" "$fixture/config/picked"
    [[ $(<"$fixture/config/picked") == "${expected##* }:$literal" ]]
    rm "$fixture/config/picked"
    tabs+=(Tab)
done
mkdir "$fixture/roots/picker-target"
# With Restricted still selected, Enter on an existing Host session should
# switch the actual client, not reject the existing session as a new launch.
# A mktemp-style dot in the session name must not select a pane instead.
dotted=zipline-lab.ABC12345-blue
tmux new-session -ds "$dotted" -c "$fixture" /usr/bin/sleep 90
mkfifo "$fixture/client-input"
exec 7<>"$fixture/client-input"
# The child shell reads TEST_SOCKET; do not interpolate a path into shell code.
# shellcheck disable=SC2016
TEST_SOCKET="$fixture/server" TERM=xterm-256color script -qec 'exec tmux -S "$TEST_SOCKET" attach -t first-topic' /dev/null <&7 >/dev/null &
client=$!
for _ in {1..60}; do
    [[ $(tmux list-clients -F '#{session_name}') == first-topic ]] && break
    sleep .05
done
picker=$(tmux new-window -P -F '#{pane_id}' -t first-topic /usr/bin/env FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
for _ in {1..60}; do
    screen=$(tmux capture-pane -pt "$picker")
    [[ $screen == *'workspace ['* ]] && break
    sleep .05
done
for target in first-topic "$dotted"; do
    tmux send-keys -t "$picker" C-u "$target"
    label='🔒 Restricted'
    [[ $target != "$dotted" ]] || label='🔴 Host'
    for _ in {1..60}; do
        screen=$(tmux capture-pane -pt "$picker")
        [[ $screen == *"]> $target"* && $screen == *"$label"* ]] && break
        sleep .05
    done
    [[ $screen == *"]> $target"* && $screen == *"$label"* ]]
    [[ $screen != *'Tab: new session mode'* && $screen != *"$target $label"* ]]
done
# Declining Ctrl-X must preserve both the session and picker selection.
tmux set-option -t "=$dotted:" @zipline-docker test-lease
tmux send-keys -t "$picker" C-x
for _ in {1..60}; do
    screen=$(tmux capture-pane -pt "$picker")
    [[ $screen == *'Temporary Docker data'* ]] && break
    sleep .05
done
[[ $screen == *'Temporary Docker data'* ]]
tmux send-keys -t "$picker" n Enter
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *"]> $dotted"* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" Enter
for _ in {1..60}; do
    [[ $(tmux list-clients -F '#{session_name}') == "$dotted" ]] && break
    sleep .05
done
[[ $(tmux list-clients -F '#{session_name}') == "$dotted" ]]
tmux detach-client -s "=$dotted:"
wait "$client"
exec 7>&-
# Ctrl-O selects read-only, agent-free access without changing the next launch.
remember < <(printf 'directory\0%s\0%s\0%s\0%s' "$fixture/roots/picker-target" read-only off none)
# shellcheck disable=SC2016
printf '%s\n' 'ZIPLINE_ROOTS=("$XDG_CONFIG_HOME/../roots")' 'connect_tmux_session() { :; }' >"$fixture/config/zipline/config"
picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *'workspace ['* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" picker-target
# fzf updates the selected row asynchronously after receiving the query.
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *'workspace [1/'* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" C-o
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *'directory permissions>'* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" Enter
for _ in {1..100}; do
    [[ $(tmux list-windows -t picker-target -F '#{window_index}' 2>/dev/null) == $'1\n2' ]] && break
    sleep .05
done
policy_scope=$(tmux show-options -qv -t picker-target @zipline-sandbox)
jq -e '.policy.access == "read-only" and .policy.agent == "off"' <<<"$policy_scope" >/dev/null
[[ $(tmux list-windows -t picker-target -F '#{window_index}') == $'1\n2' ]]
for _ in {1..100}; do
    [[ $(tmux display-message -pt picker-target:2 '#{pane_title}') != zipline-zsh ]] || break
    sleep .05
done
[[ $(tmux display-message -pt picker-target:2 '#{E:status-right}') == *'🔒 Restricted · RO · No agent'* ]]
[[ $(tmux capture-pane -pt picker-target:2 -S -) != *'sandbox: read-only directory'* ]]
if /usr/bin/bash -p "$lib/sandbox-agent.sh" --agent "$policy_scope" true 2>"$fixture/error"; then exit 1; fi
grep -Fq 'agent disabled' "$fixture/error"
tmux kill-session -t picker-target
"$lib/../../scripts/sandbox" --workspace --directory "$fixture/roots/picker-target" --access read-only --agent off true 2>"$fixture/direct"
grep -Fq "sandbox: read-only directory $fixture/roots/picker-target | agent off" "$fixture/direct"
# Exercise both answers on a throwaway hidden home directory, never real keys.
sensitive=$(mktemp -d "$HOME/.zipline-policy.XXXXXXXX")
name=$(session_name_for_dir "$sensitive")
remember < <(printf 'directory\0%s\0%s\0%s\0%s' "$sensitive" read-only off host)
for answer in n y; do
    picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env ZIPLINE_SANDBOX_NETWORK=host "$lib/../../scripts/zipline" "$sensitive")
    for _ in {1..80}; do
        screen=$(tmux capture-pane -pt "$picker")
        [[ $screen == *'[y/N]'* ]] && break
        sleep .05
    done
    [[ $screen == *'read-only, agent off, network internet'* && $screen == *'[y/N]'* ]]
    if tmux has-session -t "=$name" 2>/dev/null; then exit 1; fi
    tmux send-keys -t "$picker" "$answer" Enter
    for _ in {1..100}; do
        tmux capture-pane -pt "$picker" &>/dev/null || break
        sleep .05
    done
done
[[ $(tmux list-windows -t "$name" -F '#{window_index}') == $'1\n2' ]]
# shellcheck disable=SC2016
tmux send-keys -t "$name:2" '[[ ! -w . && ! -e /opt/pi && $ZIPLINE_SANDBOX_NETWORK == host ]] && touch ~/verified' Enter
wait_for "$name:2" "${states[-1]}/workspace/home/verified"
[[ $(tmux display-message -pt "$name:2" '#{E:status-right}') == *'🌐 Networked · RO · No agent'* ]]
[[ $(tmux capture-pane -pt "$name:2" -S -) != *'sandbox: read-only directory'* ]]
tmux kill-session -t "$name"
rm "$fixture/config/zipline/config"
# A rejected directory launch must stay visible in the temporary tmux window.
conflict=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env ZIPLINE_SANDBOX_NETWORK=host "$lib/../../scripts/zipline" "$a")
for _ in {1..60}; do
    screen=$(tmux capture-pane -pt "$conflict")
    [[ $screen == *'Press Enter to return.'* ]] && break
    sleep .05
done
[[ $screen == *'session mode conflict for first-topic'* && $screen == *'Requested: Networked'* ]]
[[ $screen == *'Running:   Restricted'* && $screen == *'Press Enter to return.'* ]]
tmux send-keys -t "$conflict" Enter
check_session_mode first-topic
# A directory rejection explains how to narrow the grant before any session
# exists, and remains visible in the temporary window until dismissed.
mkdir -p "$fixture/too-wide/project/.git"
rejected=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env "$lib/../../scripts/zipline" "$fixture/too-wide")
for _ in {1..60}; do
    screen=$(tmux capture-pane -pt "$rejected")
    [[ $screen == *'Press Enter to return.'* ]] && break
    sleep .05
done
[[ $screen == *'nested repository'* && $screen == *'Press Enter to return.'* ]]
if tmux has-session -t '=too-wide' 2>/dev/null; then exit 1; fi
tmux send-keys -t "$rejected" Enter
# Standard tmux creation and restart must never land in a host shell.
extra=$(tmux new-window -dP -F '#{pane_id}' -t first-topic -c "$a")
probe_shell "$extra" "$a" from-window
wait_for_name() {
    local pane=$1 name=$2
    for _ in {1..60}; do
        [[ $(tmux display-message -pt "$pane" '#{window_name}') != "$name" ]] || return 0
        sleep .05
    done
    tmux display-message -pt "$pane" '#W #{pane_title} #{pane_current_command}' >&2
    return 1
}
wait_for_name first-topic:3 zsh
wait_for_name "$extra" zsh
# Exercise actual interactive history across a clean shell exit, not just
# the HISTFILE setting. Keep the marker out of the history search itself.
history_marker="zipline-history-$RANDOM-$RANDOM"
tmux send-keys -t "$extra" "echo $history_marker" Enter exit Enter
for _ in {1..80}; do
    [[ -n $(tmux display-message -pt "$extra" '#{pane_id}' 2>/dev/null) ]] || break
    sleep .05
done
[[ -z $(tmux display-message -pt "$extra" '#{pane_id}' 2>/dev/null) ]]
extra=$(tmux new-window -dP -F '#{pane_id}' -t first-topic -c "$a")
tmux send-keys -t "$extra" 'fc -ln 1 > history.single && touch history.ready' Enter
wait_for "$extra" "$a/history.ready"
grep -Fq "$history_marker" "$a/history.single"
for shell_pane in first-topic:3 "$extra"; do
    tmux send-keys -t "$shell_pane" C-d
    tmux send-keys -t "$shell_pane" '[[ -o ignoreeof ]] && touch protected-eof' Enter
    wait_for "$shell_pane" "$a/protected-eof"
    rm "$a/protected-eof"
done
tmux send-keys -t "$extra" '/usr/bin/sleep 15' Enter
wait_for_name "$extra" sleep
tmux send-keys -t "$extra" C-c
wait_for_name "$extra" zsh
wait_for_name first-topic:1 nvim
quit_editor() {
    local pane=$1 tree=$2 marker=$3
    tmux send-keys -t "$pane" Escape ':cd /tmp' Enter ':q' Enter
    for _ in {1..100}; do
        [[ $(tmux display-message -pt "$pane" '#{pane_title}') != zipline-zsh ]] || break
        sleep .05
    done
    [[ $(tmux display-message -pt "$pane" '#{E:status-right}') == *'🔒 Restricted'* ]]
    tmux send-keys -t "$pane" C-d
    tmux send-keys -t "$pane" "[[ -o ignoreeof && ! -v WAYLAND_DISPLAY && ! -v DOCKER_HOST && ! -e /run/agent/docker.sock ]] && bash probe && touch $marker" Enter
    wait_for "$pane" "$tree/$marker"
}
quit_editor first-topic:1 "$a" after-quit
wait_for_name first-topic:1 zsh
tmux send-keys -t first-topic:1 'nvim .' Enter
probe_editor first-topic:1 "$a" reopened
quit_editor first-topic:1 "$a" after-reopen
split=$(tmux split-window -dP -F '#{pane_id}' -t "$extra" -c "$a")
probe_shell "$split" "$a" from-split
tmux respawn-pane -k -t "$split"
probe_shell "$split" "$a" from-restart
tmux send-keys -t first-topic:3 'touch /var/cache/agent/npm-marker' Enter
wait_for first-topic:3 "${states[0]}/workspace/cache/npm-marker"
# A local dependency exercises an actual npm install lifecycle without a registry.
mkdir "$a/dep"
printf '%s\n' '{"dependencies":{"probe":"file:dep"}}' >"$a/package.json"
printf '%s\n' '{"name":"probe","version":"1.0.0","scripts":{"postinstall":"cd ../.. && bash probe && touch installed"}}' >"$a/dep/package.json"
tmux send-keys -t first-topic:3 'npm install --offline --install-links --no-audit --no-fund' Enter
wait_for first-topic:3 "$a/installed"

jq -n --arg a "$a" --arg b "$b" '{version:1,type:"context",name:"pair",branch:"topic",repos:([$a,$b]|map({repo_root:sub("/topic$";""),worktree_dir:.}))}' >"$ctx/.zipline.json"
touch "$ctx/AGENTS.md"
# The same worktree now belongs to a broader context. Existing panes are
# untouched but selecting the worktree must not silently reuse the old scope.
if (open_tmux_session "$a"); then exit 1; fi
open_tmux_session "$ctx"
reject_host_git pair "$ctx" context-root
probe_editor pair:2 "$a" context-first
probe_editor pair:3 "$b" context-second
if reason=$(session_editors_clean pair); then exit 1; fi
[[ $reason == *'close sandboxed Neovim first'* ]]
quit_editor pair:2 "$a" first-quit
quit_editor pair:3 "$b" second-quit
wait_for_name pair:2 first
wait_for_name pair:3 second
host_git pair:3 "$b"
tmux send-keys -t pair:4 '[[ ! -w AGENTS.md && ! -e /var/cache/agent/npm-marker ]] && touch ../first/topic/both ../second/topic/both' Enter
wait_for pair:4 "$a/both"
[[ -f $b/both ]]
# Same checkout, different grants: the context must not inherit its history.
tmux send-keys -t pair:4 'fc -ln 1 > ../first/topic/history.context && touch ../first/topic/context.ready' Enter
wait_for pair:4 "$a/context.ready"
[[ -s $a/history.context ]]
if grep -Fq "$history_marker" "$a/history.context"; then exit 1; fi
for legacy in agent true; do
    if (ZIPLINE_SANDBOX=$legacy; load_config) 2>"$fixture/error"; then exit 1; fi
    grep -Fq 'set ZIPLINE_SANDBOX=workspace' "$fixture/error"
done
if (ZIPLINE_EDITOR='nvim; false'; load_config); then exit 1; fi
if (ZIPLINE_SANDBOX_FORWARD='abc'; load_config); then exit 1; fi
if (open_tmux_session "$fixture"); then exit 1; fi
# A renamed session still owns all members, not just the current pane paths.
tmux kill-window -t pair:3
pair_id=$(context_session_id "$ctx")
tmux rename-session -t pair renamed-pair
[[ $(context_session_id "$ctx") == "$pair_id" ]]
worktree_in_use "$b"
tmux rename-session -t renamed-pair pair
tmux new-session -ds second-topic -c "$b" /usr/bin/sleep 90
if (open_tmux_session "$b"); then exit 1; fi
# Membership changes must block new panes rather than widen the original grant.
jq '.repos |= .[0:1]' "$ctx/.zipline.json" >"$fixture/reduced"
mv "$fixture/reduced" "$ctx/.zipline.json"
reject_host_git "$pair_id" "$a" stale
if "${lib}/../../scripts/sandbox" --workspace --broker --repo "$a" pi; then exit 1; fi
if /usr/bin/bash -p "$lib/sandbox-agent.sh" --shell "$(tmux show-options -qv -t pair @zipline-sandbox)"; then exit 1; fi
printf 'Workspace sandbox checks passed.\n'
