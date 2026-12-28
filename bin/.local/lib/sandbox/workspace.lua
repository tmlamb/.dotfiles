-- Never ask the terminal to read the system clipboard. Paste via Ghostty.
if vim.fn.filereadable('/opt/workspace/clipboard.py') == 1 then
  local copy = { '/usr/bin/python3', '-ISB', '/opt/workspace/clipboard.py' }
  local function no_paste()
    vim.notify('Use terminal paste (Ctrl+Shift+V) in this workspace', vim.log.levels.WARN)
    return { {}, 'v' }
  end
  vim.g.clipboard = {
    name = 'Workspace (write only)',
    copy = { ['+'] = copy, ['*'] = copy },
    paste = { ['+'] = no_paste, ['*'] = no_paste },
    cache_enabled = 0,
  }
end

-- The launcher mounts the personal config and installed tools read-only.
if vim.fn.filereadable('/opt/workspace/personal.lua') == 1 then
  dofile('/opt/workspace/personal.lua')
else
  vim.opt.number = true
  vim.opt.relativenumber = true
  vim.opt.tabstop = 2
  vim.opt.shiftwidth = 2
  vim.opt.expandtab = true
  vim.opt.undofile = true
end
-- Fugitive delegates :GBrowse (but not :GBrowse!) to :Browse.
if vim.fn.filereadable('/opt/workspace/github.py') == 1 then
  vim.api.nvim_create_user_command('Browse', function(opts)
    vim.system({ '/usr/bin/python3', '-ISB', '/opt/workspace/github.py' }, { stdin = opts.args },
      vim.schedule_wrap(function(result)
        if result.code ~= 0 then
          vim.notify('Could not open GitHub link: ' .. opts.args, vim.log.levels.ERROR)
        end
      end))
  end, { nargs = 1 })
end
vim.opt.exrc = false
vim.opt.modeline = false
if vim.env.ZIPLINE_TMUX_STATUS == '1' then return end
local offline = vim.env.ZIPLINE_SANDBOX_NETWORK == 'none'
local function highlight_network()
  vim.api.nvim_set_hl(0, 'WorkspaceNetwork', {
    fg = offline and '#9ece6a' or '#f6c177',
    ctermfg = offline and 2 or 3,
    bold = true,
  })
end
highlight_network()
vim.api.nvim_create_autocmd('ColorScheme', { callback = highlight_network })
vim.opt.statusline = '%#WorkspaceNetwork#' .. (offline and '🔒 Restricted' or '🌐 Networked') .. '%* %f %m%r%=%l:%c '
