# Interactive shells only. Look up the calling pane, not the focused client.
pi() {
    if [[ -z ${TMUX:-} ]]; then
        command pi "$@"
        return
    fi
    local record scope
    if [[ -z ${TMUX_PANE:-} ]] ||
        ! record=$(/usr/bin/tmux display-message -pt "$TMUX_PANE" '#{pane_id}:#{@zipline-sandbox}') ||
        [[ $record != "$TMUX_PANE:"* ]]; then
        print -u2 'zipline: cannot determine Pi sandbox policy for this pane'
        return 1
    fi
    scope=${record#*:}
    if [[ -z $scope ]]; then
        command pi "$@"
    else
        /usr/bin/bash -p "$HOME/.local/lib/zipline/sandbox-agent.sh" --manual "$scope" "$@"
    fi
}
