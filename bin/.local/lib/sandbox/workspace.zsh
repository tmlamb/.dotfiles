# Only the reviewed interactive profile, never the host login environment.
# Don't let Oh My Zsh put full command lines in the terminal title.
DISABLE_AUTO_TITLE=true
if [[ $ZIPLINE_SANDBOX_NETWORK == none ]]; then
    workspace_color=green workspace_label='🔒 Restricted'
else
    workspace_color=yellow workspace_label='🌐 Networked'
fi
if [[ -r $ZDOTDIR/zshrc ]]; then
    export GITSTATUS_AUTO_INSTALL=0
    export GITSTATUS_CACHE_DIR=$ZDOTDIR/gitstatus
    [[ -x $GITSTATUS_CACHE_DIR/gitstatusd-linux-x86_64 ]] || typeset -g POWERLEVEL9K_DISABLE_GITSTATUS=true
    source $ZDOTDIR/zshrc
    if [[ $ZIPLINE_TMUX_STATUS != 1 ]]; then
        function prompt_workspace() {
            p10k segment -f "$workspace_color" -t "$workspace_label"
        }
        POWERLEVEL9K_LEFT_PROMPT_ELEMENTS=(workspace $POWERLEVEL9K_LEFT_PROMPT_ELEMENTS)
        p10k reload
    fi
elif [[ $ZIPLINE_TMUX_STATUS == 1 ]]; then
    PROMPT='%~ %# '
else
    PROMPT="%F{$workspace_color}$workspace_label%f %~ %# "
    setopt prompt_subst
fi
# Report the command, not arguments or working directory. No host socket.
if [[ $ZIPLINE_TMUX_STATUS == 1 ]]; then
    autoload -Uz add-zsh-hook
    _zipline_idle_title() { printf '\e]2;zipline-zsh\a' }
    _zipline_command_title() {
        local -a words=("${(@z)3}")
        local word name=zsh
        for word in "${words[@]}"; do
            [[ $word =~ '^[a-zA-Z_][a-zA-Z0-9_]*=' ]] && continue
            [[ ${word:t} =~ '^[a-zA-Z0-9_.+-]+$' ]] && name=${word:t}
            break
        done
        printf '\e]2;zipline-%s\a' "${name[1,32]}"
    }
    add-zsh-hook precmd _zipline_idle_title
    add-zsh-hook preexec _zipline_command_title
fi
HISTFILE=$HOME/.zsh_history
HISTSIZE=5000
SAVEHIST=5000
setopt append_history
alias vi=nvim
pi() {
    print -u2 'Press tmux prefix then Ctrl-p to open Pi in a new sandboxed window.'
    return 1
}
