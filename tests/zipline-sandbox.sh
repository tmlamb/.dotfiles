#!/usr/bin/bash
set -euo pipefail
source "$(dirname "$0")/../bin/.local/scripts/zipline"
fixture=$(mktemp -d "$HOME/zipline-sandbox.XXXXXXXX")
export XDG_CONFIG_HOME=$fixture/config ZIPLINE_WORKSPACES="$fixture/work spaces"
export ZIPLINE_EDITOR=nvim ZIPLINE_AGENT=bash ZIPLINE_SANDBOX=workspace ZIPLINE_SANDBOX_NETWORK=none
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
# A slash in the default branch is not a nested checkout directory.
(
    git init -qb releases/main "$fixture/releases"
    git -C "$fixture/releases" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm initial
    tree=$(setup_bare_repo "$fixture/releases" "$WORKSPACES/releases")
    [[ $tree == "$WORKSPACES/releases/releases-main" && $(branch_for_worktree "$tree") == releases/main ]]
    "$lib/../../scripts/sandbox" --check-worktree "$tree"
)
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

    # Environment from a different Git process must not redirect -C or
    # change which index status checks. Leave the calling environment intact.
    echo dirty >>"$tree/content"
    (
        export GIT_DIR=$one/main/.git GIT_WORK_TREE=$one/main GIT_INDEX_FILE=$fixture/other-index
        [[ $(git -C "$tree" branch --show-current) == main ]]
        [[ $(branch_for_worktree "$tree") == new-topic ]]
        [[ $(zipline_git -C "$tree" status --porcelain) == ' M content' ]]
        [[ $GIT_WORK_TREE == "$one/main" && ! -e $GIT_INDEX_FILE ]]
    )
    # A replacement commit must not affect Zipline's ancestry checks.
    git -C "$main" replace HEAD HEAD~1
    git -C "$main" merge-base --is-ancestor refs/heads/new-topic HEAD && exit 1
    [[ $? == 1 ]]
    zipline_git -C "$main" merge-base --is-ancestor refs/heads/new-topic HEAD
    git -C "$main" replace -d HEAD
)

# Exercise SSH without a real client, account, agent or network. The fake
# transport runs upload-pack only on the fixed local repository, never argv.
(
    export HOME=$fixture GIT_SSH=$fixture/fake-ssh GIT_SSH_VARIANT=ssh FIXTURE_ORIGIN=$one/main
    unset SSH_AUTH_SOCK GIT_SSH_COMMAND GIT_ASKPASS SSH_ASKPASS
    cat >"$GIT_SSH" <<'SSH'
#!/usr/bin/bash
printf 'called\n' >>"$HOME/transport"
exec /usr/bin/git-upload-pack "$FIXTURE_ORIGIN"
SSH
    chmod +x "$GIT_SSH"
    remote=ssh://git@fixture.invalid/repo
    main=$(setup_bare_repo "$remote" "$WORKSPACES/private")
    [[ $(<"$main/content") == updated && -s $fixture/transport ]]
    rm "$fixture/transport"
    if GIT_ALLOW_PROTOCOL='file' fetch_origin "$main"; then exit 1; fi
    [[ ! -e $fixture/transport ]]
    git -C "$main" config protocol.ssh.allow never
    if fetch_origin "$main"; then exit 1; fi
    [[ ! -e $fixture/transport ]]
    git -C "$main" config --unset protocol.ssh.allow
    fetch_origin "$main"
    [[ -s $fixture/transport ]]

    # An absent blob in a partial clone normally starts an implicit fetch.
    # Worktree creation must fail instead of invoking the transport or
    # leaving a usable-looking checkout. The control fetches the same blob.
    git -C "$FIXTURE_ORIGIN" config uploadpack.allowFilter true
    partial=$fixture/partial
    git clone --filter=blob:none --no-checkout "$remote" "$partial"
    rm "$fixture/transport"
    if zipline_git -C "$partial" worktree add --detach "$fixture/incomplete" HEAD; then exit 1; fi
    [[ ! -e $fixture/transport && ! -e $fixture/incomplete ]]
    [[ $(git -C "$partial" show HEAD:content) == updated && -s $fixture/transport ]]

    # Even a configured recursive fetch may not contact submodule remotes.
    git -C "$main" -c protocol.file.allow=always submodule add -q "$two/main" child
    git -C "$main/child" remote set-url origin "$remote"
    git -C "$main" config fetch.recurseSubmodules true
    git -C "$main" remote set-url origin "$FIXTURE_ORIGIN"
    rm "$fixture/transport"
    fetch_origin "$main"
    [[ ! -e $fixture/transport ]]
    git -C "$main" fetch origin
    [[ -s $fixture/transport ]]
    if zipline_git -C "$main" status --porcelain --ignore-submodules=none; then exit 1; fi
    git -C "$main" -c user.name=Test -c user.email=test@example.invalid commit -qm submodule
    if zipline_git -C "$main" worktree add --detach "$fixture/submodules" HEAD; then exit 1; fi
    [[ ! -e $fixture/submodules ]]
)

# Replace just the HTTPS transport in this fixture. Run a real Git credential
# lookup with synthetic helpers and no sockets, secrets or real account.
(
    export HOME=$fixture GIT_EXEC_PATH=$fixture/helpers GIT_ASKPASS=$fixture/askpass
    unset SSH_AUTH_SOCK SSH_ASKPASS
    mkdir "$GIT_EXEC_PATH"
    cat >"$GIT_EXEC_PATH/git-remote-https" <<'SH'
#!/usr/bin/bash
touch "$HOME/https-called"
printf 'url=https://fixture.invalid/\n\n' | git credential fill >/dev/null
exit 1
SH
    cat >"$GIT_EXEC_PATH/git-remote-canary" <<'SH'
#!/usr/bin/bash
touch "$HOME/remote-called"
exit 1
SH
    cat >"$GIT_ASKPASS" <<'SH'
#!/usr/bin/bash
touch "$HOME/askpass-called"
echo synthetic
SH
    chmod +x "$GIT_EXEC_PATH"/* "$GIT_ASKPASS"
    repo=$fixture/credentials
    git init -qb main "$repo"
    git -C "$repo" remote add origin https://fixture.invalid/repo
    # shellcheck disable=SC2016
    git -C "$repo" config credential.https://fixture.invalid.helper '!touch "$HOME/credential-called"'
    if fetch_origin "$repo"; then exit 1; fi
    [[ -e $fixture/https-called && ! -e $fixture/credential-called && ! -e $fixture/askpass-called ]]
    git -C "$repo" fetch origin && exit 1
    [[ -e $fixture/credential-called && -e $fixture/askpass-called ]]
    git -C "$repo" remote set-url origin canary::synthetic
    if GIT_ALLOW_PROTOCOL=canary:https fetch_origin "$repo"; then exit 1; fi
    [[ ! -e $fixture/remote-called ]]
    git -C "$repo" fetch origin && exit 1
    [[ -e $fixture/remote-called ]]
)

# Test live, incoming and unconfigured LFS attributes. A failed check must
# leave user edits intact and must not advance HEAD or create a worktree.
(
    export HOME=$fixture
    source_dir=$fixture/attributes
    git init -qb main "$source_dir"
    mkdir "$source_dir/nested"
    printf 'original\n' >"$source_dir/nested/content"
    git -C "$source_dir" add .
    git -C "$source_dir" -c user.name=Test -c user.email=test@example.invalid commit -qm original
    managed=$WORKSPACES/attributes
    main=$(setup_bare_repo "$source_dir" "$managed")
    original=$(git -C "$main" rev-parse HEAD)
    for action in clean smudge; do
        # shellcheck disable=SC2016
        git -C "$main" config "filter.canary.$action" 'touch "$HOME/filter-called"; cat'
    done
    [[ -z $(zipline_git -C "$main" status --porcelain) ]]
    echo 'content filter=canary' >"$main/nested/.gitattributes"
    echo edited >>"$main/nested/content"
    if zipline_git -C "$main" status --porcelain; then exit 1; fi
    [[ ! -e $fixture/filter-called ]]
    git -C "$main" status --porcelain >/dev/null
    [[ -e $fixture/filter-called ]]
    rm "$fixture/filter-called" "$main/nested/.gitattributes"
    echo updated >"$source_dir/nested/content"
    git -C "$source_dir" -c user.name=Test -c user.email=test@example.invalid commit -qam update
    sync_worktree "$main" main
    [[ $(git -C "$main" rev-parse HEAD) == "$original" && $(tail -n1 "$main/nested/content") == edited ]]
    git -C "$main" restore nested/content
    sync_worktree "$main" main
    [[ $(<"$main/nested/content") == updated ]]
    before=$(git -C "$main" rev-parse HEAD)
    tree=$(prepare_worktree "$managed" cleanup "$managed/cleanup" false)
    for flag in assume-unchanged skip-worktree; do
        git -C "$tree" update-index "--$flag" nested/content
        echo hidden >>"$tree/nested/content"
        [[ -z $(git -C "$tree" status --porcelain) ]]
        if worktree_keep_reason "$ctx" "$managed" "$tree" cleanup; then exit 1; fi
        if zipline_git -C "$managed/.bare" worktree remove -- "$tree"; then exit 1; fi
        [[ $(tail -n1 "$tree/nested/content") == hidden ]]
        git -C "$tree" update-index "--no-$flag" nested/content
        [[ $(worktree_keep_reason "$ctx" "$managed" "$tree" cleanup) == 'uncommitted, untracked or ignored files' ]]
        git -C "$tree" restore nested/content
    done
    # A lost remote must not authorize cleanup from stale tracking refs.
    git -C "$tree" remote set-url origin "$fixture/missing"
    [[ $(worktree_keep_reason "$ctx" "$managed" "$tree" cleanup) == 'cannot verify commits on origin' ]]
    git -C "$tree" remote set-url origin "$source_dir"
    reason=$(worktree_keep_reason "$ctx" "$managed" "$tree" cleanup)
    [[ -z $reason ]]
    zipline_git -C "$managed/.bare" worktree remove -- "$tree"
    [[ ! -e $tree ]]
    for driver in canary lfs; do
        echo "content filter=$driver" >"$source_dir/nested/.gitattributes"
        echo changed >>"$source_dir/nested/content"
        git -C "$source_dir" add .
        git -C "$source_dir" -c user.name=Test -c user.email=test@example.invalid commit -qm "$driver"
        sync_worktree "$main" main
        [[ $(git -C "$main" rev-parse HEAD) == "$before" && $(<"$main/nested/content") == updated ]]
        if zipline_git -C "$managed" worktree add --detach "$fixture/filtered" refs/remotes/origin/main; then exit 1; fi
        [[ ! -e $fixture/filtered && ! -e $fixture/filter-called ]]
    done
    git -C "$main" worktree add -q --detach "$fixture/control" refs/remotes/origin/main~1
    [[ -e $fixture/filter-called ]]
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
# Reject every path before dispatching even the first fetch. Exercise the
# real manifest reader and prove that a stale picker or failed write cannot
# change the next launch's set of grants.
(
    original=$(context_snapshot "$WORKSPACES" "$ctx")
    reduced=$(jq -c '.repos |= .[1:]' <<<"$original")
    cp "$ctx/AGENTS.md" "$fixture/instructions"
    cp "$ctx/.zipline.json" "$fixture/manifest"
    # shellcheck disable=SC2016
    for filter in '.repos[1].worktree_dir = $bad' '.repos[1].repo_root = .repos[0].repo_root' \
        '.repos[1].worktree_dir += "\\tbad"' '.repos = []' '., .'; do
        jq --arg bad "$one/main" "$filter" <<<"$original" >"$ctx/.zipline.json"
        if (sync_worktree() { touch "$fixture/fetched"; }; sync_context "$ctx"); then exit 1; fi
        [[ ! -e $fixture/fetched ]]
    done
    cp "$fixture/manifest" "$ctx/.zipline.json"
    echo custom >"$ctx/AGENTS.md"
    if save_context "$ctx" "$reduced" "$original"; then exit 1; fi
    cmp "$fixture/manifest" "$ctx/.zipline.json"
    [[ $(<"$ctx/AGENTS.md") == custom ]]
    cp "$fixture/instructions" "$ctx/AGENTS.md"
    # Fail just the final rename, after the replacement instructions exist.
    if (mv() { [[ ${!#} != "$ctx/.zipline.json" ]] && command mv "$@"; }; save_context "$ctx" "$reduced" "$original"); then exit 1; fi
    cmp "$fixture/manifest" "$ctx/.zipline.json"
    cmp "$fixture/instructions" "$ctx/AGENTS.md"
    save_context "$ctx" "$reduced" "$original"
    if (remove_repo_flow "$ctx"); then exit 1; fi
    if save_context "$ctx" "$original" "$original"; then exit 1; fi
    [[ $(context_snapshot "$WORKSPACES" "$ctx") == "$reduced" ]]
    set_context_archived "$ctx" true "$reduced"
    [[ -z $(matching_context_for_worktree "$a") && $(contexts_for_worktree "$a") == "$ctx" ]]
    set_context_archived "$ctx" false
    save_context "$ctx" "$original" "$reduced"
    cmp "$fixture/instructions" "$ctx/AGENTS.md"
)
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
# Verify literal tmux names, numeric IDs, stale rows and repeated opens.
(
    ZIPLINE_SANDBOX=false
    tmux set-option -g default-command 'exec /usr/bin/sleep 60'
    connect_tmux_session() { printf '%s\n' "$1"; }
    bootstrap_id=$(session_id_for_name bootstrap)
    for label in 'name#S:part' "$bootstrap_id"; do
        mkdir "$fixture/$label"
        sid=$(open_tmux_session "$fixture/$label" directory)
        [[ $sid != "$bootstrap_id" && $(tmux display-message -pt "$sid:" '#{session_path}') == "$fixture/$label" ]]
        [[ $(open_tmux_session "$fixture/$label" directory) == "$sid" ]]
        close_tmux_session "$sid"
        tmux has-session -t '=bootstrap:'
        replacement=$(open_tmux_session "$fixture/$label" directory)
        [[ $replacement != "$sid" ]]
        if request_session_close "$sid"; then exit 1; fi
        tmux has-session -t "$replacement:"
        close_tmux_session "$replacement"
    done
    dotted=$WORKSPACES/lab.test/blue
    mkdir -p "$dotted" "${dotted%/*}/.bare"
    sid=$(tmux new-session -dPs lab.test-blue -c "$dotted" -F '#{session_id}' /usr/bin/sleep 60)
    [[ $(open_tmux_session "$dotted" already-fetched) == "$sid" ]]
    tmux rename-session -t "$sid" renamed-directory
    tmux set-option -t "$sid" @zipline-sandbox "$(jq -cn --arg dir "$one/main" '{kind:"directory",selected:$dir,worktrees:[]}')"
    worktree_in_use "$one/main"
    worktree_in_use "$one/main/nested"
    if worktree_in_use "$one/main-sibling"; then exit 1; fi
    close_tmux_session "$sid"
    tmux set-option -gu default-command
)
# Neither Host nor a legacy session with a matching network is a workspace.
if (check_session_mode bootstrap); then exit 1; fi
tmux new-session -ds collision -c "$fixture" /usr/bin/sleep 60
tmux set-option -t collision @zipline-sandbox '{"network":"none"}'
if (check_session_mode collision); then exit 1; fi
if (ZIPLINE_SANDBOX=false; check_session_mode collision); then exit 1; fi
tmux set-option -t collision @zipline-workspace 1
# Identical display names do not establish checkout identity.
mkdir -p "$WORKSPACES/first/fix.v1" "$WORKSPACES/first/fix_v1"
left=$WORKSPACES/first/fix.v1 right=$WORKSPACES/first/fix_v1
[[ $(session_name_for_dir "$left") == "$(session_name_for_dir "$right")" ]]
tmux set-option -t collision @zipline-sandbox "$("${agent[@]}" --describe "$WORKSPACES" "$left" '' none)"
check_session_mode collision sync "$left" null
if (check_session_mode collision sync "$right" null); then exit 1; fi
tmux kill-session -t collision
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
tmux new-session -ds paired -c "$ctx" /usr/bin/sleep 90
setup_context_windows paired "$ctx"
check_pane paired:1 paired-marker
tmux new-session -ds single -c "$a" /usr/bin/sleep 90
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
tmux new-session -ds ambiguous -c "$a" /usr/bin/sleep 90
tmux set-option -g remain-on-exit on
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

# The direct launcher still supports scoped subdirectories. An abandoned
# broker socket must not start Pi, even for a version query.
saved_scope=$(tmux show-options -qv -t paired @zipline-sandbox)
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$fixture/pi-broker.sock"
if XDG_RUNTIME_DIR="$fixture" "${agent[@]}" --agent "$saved_scope" pi --version >"$fixture/version" 2>"$fixture/log"; then exit 1; fi
grep -Fq 'socket is not accepting connections' "$fixture/log"
[[ ! -s $fixture/version ]]
mkdir "$a/sub dir"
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
"${agent[@]}" --agent "$saved_scope" true
jq '.repos |= map(select(.repo_root == $root))' --arg root "$one" "$fixture/original" > "$ctx/.zipline.json"
if "${agent[@]}" --agent "$saved_scope" true; then exit 1; fi
cp "$fixture/original" "$ctx/.zipline.json"

printf 'gitdir: %s/.bare/worktrees/sibling\n' "$one" > "$a/.git"
if launch "$a" '' </dev/null; then exit 1; fi
if (ZIPLINE_SANDBOX=typo; load_config); then exit 1; fi
echo 'Zipline sandbox checks passed.'
