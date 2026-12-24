local workspace = vim.env.XDG_CONFIG_HOME == '/opt/workspace'
local root = workspace and '/opt/workspace/lazy' or vim.fn.stdpath('data') .. '/lazy'
local lazypath = root .. '/lazy.nvim'
if not workspace and not vim.loop.fs_stat(lazypath) then
  vim.fn.system({
    "git",
    "clone",
    "--filter=blob:none",
    "https://github.com/folke/lazy.nvim.git",
    "--branch=stable", -- latest stable release
    lazypath,
  })
end
vim.opt.rtp:prepend(lazypath)

require("lazy").setup({
  root = root,
  install = { missing = not workspace },
  local_spec = not workspace,
  -- Context editors can start concurrently against a cold shared cache.
  performance = { cache = { enabled = not workspace } },
  spec = "tom.lazy",
  change_detection = { notify = false }
})
