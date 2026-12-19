-- Neovim's URI functions, named as vim.uri names them since 0.13. Neovim 0.12 has them only under their old names,
-- which 0.13 deprecates.
local M = {}

if vim.uri then
  M.from_buf, M.from_fname, M.to_fname = vim.uri.from_buf, vim.uri.from_fname, vim.uri.to_fname
else
  ---@diagnostic disable-next-line: deprecated
  M.from_buf, M.from_fname, M.to_fname = vim.uri_from_bufnr, vim.uri_from_fname, vim.uri_to_fname
end

return M
