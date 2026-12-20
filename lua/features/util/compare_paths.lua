-- Paths compared as names: the same file or not, and which of several is nearest to a file in its tree.
local M = {}

-- File names compare without case where the file system does.
local FOLD = vim.fn.has("win32") == 1 or vim.fn.has("mac") == 1

-- One form for the paths that buffers, indexes, debuggers and language servers give: absolute, with "/" on Windows too.
---@param path string
---@return string
function M.key(path)
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"), { expand_env = false })

  return FOLD and path:lower() or path
end

-- M.key for a search's hits, which name the same files again and again.
---@return fun(path: string): string
function M.remembering_key()
  local keys = {}

  return function(path)
    keys[path] = keys[path] or M.key(path)

    return keys[path]
  end
end

local function shared_directories(a, b)
  local shared = 0

  for at = 1, math.min(#a, #b) do
    if a:byte(at) ~= b:byte(at) then
      break
    elseif a:sub(at, at) == "/" then
      shared = shared + 1
    end
  end

  return shared
end

-- Sorts ITEMS in place: those that share the most directories with FILE first, those as near in the order they came.
---@generic T
---@param items T[]
---@param file string
---@param path_of (fun(item: T): string)? the items are paths themselves without it
---@return T[]
function M.nearest_first(items, file, path_of)
  local home, shared, places = M.key(file), {}, {}

  for i, item in ipairs(items) do
    local path = path_of and path_of(item) or item

    shared[path] = shared[path] or shared_directories(M.key(path), home)
    places[item] = { shared[path], i }
  end

  table.sort(items, function(a, b)
    local of_a, of_b = places[a], places[b]

    if of_a[1] ~= of_b[1] then
      return of_a[1] > of_b[1]
    end

    return of_a[2] < of_b[2]
  end)

  return items
end

return M
