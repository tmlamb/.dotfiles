#!/usr/bin/bash
set -euo pipefail
source "$(dirname "$0")/../bin/.local/scripts/zipline"
fixture=$(mktemp -d "$HOME/workspace-test.XXXXXXXX")
export ZIPLINE_WORKSPACES="$fixture/work spaces" XDG_CONFIG_HOME=$fixture/config
export ZIPLINE_AGENT=bash ZIPLINE_EDITOR=nvim ZIPLINE_SANDBOX=workspace ZIPLINE_SANDBOX_FORWARD=''
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset TMUX TMUX_PANE
load_config
tmux() { command tmux -f /dev/null -S "$fixture/server" "$@"; }
trap 'tmux kill-server 2>/dev/null || :; rm -rf -- "$fixture"' EXIT
tmux new-session -ds bootstrap -x 132 -y 32 /usr/bin/sleep 120
tmux set-option -g default-shell /usr/bin/bash
wait_for() {
    local target=$1 file=$2
    for _ in {1..120}; do [[ ! -f $file ]] || return 0; sleep .05; done
    printf 'Timeout waiting for %s from %s\n' "$file" "$target" >&2
    tmux capture-pane -pt "$target" >&2 || true
    return 1
}
# Exercise the real fzf bindings with no workload. Stop at
# session launch and inspect the policy after the last picker.
# The name must survive fzf transforms as data, not expanded shell syntax.
# shellcheck disable=SC2016
literal='picker-literal $(printf expanded); $HOME'
mkdir -p "$fixture/config/zipline" "$fixture/roots/$literal" \
    "$fixture/roots/"$'bad\nextra-row' "$fixture/roots/"$'bad\tfield' "$fixture/roots/"$'bad\e[31m'
# A private sibling under HOME must not discard all directory rows. Also
# exercise the same directory as an unreadable configured root.
private="$fixture/roots/private"
mkdir -m 000 "$private"
rows=$(ZIPLINE_ROOTS=("$fixture/roots" "$private"); list_workspaces)
if [[ ! -x $private ]]; then [[ $rows != *"$private"* ]]; fi
chmod 700 "$private"
(
    vm_refresh_profiles() { :; }
    zipline_query() { return 1; }
    fzf() { touch "$fixture/fzf-called"; }
    if pick_workspace; then exit 1; fi
    [[ ! -e $fixture/fzf-called ]]
)
[[ $rows == *"$literal"* && $rows != *bad* && $rows != *extra-row* ]]
# shellcheck disable=SC2016
printf '%s\n' 'ZIPLINE_ROOTS=("$XDG_CONFIG_HOME/../roots")' 'ZIPLINE_SANDBOX=false' \
    'open_tmux_session() { echo "$ZIPLINE_SANDBOX:${1##*/}" >"$XDG_CONFIG_HOME/picked"; }' \
    >"$fixture/config/zipline/config"
(
    ZIPLINE_SNAPSHOT=$fixture/order
    printf 'sandbox\n' >"$ZIPLINE_SNAPSHOT.mode"
    sandbox_footer=$'Shift-Tab: toggle sandbox isolation  |  \033[1;32m🟢 Sandbox\033[0m'
    [[ $(workspace_footer dir) == "$sandbox_footer" ]]
    [[ $(workspace_footer dir cycle) == $'Shift-Tab: toggle sandbox isolation  |  \033[1;31m🔴 Host\033[0m' ]]
    [[ $(workspace_footer dir cycle) == $'Shift-Tab: toggle sandbox isolation  |  \033[1;36m🔵 Lab\033[0m' ]]
    [[ $(workspace_footer dir cycle) == "$sandbox_footer" ]]
)
tabs=()
for expected in '🟢 Sandbox workspace' '🔴 Host false' '🔵 Lab lab' '🟢 Sandbox workspace'; do
    label=${expected% *}
    picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
    for _ in {1..60}; do
        [[ $(tmux capture-pane -pt "$picker") == *'workspace ['* ]] && break
        sleep .05
    done
    tmux send-keys -t "$picker" picker-literal
    for _ in {1..60}; do
        [[ $(tmux capture-pane -pt "$picker") == *'Shift-Tab: toggle sandbox isolation  |  🟢 Sandbox'* ]] && break
        sleep .05
    done
    ((${#tabs[@]} == 0)) || tmux send-keys -t "$picker" "${tabs[@]}"
    for _ in {1..60}; do
        screen=$(tmux capture-pane -pt "$picker")
        [[ $screen == *"Shift-Tab: toggle sandbox isolation  |  $label"* && $screen == *']> picker-literal'* ]] && break
        sleep .05
    done
    [[ $screen == *"Shift-Tab: toggle sandbox isolation  |  $label"* && $screen == *']> picker-literal'* ]]
    tmux send-keys -t "$picker" Enter
    wait_for "$picker" "$fixture/config/picked"
    [[ $(<"$fixture/config/picked") == "${expected##* }:$literal" ]]
    rm "$fixture/config/picked"
    tabs+=(BTab)
done
# Drill through both Ctrl-N menus, then change mode after typing a branch.
mkdir -p "$fixture/roots/picker-repo/.bare"
cp "$fixture/config/zipline/config" "$fixture/config/before-worktree"
cat >>"$fixture/config/zipline/config" <<'EOF'
list_worktrees() { printf 'main\t%s/main\tmain\n' "$1"; }
list_branches() { echo main; }
fetch_for_selection() { :; }
prepare_worktree() { echo "$3"; }
EOF
picker_screen() {
    local screen
    for _ in {1..80}; do
        screen=$(tmux capture-pane -pt "$picker")
        [[ $screen == *"$1"* && $screen == *"Shift-Tab: toggle sandbox isolation  |  $2"* ]] && return 0
        sleep .05
    done
    printf '%s\n' "$screen" >&2
    return 1
}
picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *'workspace ['* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" picker-repo
picker_screen ']> picker-repo' '🟢 Sandbox'
tmux send-keys -t "$picker" BTab Enter
picker_screen 'picker-repo worktree>' '🔴 Host'
tmux send-keys -t "$picker" BTab C-n
picker_screen 'picker-repo branch>' '🔵 Lab'
tmux send-keys -t "$picker" BTab C-n
picker_screen 'new branch name:' '🟢 Sandbox'
tmux send-keys -t "$picker" feature/test BTab Enter
picker_screen 'worktree dir [feature-test]:' '🔴 Host'
tmux send-keys -t "$picker" BTab Enter
wait_for "$picker" "$fixture/config/picked"
[[ $(<"$fixture/config/picked") == lab:feature-test ]]
rm "$fixture/config/picked"
# Isolate both clone flows from the user's repository cache.
mkdir -p "$fixture/config/repos/first/.bare" "$fixture/config/repos/other/.bare"
cat >>"$fixture/config/zipline/config" <<'EOF'
ZIPLINE_WORKSPACES=$XDG_CONFIG_HOME/repos
XDG_CACHE_HOME=$XDG_CONFIG_HOME/cache
gh() { return 1; }
setup_bare_repo() { mkdir -p "$2/.bare"; echo "$2/main"; }
save_context() { echo "$2" >"$XDG_CONFIG_HOME/context.json"; }
EOF
# Use the real Node cache reader: a concurrent exit can turn tty echo back on
# and leave arrow keys in the query instead of moving the selection.
mkdir -p "$fixture/config/cache/zipline"
cache=$fixture/config/cache/zipline/repos.json
jq -n '["one", "two"] | map({name: ., full_name: ("tmlamb/" + .), source: "user:tmlamb", ssh_url: ("git@github.com:tmlamb/" + . + ".git")})' >"$cache"
picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *'workspace ['* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" C-n
picker_screen 'tmlamb/two' '🟢 Sandbox'
tmux send-keys -t "$picker" Up BTab Enter
picker_screen 'directory name [two]:' '🔴 Host'
tmux send-keys -t "$picker" Escape
rm "$cache"
# Ctrl-G keeps mode and multi-selection across a nested custom clone.
picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *'workspace ['* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" picker-repo
picker_screen ']> picker-repo' '🟢 Sandbox'
tmux send-keys -t "$picker" BTab C-g
picker_screen 'context directory:' '🔴 Host'
tmux send-keys -t "$picker" shared BTab Enter
picker_screen 'tab: select' '🔵 Lab'
tmux send-keys -t "$picker" first
picker_screen 'repos> first' '🔵 Lab'
tmux send-keys -t "$picker" Tab BTab C-n
picker_screen 'repo>' '🟢 Sandbox'
tmux send-keys -t "$picker" C-n
picker_screen 'full repository URL:' '🟢 Sandbox'
tmux send-keys -t "$picker" https://example.invalid/new.git BTab Enter
picker_screen 'directory name [new]:' '🔴 Host'
tmux send-keys -t "$picker" Enter
picker_screen 'tab: select' '🔴 Host'
tmux send-keys -t "$picker" new
# reload-sync can still be reading when the query first appears.
picker_screen 'repos> new' '🔴 Host'
picker_screen '1/3 (1)' '🔴 Host'
tmux send-keys -t "$picker" Tab Enter
picker_screen 'branch for all repositories [shared]:' '🔴 Host'
tmux send-keys -t "$picker" BTab Enter
wait_for "$picker" "$fixture/config/picked"
[[ $(<"$fixture/config/picked") == lab:shared ]]
jq -e '.branch == "shared" and ([.repos[].repo_root | split("/")[-1]] | sort) == ["first", "new"]' "$fixture/config/context.json" >/dev/null
rm "$fixture/config/picked"
# Top-level Ctrl-N launches with the final selection, not the initial one.
picker=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap /usr/bin/env -u TMUX_PANE FZF_DEFAULT_OPTS='' "$lib/../../scripts/zipline")
for _ in {1..60}; do
    [[ $(tmux capture-pane -pt "$picker") == *'workspace ['* ]] && break
    sleep .05
done
tmux send-keys -t "$picker" picker-repo
picker_screen ']> picker-repo' '🟢 Sandbox'
tmux send-keys -t "$picker" BTab C-n
picker_screen 'repo>' '🔴 Host'
tmux send-keys -t "$picker" BTab C-n
picker_screen 'full repository URL:' '🔵 Lab'
tmux send-keys -t "$picker" https://example.invalid/solo.git BTab Enter
picker_screen 'directory name [solo]:' '🟢 Sandbox'
tmux send-keys -t "$picker" BTab Enter
wait_for "$picker" "$fixture/config/picked"
[[ $(<"$fixture/config/picked") == false:main ]]
rm "$fixture/config/picked"
mv "$fixture/config/before-worktree" "$fixture/config/zipline/config"
mkdir "$fixture/roots/picker-target"
tmux new-session -ds first-topic -x 132 -y 32 /usr/bin/sleep 90
tmux set-option -t first-topic @zipline-vm "$(printf '%064d' 1)"
# With Sandbox still selected, Enter on an existing Host session should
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
    label='🟢 Sandbox'
    [[ $target != "$dotted" ]] || label='🔴 Host'
    for _ in {1..60}; do
        screen=$(tmux capture-pane -pt "$picker")
        [[ $screen == *"]> $target"* && $screen == *"$label"* ]] && break
        sleep .05
    done
    [[ $screen == *"]> $target"* && $screen == *"$label"* ]]
    [[ $screen != *'Shift-Tab: toggle sandbox isolation'* && $screen != *"$target $label"* ]]
done
# Declining Ctrl-X must preserve both the session and picker selection.
tmux send-keys -t "$picker" C-x
for _ in {1..60}; do
    screen=$(tmux capture-pane -pt "$picker")
    [[ $screen == *'stop all its processes?'* ]] && break
    sleep .05
done
[[ $screen == *'stop all its processes?'* ]]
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
