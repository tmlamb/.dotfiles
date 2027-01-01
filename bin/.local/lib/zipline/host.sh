#!/usr/bin/env bash
set -uo pipefail

# Resolve the actual script location even when installed with Stow.
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
# Keep imports explicit so ShellCheck can follow shared variables across modules.
source "$lib/core.sh" || exit 1
source "$lib/ui.sh" || exit 1
source "$lib/git.sh" || exit 1
source "$lib/github.sh" || exit 1
source "$lib/picker.sh" || exit 1
source "$lib/workspace.sh" || exit 1
source "$lib/vm-menu.sh" || exit 1
source "$lib/worktree.sh" || exit 1
source "$lib/context.sh" || exit 1
source "$lib/sync.sh" || exit 1
source "$lib/tmux.sh" || exit 1

# The interactive layer deliberately keeps the user's shell configuration,
# fzf callbacks and terminal handling together, outside the VM service.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    load_config "$1"
    require_command jq
    if [[ $1 == context && ${2:-} == list ]]; then list_contexts; exit; fi
    require_command git
    require_command tmux
    if [[ $1 == sync ]]; then sync_current; exit; fi
    require_command fzf
    case $1 in
        picker) pick_workspace "${2:-sandbox}" ;;
        clone) create_repo_flow ;;
        worktree) open_worktree ;;
        context) context_command "${2:-}" ;;
        directory) handle_selected_dir "$2" ;;
        no-agent)
            [[ $ZIPLINE_SANDBOX == workspace || $ZIPLINE_SANDBOX == lab ]] || die '--no-agent requires a sandboxed directory'
            selected=$(realpath -e -- "$2") || die 'cannot resolve directory'
            open_tmux_session "$selected" directory off ;;
        *) die 'invalid host operation' ;;
    esac
fi

