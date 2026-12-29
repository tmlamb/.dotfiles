# Use the host's actual prompt, not a second theme maintained for the VM.
if [[ -s /opt/workspace/host-p10k.zsh ]]; then
  source /opt/workspace/host-p10k.zsh
else
  typeset -ga POWERLEVEL9K_LEFT_PROMPT_ELEMENTS=(dir vcs prompt_char)
  typeset -ga POWERLEVEL9K_RIGHT_PROMPT_ELEMENTS=(command_execution_time)
fi

# Apply guest settings after the wizard config resets POWERLEVEL9K_*.
typeset -g POWERLEVEL9K_INSTANT_PROMPT=off
typeset -g POWERLEVEL9K_DISABLE_GITSTATUS=true POWERLEVEL9K_DISABLE_CONFIGURATION_WIZARD=true
# Show repo/subdir for registered worktrees. The VCS segment shows the
# branch separately. Keep the theme's normal directory display everywhere else.
if [[ -n ${ZIPLINE_WORKTREES:-} ]]; then
  function _zipline_prompt_path() {
    local tree label
    typeset -g _zipline_dir=''
    for tree in "${(@f)ZIPLINE_WORKTREES}"; do
      if [[ $PWD == "$tree" || $PWD == "$tree/"* ]]; then
        label=${tree:h:t}${PWD#"$tree"}
        _zipline_dir=${(V)label//\%/%%}
        break
      fi
    done
  }
  autoload -Uz add-zsh-hook
  add-zsh-hook chpwd _zipline_prompt_path
  _zipline_prompt_path
  typeset -g POWERLEVEL9K_DIR_CONTENT_EXPANSION='${_zipline_dir:-$P9K_CONTENT}'
fi
# The guest shell is always root. Honor the normal local context visibility
# instead of adding a permanent root@(none) to the right prompt.
if (( ${+POWERLEVEL9K_CONTEXT_DEFAULT_CONTENT_EXPANSION} )); then
  typeset -g POWERLEVEL9K_CONTEXT_ROOT_CONTENT_EXPANSION=$POWERLEVEL9K_CONTEXT_DEFAULT_CONTENT_EXPANSION
fi
p10k reload
