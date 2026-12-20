-- Which lines of C and C++ define a name at file scope, read as text, and which files of a project define or hold one:
-- for assembler, whose names no language server follows into C, and for clangd when a file it knows is gone
-- (clangd_answers/).
local compare_paths = require("features.util.compare_paths")
local indexes = require("features.lang.c.symbol_indexes")
local source_file = require("features.util.source_file")

local M = {}

-- The longest parameter list read to tell a definition from a prototype.
local MAX_PARAMETER_LINES = 30

-- What may stand before a name without giving it a type or a value of its own.
local STATEMENTS = {
  typedef = true,
  ["return"] = true,
  ["else"] = true,
  ["goto"] = true,
  case = true,
  sizeof = true,
  using = true,
  namespace = true,
}

local TAG_KEYWORDS = { struct = true, union = true, enum = true }

local QUALIFIERS = { static = true, extern = true, inline = true, const = true, volatile = true, register = true }

-- ctags' kinds of what another file cannot name: prototypes, extern declarations, members, parameters and locals.
local LOCAL_KINDS = { p = true, x = true, m = true, z = true, l = true, L = true, D = true }

---@class symbol_scope names that other files cannot use count too
---@field static boolean? one declared static
---@field member boolean? a class's, Class::name

-- The role of a declared name: its type before it, and what a declaration has after its name.
local function declared_role(lines, lnum, first, last, also)
  local line = lines[lnum]
  local after = line:sub(last + 1)
  local is_function = after:find("^%s*%(") ~= nil

  -- A name may start its own line, below its type.
  local starts_line = first == 1 and (is_function or after:find("^%s*[=;%[]") ~= nil)
  local specifiers = first > 1 and line:sub(1, first - 1) or starts_line and lines[lnum - 1] or ""
  local is_member = false

  specifiers = specifiers:gsub('^extern%s+"C"%s*', ""):gsub("%b()", "")
  if also.member then
    local classes

    specifiers, classes = specifiers:gsub("%b<>", ""):gsub("[&~]", ""):gsub("[%a_][%w_]*%s*::%s*", "")
    is_member = classes > 0 and specifiers == ""
  end

  local words, has_type = {}, false

  for word in specifiers:gmatch("[%a_][%w_]*") do
    words[#words + 1], words[word] = word, true
    has_type = has_type or not QUALIFIERS[word]
    if STATEMENTS[word] then
      return nil
    end
  end

  if
    not (is_member or specifiers:find("^[%a_][%w_%s*]*$"))
    or TAG_KEYWORDS[words[#words]]
    or (words.static and not also.static)
  then
    return nil
  elseif not is_function then
    -- const name other: the word is the type.
    local is_type = not has_type and after:find("^[%s*]*[%a_]") ~= nil

    return not is_member and not is_type and (words.extern and "declaration" or "definition") or nil
  end

  -- A prototype ends at a semicolon, a definition opens a body.
  for i = lnum, math.min(lnum + MAX_PARAMETER_LINES, #lines) do
    local mark = (i == lnum and after or lines[i]):match("[;{]")

    if mark then
      return mark == "{" and "definition" or "declaration"
    end
  end
end

-- The role of a name that a macro is called with at file scope, over several lines at times:
-- DEFINE_PER_CPU(type,
--                name);
local function called_role(lines, lnum, first, last, also)
  local line = lines[lnum]

  if not line:find("^%s*[,)%[]", last + 1) then
    return nil
  end

  for top = lnum, math.max(lnum - MAX_PARAMETER_LINES, 1), -1 do
    local words, macro = lines[top]:match("^([%a_][%w_%s]-)%f[%w_]([%w_]+)%s*%(")

    if not macro then
      words, macro = "", lines[top]:match("^([%a_][%w_]*)%s*%(")
    end

    if macro then
      local text = table.concat(lines, "\n", top, math.min(lnum + MAX_PARAMETER_LINES, #lines))
      local before = table.concat(lines, "\n", top, lnum):sub(1, -(#line - first + 2))
      local arguments = before:match("%((.*)$")

      -- Macros by their capitals; and the word inside the parentheses.
      if not macro:find("^_*%u[%u%d_]*$") or not arguments or not before:gsub("%b()", ""):find("(", 1, true) then
        return nil
      elseif words:find("%f[%w_]static%f[^%w_]") and not also.static then
        return nil
      elseif arguments:find("^%s*$") and text:find("^[^(]*%b()%s*{") then
        return "definition"
      end

      return macro:find("DEFINE", 1, true) and "made" or "mentioned"
    elseif lines[top]:find("^%S") or (top < lnum and lines[top]:find("^%s*$")) then
      return nil
    end
  end
end

-- What line LNUM of C or C++ says of a name at file scope: "definition" (a function with its body, a variable), "made"
-- by a macro that is called to define it (DEFINE_PER_CPU(type, name)), "mentioned" in any other macro's call
-- (EXPORT_SYMBOL(name)), or "declaration" (a prototype, extern). nil for a use, and for a name that other files cannot
-- use unless ALSO counts it.
---@param lines string[]
---@param lnum integer
---@param pattern string finds the name as a whole word
---@param also symbol_scope
---@return "definition"|"made"|"mentioned"|"declaration"|nil
function M.role(lines, lnum, pattern, also)
  local line = lines[lnum] or ""
  local first, last = line:find(pattern)

  -- A directive, and the lines that go on with one, are nothing at file scope.
  while first and not line:find("^%s*#") and not (lines[lnum - 1] or ""):find("\\%s*$") do
    local role = declared_role(lines, lnum, first, last, also) or called_role(lines, lnum, first, last, also)

    if role then
      return role
    end

    first, last = line:find(pattern, last + 1)
  end

  return nil
end

-- Whether a line marks what it defines as weak (__weak, SYM_FUNC_START_WEAK): it gives way to another definition.
---@param line string
---@return boolean
function M.is_weak(line)
  return line:lower():find("%f[%a]weak%f[%A]") ~= nil
end

-- Whether line LNUM defines the name at file scope: a function or a variable.
---@param lines string[]
---@param lnum integer
---@param pattern string
---@param also symbol_scope
---@return boolean
function M.is_definition(lines, lnum, pattern, also)
  return M.role(lines, lnum, pattern, also) == "definition"
end

local function files_of(hits)
  local paths, seen = {}, {}

  for _, hit in ipairs(hits) do
    if not seen[hit.filename] then
      seen[hit.filename] = true
      paths[#paths + 1] = hit.filename
    end
  end

  return paths
end

-- done(paths): the files of the buffer's project that define WORD now, the nearest first: those its indexes name, else
-- those where ripgrep finds a line that does.
---@param buf integer
---@param word string
---@param done fun(paths: string[])
function M.defining_files(buf, word, done)
  local file = vim.api.nvim_buf_get_name(buf)
  local index = indexes.index(file)
  local hits = indexes.tags(buf, word, function(tag)
    return not LOCAL_KINDS[tag.kind]
  end)

  if index then
    vim.list_extend(hits, index.definitions(word))
  end

  if #hits > 0 then
    return done(compare_paths.nearest_first(files_of(hits), file))
  end

  indexes.lines_with(buf, word, function(found)
    local pattern, read = "%f[%w_]" .. vim.pesc(word) .. "%f[^%w_]", {}

    local defining = vim.tbl_filter(function(hit)
      read[hit.filename] = read[hit.filename] or source_file.lines(hit.filename) or {}

      return M.is_definition(read[hit.filename], hit.lnum, pattern, { static = true, member = true })
    end, found)

    done(compare_paths.nearest_first(files_of(defining), file))
  end)
end

-- done(paths): the files of the buffer's project that hold WORD now, the last written first.
---@param buf integer
---@param word string
---@param done fun(paths: string[])
function M.files_with(buf, word, done)
  indexes.lines_with(buf, word, function(hits)
    local paths, written = files_of(hits), {}

    for _, path in ipairs(paths) do
      local stat = source_file.stat(path)

      written[path] = stat and stat.mtime.sec + stat.mtime.nsec / 1e9 or 0
    end

    table.sort(paths, function(a, b)
      return written[a] > written[b]
    end)

    done(paths)
  end)
end

return M
