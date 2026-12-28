# Launched directly by tmux via Bash, not sourced into the user's shell.
set -euo pipefail
host_path=$PATH
host_locale=${LC_ALL-}
export PATH=/usr/bin LC_ALL=C
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
source "$lib/core.sh"
source "$lib/context.sh"

# One tmux read for both grants and mode. The session environment pins the
# original policy, but carries no checkout paths or serialized grant list.
session_scope() {
    local record scope digest
    record=$(tmux display-message -pt "${TMUX_PANE:?}" '#{@zipline-workspace}:#{@zipline-sandbox}') || die 'cannot read sandbox scope'
    scope=${record#*:}
    [[ -n $scope ]] || die 'missing sandbox scope'
    [[ ${record%%:*} == 1 ]] || die 'missing sandbox workspace marker; recreate the session'
    if [[ -n ${ZIPLINE_SCOPE_ID:-} ]]; then
        digest=$(printf %s "$scope" | sha256sum) || die 'cannot verify sandbox scope'
        [[ ${digest%% *} == "$ZIPLINE_SCOPE_ID" ]] || die 'sandbox scope changed; recreate the Zipline session'
    fi
    printf %s "$scope"
}

main() {
    local mode=$1 scope fields network agent kind policy=null
    shift
    case $mode in
        --session-shell|--session-editor|--session-editor-shell|--session-agent|--session-host-git|--pi-window)
            [[ -n ${ZIPLINE_SCOPE_ID:-} ]] || die 'missing pinned sandbox policy'
            scope=$(session_scope)
            if [[ $mode != --pi-window ]]; then
                mode=--${mode#--session-}
                set -- "$scope" "$@"
            fi ;;
        --describe) ;;
        *)
            # Older explicit respawns must still match the pinned workspace.
            if [[ -n ${ZIPLINE_SCOPE_ID:-} ]]; then
                scope=$(session_scope)
                [[ ${1:-} == "$scope" ]] || die 'sandbox scope changed; recreate the Zipline session'
            fi ;;
    esac
    if [[ $mode == --pi-window ]]; then
        if jq -e '.policy.agent == "off"' <<<"$scope" >/dev/null; then
            tmux display-message -t "$TMUX_PANE" 'Zipline: agent disabled for this directory session'
            exit 1
        fi
        tmux set-option -pt "$TMUX_PANE" @zipline-pi 1 || die 'cannot mark Pi pane'
        mode=--agent
        set -- "$scope" pi
    fi
    if [[ $mode == --describe ]]; then
        workspaces=$1 selected=$2 context=$3 network=$4 kind=${5:-repository}
        if [[ $kind == directory ]]; then policy=${6:?missing directory policy}; fi
    else
        scope=$1
        shift
        # Never interpret session metadata as shell code or arbitrary launcher flags.
        fields=$(jq -ers '
            if length != 1 then error("expected one scope") else .[0] end
            | [.workspaces, .selected, .context, .network, (.kind // "repository")]
            | if all(.[]; type == "string" and all(explode[]; . >= 32 and . != 127))
              then .[] else error("invalid scope fields") end
        ' <<<"$scope") || die 'invalid sandbox session metadata'
        { IFS= read -r workspaces; IFS= read -r selected; IFS= read -r context; IFS= read -r network; IFS= read -r kind; } <<<"$fields"
    fi
    [[ $network == none || $network == host ]] || die 'invalid sandbox network mode'
    args=(--network "$network")
    trees=()

    [[ $kind == repository || $kind == directory ]] || die 'invalid sandbox scope kind'
    if [[ $kind == directory ]]; then
        [[ -z $context && $selected == "$HOME/"* ]] || die 'invalid directory scope'
        require_workspace_path "$selected"
        if [[ $mode != --describe ]]; then
            policy=$(jq -ce '.policy' <<<"$scope") || die 'recreate directory session to apply permissions'
        fi
        local access permission
        access=$(jq -er '.access | select(. == "read-only" or . == "read-write")' <<<"$policy") || die 'invalid directory access'
        permission=$(jq -er '.agent | select(. == "on" or . == "off")' <<<"$policy") || die 'invalid agent policy'
        if [[ $permission == off && $mode == --agent ]]; then
            die 'agent disabled for this directory session'
        fi
        args+=(--directory "$selected" --access "$access" --agent "$permission")
        if jq -e '.approval == true' <<<"$policy" >/dev/null; then args+=(--approve-sensitive); fi
    elif [[ -n $context ]]; then
        grant_context
    else
        grant_worktree "${selected%/*}" "$selected"
    fi
    # Pin membership, not manifest order. Revalidate on every launch, including
    # a respawn, and use the very same validated paths for the actual mounts.
    local current
    current=$(jq -cn --arg workspaces "$workspaces" --arg selected "$selected" \
        --arg context "$context" --arg network "$network" --arg kind "$kind" --argjson policy "$policy" --args \
        '{ $workspaces, $selected, $context, $network, worktrees: ($ARGS.positional | sort) }
         | if $kind == "directory" then .kind = $kind | .policy = $policy else . end' "${trees[@]}")
    if [[ $mode == --describe ]]; then printf '%s\n' "$current"; return; fi
    [[ $current == "$scope" ]] || die 'sandbox scope changed; recreate the Zipline session'
    unset ZIPLINE_EDITOR_SHELL
    case $mode in
        --host-git)
            # Only the explicit tmux shortcut reaches this role. Resolve a pane
            # subdirectory to its pinned worktree, never to a nested repository.
            [[ -n ${ZIPLINE_SCOPE_ID:-} ]] || die 'missing pinned sandbox policy'
            local here tree root=''
            here=$(pwd -P)
            for tree in "${trees[@]}"; do
                if [[ $here/ == "$tree/"* ]]; then root=$tree; break; fi
            done
            if [[ -z $root ]]; then
                tmux display-message -t "$TMUX_PANE" 'Zipline: open Host Git from a repository pane'
                exit 1
            fi
            "$lib/../../scripts/sandbox" --check-worktree "$root" || die 'invalid worktree'
            cd -- "$root"
            export PATH=$host_path LC_ALL=$host_locale
            exec /usr/bin/zsh -i ;;
        --agent) agent=$1; shift ;;
        --shell|--editor-shell|--editor)
            args+=(--workspace --keep-cwd)
            if [[ $mode != --editor ]]; then
                # Only ordinary single-worktree shells get the dormant socket.
                # No Docker service, token or host CLI config in the environment.
                local lease
                if [[ $mode == --shell && $kind == repository && -z $context && -n ${TMUX:-} && -n ${TMUX_PANE:-} && -x /usr/bin/rootlesskit ]] &&
                    lease=$(/usr/bin/python3 -ISB "$lib/docker_shell.py" --lease "$scope"); then
                    [[ $lease =~ ^[0-9a-f]{32}$ ]] || die 'invalid Docker lease'
                    args+=(--optional-docker-session "$lease")
                fi
                agent=zsh
                if [[ $mode == --editor-shell ]]; then export ZIPLINE_EDITOR_SHELL=1; fi
                if [[ -n ${1:-} ]]; then args+=(--forward "$1"); fi
                set --
            else
                agent=$1
                [[ $agent == nvim || $agent == vim ]] || die 'invalid workspace editor'
                set -- .
            fi ;;
        *) die 'invalid sandbox launch mode' ;;
    esac
    if [[ $agent == pi ]]; then
        args+=(--broker)
        export ZIPLINE_UNREAD=1
    fi
    export ZIPLINE_MANAGED=1
    if [[ $mode == --editor ]]; then
        # Keep the launch directory, not Neovim's last :cd. On a clean exit
        # revalidate membership and renew the editor pane's write-only bridge.
        # Give bwrap its own foreground process group so tmux still sees it.
        set -m
        "$lib/../../scripts/sandbox" "${args[@]}" -- "$agent" "$@" || exit $?
        set +m
        if [[ -n ${ZIPLINE_SCOPE_ID:-} ]]; then
            exec /usr/bin/bash -p "$lib/sandbox-agent.sh" --session-editor-shell
        fi
        exec /usr/bin/bash -p "$lib/sandbox-agent.sh" --editor-shell "$scope"
    fi
    exec "$lib/../../scripts/sandbox" "${args[@]}" -- "$agent" "$@"
}

# Zipline creates direct children; never turn a symlink, ../ or a stale
# repo_root/worktree pair into an unrelated filesystem grant.
require_direct_child() {
    local path=$1 parent=$2
    [[ ${path%/*} == "$parent" ]] || die "not a direct child of $parent: $path"
    require_workspace_path "$path"
}

require_workspace_path() {
    local path=$1
    [[ $path != *[[:cntrl:]]* && -d $path && -O $path && $(realpath -e -- "$path") == "$path" ]] ||
        die "unsafe workspace path: $path"
}

grant_worktree() {
    local root=$1 tree=$2
    require_direct_child "$root" "$workspaces"
    require_direct_child "$tree" "$root"
    trees+=("$tree")
    args+=(--worktree "$tree")
}

grant_context() {
    local entries root tree matched=false
    require_direct_child "$context" "$workspaces"
    # Finish parsing before granting anything. A failed jq pipeline must not
    # silently start a session with only the first few repositories.
    entries=$(context_entries "$workspaces" "$context") || die 'cannot determine sandbox grants'
    args+=(--context "$context")
    while IFS=$'\t' read -r root tree; do
        grant_worktree "$root" "$tree"
        if [[ $tree == "$selected" ]]; then matched=true; fi
    done <<< "$entries"
    [[ $selected == "$context" || $matched == true ]] || die 'selected worktree no longer belongs to context'
}

main "$@"
