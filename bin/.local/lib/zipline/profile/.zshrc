# Guest-only entry point. Never source the workstation login profile.
export EDITOR=nvim XDG_CACHE_HOME=$HOME/.cache
typeset -U path
path=(/opt/workspace/tools/bin $path)
typeset -g POWERLEVEL9K_INSTANT_PROMPT=off
typeset -g POWERLEVEL9K_DISABLE_GITSTATUS=true POWERLEVEL9K_DISABLE_CONFIGURATION_WIZARD=true
DISABLE_AUTO_UPDATE=true
source /opt/workspace/zshrc
# After the startup editor exits, keep its pane labeled as a shell even when
# Oh My Zsh would replace the idle title with a command line.
autoload -Uz add-zsh-hook
_zipline_shell_title() { print -n '\e]2;zipline-zsh\a' }
add-zsh-hook precmd _zipline_shell_title
add-zsh-hook preexec _zipline_shell_title
unset USE_GKE_GCLOUD_AUTH_PLUGIN
HISTFILE=$HOME/.zsh_history
HISTSIZE=50000
SAVEHIST=50000
setopt append_history share_history
alias vi=nvim
