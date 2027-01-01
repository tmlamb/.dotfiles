#!/usr/bin/bash -p
# No session lookup or validation failure can launch a host shell.
set -euo pipefail
export PATH=/usr/bin LC_ALL=C
lib=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
source "$lib/core.sh"
mode=${1:?missing launch mode}
shift
case $mode in
    --describe) zipline_query describe "$@"; exit ;;
    --session-shell|--session-editor|--session-agent|--session-lab) mode=--${mode#--session-} ;;
    --pi-window) mode=--agent; set -- pi ;;
    *) die 'invalid VM launch mode' ;;
esac
[[ -n ${ZIPLINE_SCOPE_ID:-} ]] || die 'missing pinned sandbox policy'
record=$(tmux display-message -pt "${TMUX_PANE:?}" '#{@zipline-workspace}:#{@zipline-sandbox}') || die 'cannot read sandbox scope'
[[ $record == 1:* ]] || die 'missing sandbox workspace marker'
scope=${record#*:}
digest=$(printf %s "$scope" | sha256sum)
[[ ${digest%% *} == "$ZIPLINE_SCOPE_ID" ]] || die 'sandbox scope changed; recreate the Zipline session'
# Normalize retired network defaults only after checking the pin.
fields=$(jq -er 'select(.backend == "vm" and (.network // "none") == "none") |
    [.workspaces, .selected, .context, (.kind // "repository"), (.policy | tojson), (.profile // "")] |
    select(all(.[]; type == "string" and all(explode[]; . >= 32 and . != 127))) | .[]' <<<"$scope") || die 'invalid VM session metadata'
mapfile -t args <<<"$fields"
current=$(zipline_query describe "${args[@]}")
[[ $current == "$(jq -c 'del(.network)' <<<"$scope")" ]] || die 'sandbox scope changed; recreate the Zipline session'
if [[ $mode == --agent ]]; then
    if jq -e '.policy.agent == "off"' <<<"$scope" >/dev/null; then
        tmux display-message -t "$TMUX_PANE" 'Zipline: agent disabled for this directory session'
        exit 1
    fi
    if [[ $1 == pi ]]; then tmux set-option -pt "$TMUX_PANE" @zipline-pi 1; fi
fi
exec /usr/bin/bash -p "$lib/vm.sh" attach "$scope" "$mode" "$@"
