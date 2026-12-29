#!/usr/bin/bash -p
# Trusted tmux entry point. No session lookup or validation failure can launch
# a host shell. The VM owns all workspace processes, including Docker and Pi.
set -euo pipefail
export PATH=/usr/bin LC_ALL=C
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
source "$lib/core.sh"
source "$lib/context.sh"

require_child() {
    [[ ${1%/*} == "$2" && $1 != *[[:cntrl:]]* && -d $1 && -O $1 && $(realpath -e -- "$1") == "$1" ]] ||
        die "unsafe workspace path: $1"
}

describe() {
    local workspaces=$1 selected=$2 context=$3 kind=${4:-repository} policy=${5:-null}
    local root tree entries matched=false
    local -a trees=()
    case $kind in
        directory)
            [[ -z $context && $selected == "$HOME/"* && $selected != *[[:cntrl:]]* && -d $selected && -O $selected && $(realpath -e -- "$selected") == "$selected" ]] || die 'invalid directory scope'
            jq -e '.class == "development" and .access == "read-write" and (.agent == "on" or .agent == "off")' <<<"$policy" >/dev/null || die 'invalid directory policy' ;;
        repository)
            if [[ -n $context ]]; then
                require_child "$context" "$workspaces"
                entries=$(context_entries "$workspaces" "$context") || die 'cannot determine sandbox grants'
                while IFS=$'\t' read -r root tree; do
                    trees+=("$tree")
                    if [[ $tree == "$selected" ]]; then matched=true; fi
                done <<<"$entries"
                [[ $selected == "$context" || $matched == true ]] || die 'selected worktree no longer belongs to context'
            else
                root=${selected%/*}
                require_child "$root" "$workspaces"
                require_child "$selected" "$root"
                trees+=("$selected")
            fi ;;
        *) die 'invalid sandbox scope kind' ;;
    esac
    jq -cn --arg workspaces "$workspaces" --arg selected "$selected" --arg context "$context" \
        --arg kind "$kind" --argjson policy "$policy" --args '
        {$workspaces, $selected, $context, worktrees: ($ARGS.positional | sort), backend:"vm"}
        | if $kind == "directory" then .kind = $kind | .policy = $policy else . end' "${trees[@]}"
}

mode=${1:?missing launch mode}
shift
case $mode in
    --describe) describe "$@"; exit ;;
    --session-shell|--session-editor|--session-agent) mode=--${mode#--session-} ;;
    --pi-window) mode=--agent; set -- pi ;;
    *) die 'invalid VM launch mode' ;;
esac
[[ -n ${ZIPLINE_SCOPE_ID:-} ]] || die 'missing pinned sandbox policy'
record=$(tmux display-message -pt "${TMUX_PANE:?}" '#{@zipline-workspace}:#{@zipline-sandbox}') || die 'cannot read sandbox scope'
[[ $record == 1:* ]] || die 'missing sandbox workspace marker'
scope=${record#*:}
digest=$(printf %s "$scope" | sha256sum)
[[ ${digest%% *} == "$ZIPLINE_SCOPE_ID" ]] || die 'sandbox scope changed; recreate the Zipline session'
# Normalize the retired fixed network field only after verifying the original
# pin, so panes can still attach to a VM already running during the upgrade.
fields=$(jq -er 'select(.backend == "vm" and (.network // "none") == "none") |
    [.workspaces, .selected, .context, (.kind // "repository"), (.policy | tojson)] |
    select(all(.[]; type == "string" and all(explode[]; . >= 32 and . != 127))) | .[]' <<<"$scope") || die 'invalid VM session metadata'
mapfile -t args <<<"$fields"
current=$(describe "${args[@]}")
[[ $current == "$(jq -c 'del(.network)' <<<"$scope")" ]] || die 'sandbox scope changed; recreate the Zipline session'
if [[ $mode == --agent ]]; then
    if jq -e '.policy.agent == "off"' <<<"$scope" >/dev/null; then
        tmux display-message -t "$TMUX_PANE" 'Zipline: agent disabled for this directory session'
        exit 1
    fi
    if [[ $1 == pi ]]; then tmux set-option -pt "$TMUX_PANE" @zipline-pi 1; fi
fi
exec /usr/bin/bash -p "$lib/vm.sh" attach "$scope" "$mode" "$@"
