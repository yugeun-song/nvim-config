-- The places in clangd's answers, and whether a name stands at one.
local M = {}

local SOURCE_EXTENSIONS =
  { c = true, cc = true, cpp = true, cxx = true, ["c++"] = true, cu = true, m = true, mm = true }

-- Whether a file is compiled by what includes it and not by itself.
---@param path string
---@return boolean
function M.in_header(path)
  return not SOURCE_EXTENSIONS[(path:match("%.([^./\\]+)$") or ""):lower()]
end

-- The URI and the range of an answer's entry: a Location, a LocationLink, a symbol or a call.
---@param entry table
---@return string? uri
---@return lsp.Range? range
function M.of(entry)
  local holder = entry.location or entry.from or entry.to or entry

  return holder.uri or holder.targetUri, holder.targetSelectionRange or holder.selectionRange or holder.range
end

-- A Location or a LocationLink, at another range of its file.
---@param entry table
---@param range lsp.Range
---@return table
function M.moved(entry, range)
  local moved = vim.deepcopy(entry)

  for _, key in ipairs(entry.targetUri and { "targetRange", "targetSelectionRange" } or { "range" }) do
    moved[key] = range
  end

  return moved
end

-- Whether a range is the file itself, which an #include names: an empty one at the start.
---@param range lsp.Range
---@return boolean
function M.names_file(range)
  local first, last = range.start, range["end"]

  return first.line == 0 and first.character == 0 and last.line == 0 and last.character == 0
end

-- The identifier at a position of a buffer.
---@param buf integer
---@param position lsp.Position
---@param encoding string
---@return string?
function M.name_at(buf, position, encoding)
  local line = vim.api.nvim_buf_get_lines(buf, position.line, position.line + 1, false)[1] or ""
  local column = vim.str_byteindex(line, encoding, position.character, false) + 1
  local first, last = line:find("[%a_][%w_]*")

  while first and last + 1 < column do
    first, last = line:find("[%a_][%w_]*", last + 1)
  end

  return first and first <= column and line:sub(first, last) or nil
end

-- Whether a name stands at a position of a file's lines.
---@param lines string[]
---@param position lsp.Position
---@param name string
---@param encoding string
---@return boolean
function M.holds(lines, position, name, encoding)
  local line = lines[position.line + 1]

  if not line then
    return false
  end

  local column = vim.str_byteindex(line, encoding, position.character, false)

  return line:sub(column + 1, column + #name) == name and not line:find("^[%w_]", column + #name + 1)
end

-- The range nearest to a line.
---@param ranges lsp.Range[]
---@param line integer
---@return lsp.Range?
function M.nearest(ranges, line)
  local best

  for _, range in ipairs(ranges) do
    if not best or math.abs(range.start.line - line) < math.abs(best.start.line - line) then
      best = range
    end
  end

  return best
end

-- Where lines #define a name: clangd lists no macro among a file's symbols.
---@param lines string[]
---@param name string
---@param encoding string
---@return lsp.Range?
function M.macro(lines, name, encoding)
  for i, line in ipairs(lines) do
    local _, before = line:find("^%s*#%s*define%s+%f[%a_]")

    if before and line:match("^[%w_]+", before + 1) == name then
      local character = vim.str_utfindex(line, encoding, before, false)

      return {
        start = { line = i - 1, character = character },
        ["end"] = { line = i - 1, character = character + #name },
      }
    end
  end
end

return M
