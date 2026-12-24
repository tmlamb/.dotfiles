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
