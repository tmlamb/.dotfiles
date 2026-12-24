#!/usr/bin/bash
# Check the installed editor and language server together, without network access.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tree=$(mktemp -d "$HOME/editor-test.XXXXXXXX")
state=$HOME/.local/state/sandbox/projects/$(printf %s "$tree" | sha256sum | cut -d' ' -f1)
[[ ! -e $state ]]
trap 'rm -rf -- "$tree" "$state"' EXIT
git init -q "$tree"
printf '%s\n' '{"compilerOptions":{"strict":true,"noEmit":true}}' >"$tree/tsconfig.json"
printf '%s\n' 'const answer: number = "wrong";' >"$tree/demo.ts"
# Keep the test driver in the temporary repository, not the host dotfiles mount.
cat >"$tree/check.lua" <<'LUA'
local function check()
  local function type_error()
    for _, diagnostic in ipairs(vim.diagnostic.get(0)) do
      if tonumber(diagnostic.code) == 2322 then return true end
    end
    return false
  end
  assert(vim.wait(12000, type_error, 50), 'No TypeScript assignment diagnostic (TS2322)')
  local client = assert(vim.lsp.get_clients({ bufnr = 0, name = 'ts_ls' })[1], 'ts_ls not attached')
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'const answer: number = 42;', 'answer.toF' })
  -- Wait for the server to see the new buffer before requesting completions.
  assert(vim.wait(5000, function() return not type_error() end, 50), 'Stale diagnostic after fix')
  local result = client:request_sync('textDocument/completion', {
    textDocument = vim.lsp.util.make_text_document_params(),
    position = { line = 1, character = 10 },
  }, 5000, 0)
  assert(result and result.result, 'No completion response')
  local found = false
  for _, item in ipairs(result.result.items or result.result) do
    if item.label == 'toFixed' then found = true end
  end
  assert(found, 'Missing number method completion')
  vim.api.nvim_buf_set_lines(0, 1, -1, false, {})
  vim.cmd('noautocmd write')
end
local ok, err = pcall(check)
if not ok then
  io.stderr:write(tostring(err), '\n')
  vim.cmd('cquit')
end
vim.cmd('qa!')
LUA
timeout 30 "$repo/bin/.local/scripts/sandbox" --workspace --repo "$tree" nvim --headless demo.ts -c 'luafile check.lua'
grep -Fxq 'const answer: number = 42;' "$tree/demo.ts"
