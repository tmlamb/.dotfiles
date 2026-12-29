-- Run with nvim -u NONE -l in the disposable builder. Use the same grammar
-- definitions and revisions as the locked plugin, never host native code.
local plugin = vim.fn.getcwd() .. '/lazy/nvim-treesitter'
vim.opt.runtimepath:prepend(plugin)
local configs = require('nvim-treesitter.parsers').get_parser_configs()
local pins = vim.json.decode(table.concat(vim.fn.readfile(plugin .. '/lockfile.json'), '\n'))
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
local function run(args, cwd)
  local result = vim.system(args, { cwd = cwd }):wait()
  assert(result.code == 0, table.concat(args, ' ') .. ': ' .. result.stderr)
end

for _, lang in ipairs(vim.fn.readfile('parsers.txt')) do
  assert(lang:match('^[%w_]+$') and configs[lang] and pins[lang], 'No pinned parser: ' .. lang)
  local info = configs[lang].install_info
  local rev = pins[lang].revision
  local repo = info.url:gsub('%.git$', '')
  local github = repo:match('^https://github.com/(.+)$')
  local url
  if github then
    url = 'https://codeload.github.com/' .. github .. '/tar.gz/' .. rev
  elseif repo:match('^https://gitlab.com/') then
    url = repo .. '/-/archive/' .. rev .. '/' .. repo:match('[^/]+$') .. '-' .. rev .. '.tar.gz'
  else
    error('Unsupported parser source: ' .. repo)
  end
  local src = tmp .. '/' .. rev
  if vim.fn.isdirectory(src) == 0 then
    vim.fn.mkdir(src)
    run({ 'curl', '--retry', '2', '-fsSL', url, '-o', tmp .. '/grammar.tar.gz' })
    run({ 'tar', '-xzf', tmp .. '/grammar.tar.gz', '--strip-components=1', '-C', src })
  end
  local out = vim.fn.getcwd() .. '/nvim/parser/' .. lang .. '.so'
  local args = { 'cc', '-O2', '-fPIC', '-shared', '-Isrc', '-o', out }
  run(vim.list_extend(args, info.files), src .. '/' .. (info.location or '.'))
  assert(vim.treesitter.language.add(lang, { path = out }))
end
vim.fn.delete(tmp, 'rf')
