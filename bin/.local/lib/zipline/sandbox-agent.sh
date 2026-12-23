# Launched directly by tmux via Bash, not sourced into the user's shell.
set -euo pipefail
export PATH=/usr/bin LC_ALL=C
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
source "$lib/core.sh"
source "$lib/context.sh"

main() {
    local mode=$1 scope fields network agent
    shift
    if [[ $mode == --describe ]]; then
        workspaces=$1 selected=$2 context=$3 network=$4
    else
        scope=$1
        shift
        # Never interpret session metadata as shell code or arbitrary launcher flags.
        fields=$(jq -ers '
            if length != 1 then error("expected one scope") else .[0] end
            | [.workspaces, .selected, .context, .network]
            | if all(.[]; type == "string" and all(explode[]; . >= 32 and . != 127))
              then .[] else error("invalid scope fields") end
        ' <<<"$scope") || die 'invalid sandbox session metadata'
        { IFS= read -r workspaces; IFS= read -r selected; IFS= read -r context; IFS= read -r network; } <<<"$fields"
    fi
    [[ $network == none || $network == host ]] || die 'invalid sandbox network mode'
    args=(--network "$network")
    trees=()

    if [[ -n $context ]]; then
        grant_context
    else
        grant_worktree "${selected%/*}" "$selected"
    fi
    # Pin membership, not manifest order. Revalidate on every launch, including
    # a respawn, and use the very same validated paths for the actual mounts.
    local current
    current=$(jq -cn --arg workspaces "$workspaces" --arg selected "$selected" \
        --arg context "$context" --arg network "$network" --args \
        '{ $workspaces, $selected, $context, $network, worktrees: ($ARGS.positional | sort) }' "${trees[@]}")
    if [[ $mode == --describe ]]; then printf '%s\n' "$current"; return; fi
    [[ $current == "$scope" ]] || die 'sandbox scope changed; recreate the Zipline session'
    case $mode in
        --manual)
            agent=pi
            args+=(--keep-cwd)
            # A member's ancestors don't include the context directory. Let Pi
            # read its instructions inside the sandbox, not in the host shell.
            if [[ -n $context && $(pwd -P) != "$context" ]]; then
                local arg include=true
                for arg in "$@"; do
                    case $arg in -nc|--no-context-files) include=false ;; esac
                done
                if [[ $include == true ]]; then set -- --append-system-prompt "$context/AGENTS.md" "$@"; fi
            fi ;;
        --agent) agent=$1; shift ;;
        *) die 'invalid sandbox launch mode' ;;
    esac
    if [[ $agent == pi ]]; then
        args+=(--broker)
        export ZIPLINE_UNREAD=1
    fi
    exec "$lib/../../scripts/sandbox" "${args[@]}" -- "$agent" "$@"
}

# Zipline creates direct children; never turn a symlink, ../ or a stale
# repo_root/worktree pair into an unrelated filesystem grant.
require_direct_child() {
    local path=$1 parent=$2
    [[ ${path%/*} == "$parent" && $path != *[[:cntrl:]]* ]] ||
        die "not a direct child of $parent: $path"
    [[ -d $path && -O $path && $(realpath -e -- "$path") == "$path" ]] ||
        die "unsafe workspace path: $path"
}

grant_worktree() {
    local root=$1 tree=$2
    require_direct_child "$root" "$workspaces"
    require_direct_child "$tree" "$root"
    trees+=("$tree")
    args+=(--worktree "$tree")
}

context_entries() {
    local manifest=$context/.zipline.json
    [[ ! -L $manifest && -O $manifest ]] || die 'unsafe sandbox manifest'
    is_context_dir "$context" || die 'invalid sandbox context'

    # One tab-separated pair per line. Reject control characters rather than
    # letting a path introduce a new field or a second grant.
    jq -ers '
        def safe_path: all(explode[]; . >= 32 and . != 127);
        if length != 1 then error("expected one manifest") else .[0].repos end
        | if length == 0 then error("empty context") else .[] end
        | [.repo_root, .worktree_dir]
        | if all(.[]; safe_path) then join("\t") else error("invalid path") end
    ' "$manifest"
}

grant_context() {
    local entries root tree matched=false
    require_direct_child "$context" "$workspaces"
    # Finish parsing before granting anything. A failed jq pipeline must not
    # silently start a session with only the first few repositories.
    entries=$(context_entries) || die 'cannot determine sandbox grants'
    args+=(--context "$context")
    while IFS=$'\t' read -r root tree; do
        grant_worktree "$root" "$tree"
        if [[ $tree == "$selected" ]]; then matched=true; fi
    done <<< "$entries"
    [[ $selected == "$context" || $matched == true ]] || die 'selected worktree no longer belongs to context'
}

main "$@"
