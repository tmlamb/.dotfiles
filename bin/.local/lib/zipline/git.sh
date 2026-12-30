# Only trusted host Git tasks inherit user transports and configuration.
# All paths, including binary bundles, use the same protected Git adapter.
git_task() {
    /usr/bin/env -u NODE_OPTIONS -u NODE_PATH -u NODE_COMPILE_CACHE -u NODE_EXTRA_CA_CERTS \
        "$HOME/.local/bin/node" "$lib/bridge.mts" git "$@"
}

zipline_git() { git_task exec "$@"; }
setup_bare_repo() { git_task clone "$WORKSPACES" "$1" "$2"; }
list_branches() { git_task branches "$1"; }
list_worktrees() { git_task worktrees "$1"; }
branch_for_worktree() { zipline_git -C "$1" branch --show-current; }
