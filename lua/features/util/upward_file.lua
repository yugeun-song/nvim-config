-- The nearest file of a name in a directory or above it. A symbolic link counts as the file it names: builds and
-- checkouts link compile databases, cscope.out, GTAGS and .clang-format into a source tree. Since Neovim 0.13
-- vim.fs.find() gives such a link the type "link" unless follow is set, so type = "file" alone passes it over.
local M = {}

local function find(names, dir, limit)
  return (vim.fs.find(names, { upward = true, path = dir, type = "file", follow = true, limit = limit }))
end

---@param names string|string[]
---@param dir string
---@return string?
function M.nearest(names, dir)
  return find(names, dir, 1)[1]
end

-- All of them, the nearest first.
---@param names string|string[]
---@param dir string
---@return string[]
function M.all(names, dir)
  return find(names, dir, math.huge)
end

return M
