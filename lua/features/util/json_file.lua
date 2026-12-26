-- A JSON file this configuration keeps for itself: a cache or a record that can be made again.
local M = {}

local uv = vim.uv

-- The table in the file, or nil when the file is missing or damaged. io and vim.json only: it is called in fast event
-- contexts too, where no Vimscript function may run.
function M.read(path)
  local f = io.open(path, "rb")

  if not f then
    return nil
  end

  local text = f:read("*a")

  f:close()

  local ok, data = pcall(vim.json.decode, text)

  return ok and type(data) == "table" and data or nil
end

-- Written beside the file and renamed over it, so another Neovim never reads half of it. A failed write is left out: the
-- file is made again another time.
function M.write(path, data)
  local tmp = ("%s.%d.tmp"):format(path, uv.os_getpid())

  vim.fn.mkdir(vim.fs.dirname(path), "p")
  if pcall(vim.fn.writefile, { vim.json.encode(data) }, tmp) and not uv.fs_rename(tmp, path) then
    os.remove(tmp)
  end
end

return M
