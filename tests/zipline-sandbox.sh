#!/usr/bin/bash
set -euo pipefail
source "$(dirname "$0")/../bin/.local/scripts/zipline"
fixture=$(mktemp -d "$HOME/zipline-sandbox.XXXXXXXX")
export XDG_CONFIG_HOME=$fixture/config ZIPLINE_WORKSPACES="$fixture/work spaces"
export ZIPLINE_EDITOR=nvim ZIPLINE_AGENT=bash ZIPLINE_SANDBOX=workspace
unset TMUX TMUX_PANE
load_config
mkdir -p "$fixture/.local/bin"
ln -s "$(command -v node)" "$fixture/.local/bin/node"
# Never use the user's tmux server or Git configuration.
tmux() { command tmux -f /dev/null -S "$fixture/tmux.sock" "$@"; }
cleanup() {
    tmux kill-server 2>/dev/null || true
    rm -rf -- "$fixture"
}
trap cleanup EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
ctx=$WORKSPACES/pair
one="$WORKSPACES/first repo"
two=$WORKSPACES/second
a=$one/topic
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
    bash -p "$lib/vm-paths.sh" worktree "$tree"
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

# Each Git fixture sets HOME in its own subshell so helpers write only here.
use_fixture_home() { export HOME=$fixture; }

# Exercise SSH without a real client, account, agent or network. The fake
# transport runs upload-pack only on the fixed local repository, never argv.
(
    use_fixture_home
    export GIT_SSH=$fixture/fake-ssh GIT_SSH_VARIANT=ssh FIXTURE_ORIGIN=$one/main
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
    use_fixture_home
    export GIT_EXEC_PATH=$fixture/helpers GIT_ASKPASS=$fixture/askpass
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
    use_fixture_home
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
# Reject a gitfile pointing to a sibling's valid registration, without Git.
cp "$a/.git" "$fixture/gitfile"
cp "$one/sibling/.git" "$a/.git"
if bash -p "$lib/vm-paths.sh" worktree "$a"; then exit 1; fi
mv "$fixture/gitfile" "$a/.git"
agent=(/usr/bin/bash -p "$lib/sandbox-agent.sh")
jq -n --arg first "$one" --arg second "$two" '
    def member: {repo_root: ., worktree_dir: (. + "/topic")};
    {version: 1, type: "context", name: "pair", branch: "topic",
     repos: ([$second, $first] | map(member))}
' > "$ctx/.zipline.json"
initial_context=$(context_snapshot "$WORKSPACES" "$ctx")
save_context "$ctx" "$initial_context" "$initial_context"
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
tmux new-session -ds bootstrap -c "$fixture" /usr/bin/sleep 90
tmux set-option -g base-index 1
tmux set-option -g default-shell /usr/bin/bash
# Verify literal tmux names, numeric IDs, stale rows and repeated opens.
(
    ZIPLINE_SANDBOX=false
    tmux set-option -g default-command 'exec /usr/bin/sleep 60'
    connect_tmux_session() { printf '%s\n' "$1"; }
    # The real host adapter should honor the context's manifest order, keep
    # the agent at its root, and focus the shell for an individual member.
    sid=$(open_tmux_session "$ctx" already-fetched)
    [[ $(tmux list-windows -t "$sid" -F '#{window_name}') == $'bash\nsecond\nfirst repo' ]]
    [[ $(tmux display-message -pt "$sid:" '#{pane_current_path}') == "$ctx" ]]
    close_tmux_session "$sid"
    sid=$(open_tmux_session "$a" already-fetched)
    [[ $(tmux list-windows -t "$sid" -F '#{pane_current_path}') == "$a"$'\n'"$ctx"$'\n'"$a" ]]
    [[ $(tmux display-message -pt "$sid:" '#{window_index}') == 3 ]]
    close_tmux_session "$sid"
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
# Neither Host nor an incomplete session is a workspace.
if (check_session_mode bootstrap); then exit 1; fi
tmux new-session -ds collision -c "$fixture" /usr/bin/sleep 60
tmux set-option -t collision @zipline-sandbox '{}'
if (check_session_mode collision); then exit 1; fi
if (ZIPLINE_SANDBOX=false; check_session_mode collision); then exit 1; fi
tmux set-option -t collision @zipline-workspace 1
# Identical display names do not establish checkout identity.
mkdir -p "$WORKSPACES/first/fix.v1" "$WORKSPACES/first/fix_v1"
left=$WORKSPACES/first/fix.v1 right=$WORKSPACES/first/fix_v1
[[ $(session_name_for_dir "$left") == "$(session_name_for_dir "$right")" ]]
tmux set-option -t collision @zipline-sandbox "$("${agent[@]}" --describe "$WORKSPACES" "$left" '')"
check_session_mode collision sync "$left" null
if (check_session_mode collision sync "$right" null); then exit 1; fi
tmux kill-session -t collision
if (ZIPLINE_SANDBOX=typo; load_config); then exit 1; fi
# Check the actual automatic rename, not display-message's session-aware
# expansion. Keep the client attached and generate output to trigger renames.
tmux source-file "$(dirname "$0")/../tmux/.tmux.conf"
client=(node -e 'setInterval(() => console.log("tick"), 100)' --)
tmux new-session -ds labels "${client[@]}" --session-editor nvim
tmux set-option -t labels @zipline-vm fixture
export LABEL_SOCKET=$fixture/tmux.sock
# shellcheck disable=SC2016 # The child shell expands LABEL_SOCKET.
TERM=xterm script -qec 'tmux -S "$LABEL_SOCKET" attach -t labels' /dev/null </dev/null >/dev/null &
label_client=$!
wait_label() {
    local actual
    for _ in {1..60}; do
        actual=$(tmux display-message -pt labels: '#W')
        [[ $actual == "$1" ]] && return
        sleep .05
    done
    echo "Expected window $1, got $actual" >&2
    return 1
}
wait_label node
tmux set-option -pFt labels: @zipline-policy '#{pane_pid}:0123456789abcdef01234567'
wait_label nvim
tmux split-window -t labels: "${client[@]}" --session-shell
wait_label node
tmux set-option -pFt labels: @zipline-policy 'none:#{pane_pid}:0123456789abcdef01234567'
wait_label zsh
tmux set-option -pt labels: @zipline-policy '0:0123456789abcdef01234567'
wait_label node
tmux select-pane -t labels:.0 -T zipline-zsh
tmux select-pane -t labels:.0
wait_label zsh
tmux detach-client -s labels
wait "$label_client"
echo 'Zipline sandbox checks passed.'
