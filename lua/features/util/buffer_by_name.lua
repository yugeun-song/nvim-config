-- The buffer whose name is a path, compared as a name. vim.fn.bufnr(name) reads it as a file pattern (k[1].cu, k?.cu
-- and k*.cu all find k1.cu), so a debugger's frame or a language server's URI could pick another buffer.
local key = require("features.util.compare_paths").key

local M = {}

---@param path string an absolute path
---@return integer? buf
function M.find(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end

  local want = key(path)

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)

    if name ~= "" and key(name) == want then
      return buf
    end
  end

  -- The same file by another spelling: a junction or symlink on the way, or Windows' 8.3 short name (%TEMP% is one
  -- here). Each loaded buffer's file is resolved only then.
  local real = vim.uv.fs_realpath(path)

  if not real then
    return nil
  end

  want = key(real)

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    local resolved = name ~= "" and vim.api.nvim_buf_is_loaded(buf) and vim.uv.fs_realpath(name)

    if resolved and key(resolved) == want then
      return buf
    end
  end

  return nil
end

return M
