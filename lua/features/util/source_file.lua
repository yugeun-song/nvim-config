-- Source files read by the name that something else gave: an index (cscope.out, GTAGS, tags) or a language server. An
-- index of an untrusted repository can name anything, so only a regular file no larger than any source is read: a pipe or
-- a device never ends. One of no size is empty; procfs gives that size to files that read until memory runs out.
local M = {}

local IS_WINDOWS = vim.fn.has("win32") == 1
local MAX_BYTES = 16 * 1024 * 1024

-- Asking Windows for a share sends this user's credentials to it.
---@param path string
---@return boolean
function M.is_share(path)
  return IS_WINDOWS and path:find("^[/\\][/\\]") ~= nil
end

---@param path string
---@return uv.fs_stat.result? stat nil when no regular file has this path
function M.stat(path)
  local stat = not M.is_share(path) and vim.uv.fs_stat(path)

  return stat and stat.type == "file" and stat or nil
end

---@param path string
---@return string? text nil when there is no file, or none to read
function M.text(path)
  local stat = M.stat(path)

  if not stat or stat.size > MAX_BYTES then
    return nil
  elseif stat.size == 0 then
    return ""
  end

  local file = io.open(path, "rb")
  local text = file and file:read("*a")

  if file then
    file:close()
  end

  return text
end

---@param path string
---@param last integer? read no further than this line
---@return string[]? lines nil when there is no file, or none to read
function M.lines(path, last)
  local stat = M.stat(path)
  local was_read, lines

  if not stat or stat.size > MAX_BYTES then
    return nil
  elseif stat.size == 0 then
    return {}
  elseif last then
    was_read, lines = pcall(vim.fn.readfile, path, "", last)
  else
    -- readfile() takes a limit of nil for 0.
    was_read, lines = pcall(vim.fn.readfile, path)
  end

  if not was_read then
    return nil
  end

  -- readfile() leaves the carriage return of a Windows line end.
  if (lines[1] or ""):find("\r$") then
    for lnum, line in ipairs(lines) do
      lines[lnum] = line:gsub("\r$", "")
    end
  end

  return lines
end

return M
