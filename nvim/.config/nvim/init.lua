if vim.env.ZIPLINE_VM == '1' then
  local copy = { '/usr/bin/curl', '-qfsS', '--noproxy', '*', '--max-time', '4',
    '--data-binary', '@-', 'http://clipboard.internal/copy' }
  local function no_paste()
    vim.notify('Use Ctrl+Shift+V in insert mode to paste from the host', vim.log.levels.WARN)
    return { {}, 'v' }
  end
  vim.g.clipboard = {
    name = 'Zipline (write only)',
    copy = { ['+'] = copy, ['*'] = copy },
    paste = { ['+'] = no_paste, ['*'] = no_paste },
    cache_enabled = 0,
  }
end

require("tom")

if vim.env.XDG_CONFIG_HOME ~= '/opt/workspace' then
  if vim.env.TMUX_PANE then
    local check = vim.system({ '/usr/bin/python3', '-ISB', vim.env.HOME .. '/.local/lib/zipline/status.py' }):wait()
    if check.code == 0 then return end
  end
  local function highlight_host()
    vim.api.nvim_set_hl(0, 'ZiplineHost', { fg = '#f7768e', ctermfg = 1, bold = true })
  end
  highlight_host()
  vim.api.nvim_create_autocmd('ColorScheme', { callback = highlight_host })
  vim.opt.statusline = '%#ZiplineHost#🔴 Host%* %f %m%r%=%l:%c '
end
