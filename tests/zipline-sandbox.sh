#!/usr/bin/bash
set -euo pipefail
source "$(dirname "$0")/../bin/.local/scripts/zipline"
fixture=$(mktemp -d "$HOME/zipline-sandbox.XXXXXXXX")
export XDG_CONFIG_HOME=$fixture/config ZIPLINE_WORKSPACES="$fixture/work spaces"
export ZIPLINE_EDITOR=true ZIPLINE_AGENT=bash ZIPLINE_SANDBOX=true ZIPLINE_SANDBOX_NETWORK=none
unset TMUX TMUX_PANE
load_config
# Never use the user's tmux server or Git configuration.
tmux() { command tmux -f /dev/null -S "$fixture/tmux.sock" "$@"; }
cleanup() {
    # Wait for interactive test shells to finish writing history before removal.
    local pane
    for pane in paired:1 single:2 ambiguous:2; do
        tmux send-keys -t "$pane" exit Enter 2>/dev/null || continue
        for _ in {1..30}; do
            [[ $(tmux display-message -pt "$pane" '#{pane_dead}' 2>/dev/null) == 0 ]] || break
            sleep .1
        done
    done
    tmux kill-server 2>/dev/null || true
    if [[ -n ${broker_pid:-} ]]; then kill "$broker_pid" 2>/dev/null || true; fi
    for state in "${states[@]}"; do rm -rf -- "$state"; done
    rm -rf -- "$fixture"
}
states=()
trap cleanup EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
ctx=$WORKSPACES/pair
one="$WORKSPACES/first repo"
two=$WORKSPACES/second
a=$one/topic b=$two/topic
mkdir -p "$ctx"
for root in "$one" "$two"; do
    git init -q -b main "$root/main"
    echo initial > "$root/main/content"
    git -C "$root/main" add content
    git -C "$root/main" -c user.name=Test -c user.email=test@example.invalid commit -qm initial
    git clone -q --bare "$root/main" "$root/.bare"
    git -C "$root/.bare" worktree add -q -b topic "$root/topic"
    git -C "$root/.bare" worktree add -q -b sibling "$root/sibling"
done
# Exercise real host management against a local origin. Ordinary Git must
# still run the canary; only Zipline should suppress it.
(
    managed=$WORKSPACES/managed
    main=$(setup_bare_repo "$one/main" "$managed")
    export HOOK_LOG=$fixture/hooks-ran
    for event in post-checkout post-merge post-index-change reference-transaction; do
        hook=$managed/.bare/hooks/$event
        # shellcheck disable=SC2016
        printf '%s\n' '#!/usr/bin/bash' 'echo "$0" >>"$HOOK_LOG"' >"$hook"
        chmod +x "$hook"
    done
    git -C "$main" config hook.canary.event post-checkout
    # shellcheck disable=SC2016
    git -C "$main" config hook.canary.command 'echo configured >>"$HOOK_LOG"'
    git -C "$main" hook run post-checkout
    grep -q 'hooks/post-checkout' "$HOOK_LOG"
    rm "$HOOK_LOG"
    git -C "$main" config core.fsmonitor "$managed/.bare/hooks/post-checkout"
    tree="$managed/topic with spaces"
    [[ $(prepare_worktree "$managed" new-topic "$tree" false) == "$tree" ]]
    [[ $(<"$tree/content") == initial ]]
    prepare_worktree "$managed" odd-name "$managed/"$'odd\tname' false >/dev/null
    rows=$(list_worktrees "$managed")
    [[ $rows == *"$tree"* && $rows != *odd* ]]
    echo updated >"$one/main/content"
    git -C "$one/main" -c user.name=Test -c user.email=test@example.invalid commit -qam update
    sync_worktree "$main" main
    [[ $(<"$main/content") == updated && ! -e $HOOK_LOG ]]
)
remember_state() {
    local hash path
    hash=$(sha256sum)
    path=$HOME/.local/state/sandbox/projects/${hash%% *}
    [[ ! -e $path ]]
    states+=("$path")
}
remember_state < <(printf %s "$a")
remember_state < <(printf 'context\0%s\0%s\0%s\0' "$ctx" "$a" "$b")
agent=(/usr/bin/bash -p "$lib/sandbox-agent.sh")
launch() {
    local scope
    scope=$("${agent[@]}" --describe "$WORKSPACES" "$1" "$2" none) || return 1
    "${agent[@]}" --agent "$scope" bash
}
launch "$a" '' <<'SH'
set -eu
[[ -f content && ! -e ../sibling && ! -e ../.bare/worktrees/sibling && ! -e ../.bare/config ]]
[[ ! -e ../../second && ! -e ../../pair ]]
[[ $(git log -1 --format=%s) == initial ]]
echo modified >> content
git status --short
git diff | grep -q modified
if git add content 2>/dev/null; then exit 1; fi
[[ $(findmnt -nro VFS-OPTIONS -M "$PWD/.git") == ro,* ]]
touch ~/only-one
SH

# Reverse the order to check that the state key depends on membership, not order.
jq -n --arg first "$one" --arg second "$two" '
    def member: {repo_root: ., worktree_dir: (. + "/topic")};
    {version: 1, type: "context", name: "pair", branch: "topic",
     repos: ([$second, $first] | map(member))}
' > "$ctx/.zipline.json"
regenerate_context_files "$ctx"
touch "$ctx/private"
launch "$a" "$ctx" <<'SH'
set -eu
[[ -f AGENTS.md && -f .zipline.json && ! -e private && ! -e ~/only-one ]]
[[ $(findmnt -nro VFS-OPTIONS -M "$PWD/.zipline.json") == ro,* ]]
[[ $(findmnt -nro VFS-OPTIONS -M "$PWD/AGENTS.md") == ro,* ]]
touch '../first repo/topic/from-context' ../second/topic/from-context ~/shared
git -C ../second/topic status --short
SH
[[ -e $a/from-context && -e $b/from-context ]]
launch "$ctx" "$ctx" <<< '[[ -f ~/shared ]]'
[[ -f ${states[1]}/home/shared ]]

# Exercise both actual window layouts with a sandboxed shell standing in for Pi.
tmux new-session -ds bootstrap -c "$fixture" /usr/bin/sleep 90
tmux set-option -g base-index 1
tmux set-option -g default-shell /usr/bin/bash
check_pane() {
    local pane=$1 marker=$2
    tmux send-keys -t "$pane" "[[ -f ~/shared && -z \${TMUX:-} ]] && touch ../second/topic/$marker" Enter
    for _ in {1..60}; do
        if [[ -f $b/$marker ]]; then return; fi
        sleep .1
    done
    tmux capture-pane -pt "$pane" >&2
    return 1
}
tmux new-session -ds paired -c "$ctx"
setup_context_windows paired "$ctx"
check_pane paired:1 paired-marker
tmux new-session -ds single -c "$a"
setup_worktree_windows single "$a"
check_pane single:2 single-marker
# Use a separate window so resize and teardown exercise an actual tmux PTY.
probe=$(tmux new-window -dP -F '#{pane_id}' -t bootstrap -c "$a" \
    "${agent[@]}" --agent "$("${agent[@]}" --describe "$WORKSPACES" "$a" '' none)" bash)
wait_file() {
    local file=$1
    for _ in {1..80}; do [[ ! -f $file ]] || return 0; sleep .05; done
    tmux capture-pane -pt "$probe" >&2
    return 1
}
tmux set-option -w -t "$probe" remain-on-exit on
tmux send-keys -t "$probe" 'touch shell-ready' Enter
wait_file "$a/shell-ready"
tmux resize-window -t "$probe" -x 103 -y 37
tmux send-keys -t "$probe" 'until stty size | grep -qx "37 103"; do sleep .05; done; touch running; sleep 60' Enter
wait_file "$a/running"
tmux send-keys -t "$probe" C-c
sleep .2
tmux send-keys -t "$probe" 'touch interrupted' Enter
wait_file "$a/interrupted"
tmux send-keys -t "$probe" 'exec 9>pane.lock; flock 9; touch locked; sleep 60' Enter
wait_file "$a/locked"
if flock -n "$a/pane.lock" true; then exit 1; fi
tmux kill-pane -t "$probe"
flock -w 4 "$a/pane.lock" true

# Multiple matches must not grant either context. An exited pane can be restarted.
cp -R "$ctx" "$WORKSPACES/other"
tmux new-session -ds ambiguous -c "$a"
setup_worktree_windows ambiguous "$a"
tmux send-keys -t ambiguous:2 '[[ -f ~/only-one && ! -e ../../second ]] && touch narrow; exit' Enter
for _ in {1..60}; do
    if [[ $(tmux display-message -pt ambiguous:2 '#{pane_dead}') == 1 ]]; then break; fi
    sleep .1
done
[[ -f $a/narrow ]]
tmux respawn-pane -t ambiguous:2
tmux send-keys -t ambiguous:2 '[[ -f ~/only-one && ! -e ../../second ]] && touch restarted' Enter
for _ in {1..60}; do [[ ! -f $a/restarted ]] || break; sleep .1; done
[[ -f $a/restarted ]]

# Invoke the actual Zsh function with a private tmux server. A stub makes any
# fallback to host Pi observable. --version probes the local listener only.
mkdir "$fixture/bin" "$a/sub dir"
# The stub, not this test script, expands the environment variable and argv.
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/bash' 'touch "$HOST_PI_CALLED"; printf "%s\\n" "$@"' >"$fixture/bin/pi"
chmod +x "$fixture/bin/pi"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$fixture/pi-broker.sock"
manual() (
    local target=$1 cwd=$2
    shift 2
    cd "$cwd"
    if [[ -n $target ]]; then
        TMUX_PANE=$(tmux display-message -pt "$target" '#{pane_id}')
        export TMUX_PANE TMUX="$fixture/tmux.sock,0,0"
    fi
    PATH="$fixture/bin:$PATH" HOST_PI_CALLED="$fixture/host-pi" XDG_RUNTIME_DIR="$fixture" \
        zsh -f -c 'source "$1"; shift; pi "$@"' zsh "$lib/pi.zsh" "$@"
)
for target in '' bootstrap:; do
    [[ $(manual "$target" "$a" -p "literal *; \$HOME") == $'-p\nliteral *; $HOME' ]]
done
rm "$fixture/host-pi"
# Corrupt pinned policy must not be reinterpreted as a host launch.
saved_scope=$(tmux show-options -qv -t paired @zipline-sandbox)
tmux set-option -t paired @zipline-sandbox "$(jq -c '.network = "unknown"' <<<"$saved_scope")"
if manual paired:1 "$a" --version >"$fixture/version" 2>"$fixture/log"; then exit 1; fi
grep -Fq 'invalid sandbox network mode' "$fixture/log"
[[ ! -s $fixture/version && ! -e $fixture/host-pi ]]
tmux set-option -t paired @zipline-sandbox "$saved_scope"
# A bound but abandoned socket must not let Pi run, even for --version.
if manual paired:1 "$a" --version >"$fixture/version" 2>"$fixture/log"; then exit 1; fi
grep -Fq 'socket is not accepting connections' "$fixture/log"
[[ ! -s $fixture/version && ! -e $fixture/host-pi ]]
rm "$fixture/pi-broker.sock"
python3 -c '
import socket, sys
with socket.socket(socket.AF_UNIX) as listener:
    listener.bind(sys.argv[1])
    listener.listen()
    open(sys.argv[2], "w").close()
    while True:
        listener.accept()[0].close()
' "$fixture/pi-broker.sock" "$fixture/listening" &
broker_pid=$!
for _ in {1..60}; do [[ ! -e $fixture/listening ]] || break; sleep .05; done
[[ -e $fixture/listening ]]
for target in paired:1 single:3; do
    manual "$target" "$a/sub dir" --version >"$fixture/version" 2>"$fixture/log"
    grep -Fq "state ${states[1]}" "$fixture/log"
    grep -Fq "writable checkout $b" "$fixture/log"
    [[ -s $fixture/version ]]
done
manual paired:1 "$ctx" --version >/dev/null
manual ambiguous:2 "$a" --version >/dev/null 2>"$fixture/log"
grep -Fq "state ${states[0]}" "$fixture/log"
if manual ambiguous:2 "$b" --version; then exit 1; fi
if manual single:3 "$one/sibling" --version; then exit 1; fi
ln -s "$one/sibling" "$a/escape"
if manual paired:1 "$a/escape" --version; then exit 1; fi
[[ ! -e $fixture/host-pi ]]
(
    cd "$a/sub dir"
    "$lib/../../scripts/sandbox" --keep-cwd --context "$ctx" --worktree "$a" --worktree "$b" \
        bash -c '[[ $PWD == "$1" && -f ~/shared && -f "$2/content" ]]' bash "$a/sub dir" "$b"
)

# Never grant a partial context if a later entry is invalid.
expect_invalid_context() {
    jq "$1" "$fixture/original" > "$ctx/.zipline.json"
    if launch "$ctx" "$ctx" </dev/null; then
        echo "unexpectedly accepted manifest change: $1" >&2
        exit 1
    fi
}
cp "$ctx/.zipline.json" "$fixture/original"
expect_invalid_context '.repos[1].worktree_dir = .repos[0].worktree_dir'
expect_invalid_context '.repos[1].worktree_dir += "\tbad"'
expect_invalid_context '.repos = []'
jq '.repos |= reverse' "$fixture/original" > "$ctx/.zipline.json"
manual paired:1 "$a" --version >/dev/null
jq '.repos |= map(select(.repo_root == $root))' --arg root "$one" "$fixture/original" > "$ctx/.zipline.json"
if manual paired:1 "$a" --version; then exit 1; fi
[[ ! -e $fixture/host-pi ]]
cp "$fixture/original" "$ctx/.zipline.json"

printf 'gitdir: %s/.bare/worktrees/sibling\n' "$one" > "$a/.git"
if launch "$a" '' </dev/null; then exit 1; fi
if (ZIPLINE_SANDBOX=typo; load_config); then exit 1; fi
echo 'Zipline sandbox checks passed.'
