-- Which lines of the project that hold a name mean the one under the cursor. A program defines a name that its files
-- share once, and a static name, a label that is not exported and a macro belong to the file that defines them or to
-- those that include it. So a file that defines the name itself means another one, a source that is not compiled is no
-- part of the program, and C can only use a label through a declaration.
local compare_paths = require("features.util.compare_paths")
local indexes = require("features.lang.c.symbol_indexes")
local project_definitions = require("features.lang.asm.project_definitions")
local reader = require("features.lang.asm.statement_reader")
local source_file = require("features.util.source_file")
local source_text = require("features.lang.asm.source_text")
local steps = require("features.util.steps")
local symbol_search = require("features.lang.c.symbol_search")

local M = {}

-- So many files that include the buffer's are read for uses of a name that is only theirs.
local MAX_INCLUDING_FILES = 50

local function in_c(path)
  return not reader.in_assembler(path) and not reader.in_linker_script(path)
end

-- A line of code without its comments. Those that an earlier line opened show only in the file.
local function code_of(hit, starts_in_comment)
  local text = hit.text

  if starts_in_comment then
    text = text:match("%*/(.*)$") or ""
  end

  if reader.in_assembler(hit.filename) then
    return source_text.without_comments({ text })[1]
  elseif text:find("^%s*%*[%s/]") or text:find("^%s*%*$") then
    return ""
  end

  return (text:gsub("/%*.-%*/", " "):gsub("//.*$", ""):gsub("/%*.*$", ""))
end

-- What may stand before a name that is used; any other word is the type of one that is declared.
local BEFORE_USE = { ["return"] = true, ["else"] = true, ["goto"] = true, case = true, sizeof = true, ["do"] = true }

-- Whether an occurrence on a line can be a use of a symbol: no part of a file's name, no macro that shares the name
-- (#define name, #ifdef name), and in C no member (.name, ->name) and nothing that a block, a structure or a parameter
-- list declares under it (int name;).
local function names_symbol(line, first, last, is_c)
  local before, after = line:sub(1, first - 1), line:sub(last + 1)
  local directive = before:match("^%s*#%s*(%l+)")

  if directive then
    return directive == "define" and not before:find("^%s*#%s*define%s+$")
  elseif not is_c then
    return true
  elseif before:find("%->%s*$") or (before:find("%.%s*$") and not before:find("%.%.%.%s*$")) then
    return false
  end

  local _, quotes = before:gsub('"', "")
  local kind = quotes % 2 == 0 and before:match("([%a_][%w_]*)[%s%*]+$")
  local is_inner = before:find("^%s") or before:find("[({]")

  return not (
    kind
    and is_inner
    and not BEFORE_USE[kind]
    and not before:find("%f[%w_]extern%f[^%w_]")
    and after:find("^%s*[;,=%[:)]")
  )
end

-- Whether an occurrence calls a .macro, or is in the line that defines it. In C that is in an asm statement's string.
local function names_macro(line, first, _, is_c)
  local before = line:sub(1, first - 1)
  local _, quotes = before:gsub('"', "")
  local statement = reader.statement_before(before)

  return statement:find("^%s*%.macro%s+$") ~= nil
    or statement:find("^%s*%.purgem%s+$") ~= nil
    or (statement:find("^%s*$") ~= nil and (not is_c or quotes % 2 == 1))
end

-- Whether an occurrence uses a #define: what asks for one with #if does too.
local function names_define(line, first, last, is_c)
  local directive = line:match("^%s*#%s*(%l+)")

  return directive ~= "include" and (directive ~= nil or names_symbol(line, first, last, is_c))
end

local NAMES = { symbol = names_symbol, macro = names_macro, define = names_define }

-- Whether a line uses the word for what the cursor is on.
local function is_use(hit, pattern, kind, starts_in_comment)
  local line, is_c = code_of(hit, starts_in_comment), in_c(hit.filename)
  local first, last = line:find(pattern)

  while first do
    if NAMES[kind](line, first, last, is_c) then
      return true
    end

    first, last = line:find(pattern, last + 1)
  end

  return false
end

-- A weak definition gives way to another one of the same program.
local function is_weak(hit)
  return symbol_search.is_weak(hit.text)
end

-- The files that define the word as something of their own, and whether C knows it by a declaration: in which files, or
-- everywhere once a header has one.
local function other_owners(at, hits, kind, homes, key, pace)
  local wanted = { symbols = kind == "symbol", macros = kind ~= "symbol", static = true }
  local role_of, owners = project_definitions.judge(at, wanted), {}
  local declared = { files = {}, by_header = false }

  for _, hit in ipairs(project_definitions.open(at, hits, pace)) do
    local role, file = role_of(hit), key(hit.filename)

    pace()
    if role == "declaration" or role == "mentioned" then
      declared.files[file] = true
      declared.by_header = declared.by_header or reader.in_header(hit.filename)
    elseif role and not homes[file] and not is_weak(hit) then
      owners[file] = true
    end
  end

  return owners, declared
end

-- The hits that mean the name under the cursor. KIND says what it is: a "symbol", a .macro ("macro") or a #define
-- ("define"). DEFINITIONS are the places that define it, as far as they are known.
---@param at asm_word
---@param hits table[]
---@param kind "symbol"|"macro"|"define"
---@param definitions table[]
---@param included included_files
---@param await await
---@return table[]
function M.among(at, hits, kind, definitions, included, await)
  local pattern, homes, is_assembler = reader.whole_word(at.word), {}, #definitions > 0
  local key, pace = compare_paths.remembering_key(), steps.pacer(await)

  for _, definition in ipairs(definitions) do
    homes[key(definition.filename)] = true
    is_assembler = is_assembler and reader.in_assembler(definition.filename)
  end

  hits = project_definitions.in_program(at, hits, included, pace, await)

  local owners, declared = other_owners(at, hits, kind, homes, key, pace)
  local needs_declaration = kind == "symbol" and is_assembler
  local in_comments = {}

  local function starts_in_comment(hit)
    local path = hit.filename

    -- cscope, which names the function, lists no comments.
    if hit.context then
      return false
    end

    in_comments[path] = in_comments[path] or source_text.rows_in_comments(source_file.text(path) or "")

    return in_comments[path][hit.lnum] == true
  end

  return indexes.in_order(vim.tbl_filter(function(hit)
    local file = key(hit.filename)

    pace()
    if owners[file] and not homes[file] then
      return false
    elseif needs_declaration and in_c(hit.filename) and not declared.by_header and not declared.files[file] then
      return false
    end

    return is_use(hit, pattern, kind, false) and is_use(hit, pattern, kind, starts_in_comment(hit))
  end, hits))
end

-- Where the files that include the buffer's use a name that only they can: the buffer's own label or variable.
---@param at asm_word
---@param await await
---@return table[]
function M.in_including_files(at, await)
  local file, pattern = at.source.file, reader.whole_word(at.word)
  local compiled = project_definitions.compiled({ { filename = file } }, await)

  -- What is compiled by itself is hardly ever included.
  if compiled and compiled[file] then
    return {}
  end

  local name = vim.fs.basename(file):gsub("[^%w_\128-\255-]", "\\%0")
  local including = await(function(done)
    local line = ('^\\s*[#.]\\s*include\\s*["<]([^">]*/)?%s[">]'):format(name)

    indexes.matches(at.source.buf, indexes.SOURCE_GLOBS, { "--", line }, done)
  end)

  local key, pace = compare_paths.remembering_key(), steps.pacer(await)
  local hits, seen = {}, { [key(file)] = true }

  for _, line in ipairs(vim.list_slice(indexes.in_order(including), 1, MAX_INCLUDING_FILES)) do
    local path = line.filename
    local lines = not seen[key(path)] and source_file.lines(path) or {}

    pace()
    seen[key(path)] = true
    for lnum, code in ipairs(source_text.without_comments(lines)) do
      if code:find(pattern) then
        hits[#hits + 1] = { filename = path, lnum = lnum, text = lines[lnum] }
      end
    end
  end

  return hits
end

return M
