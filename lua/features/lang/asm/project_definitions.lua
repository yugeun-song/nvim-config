-- Where the rest of the project defines a name that an assembler file uses: a function or a variable of C, a label that
-- another assembler file exports, an assignment in a linker script; and a .macro or a #define, where nothing says which
-- files are included. tags, cscope.out and GTAGS are asked, and where they do not know it the files themselves. What a
-- line is to the name is read in its file, so that every index leads to the same answer.
local compare_paths = require("features.util.compare_paths")
local compile_commands = require("features.lang.c.compile_commands")
local indexes = require("features.lang.c.symbol_indexes")
local macro_calls = require("features.lang.asm.macro_calls")
local reader = require("features.lang.asm.statement_reader")
local source_file = require("features.util.source_file")
local source_text = require("features.lang.asm.source_text")
local steps = require("features.util.steps")
local symbol_search = require("features.lang.c.symbol_search")

local M = {}

-- Reading files to tell what their lines are stops after this long; the lines left do not count.
local READING_BUDGET_NS = 300 * 1e6

-- What a line can be to the name, the surest first (symbol_search.lua says it of C). A label that its own file does not
-- export is no other file's.
local ROLES = { "definition", "made", "mentioned", "declaration", "unexported" }

-- ctags' kinds of C names that assembler cannot use: types, enumerators, what lives in a function.
local C_ONLY_KINDS = { s = true, u = true, g = true, t = true, e = true, l = true, z = true, L = true, D = true }

-- Its kinds of functions and variables, which it knows in declarations that symbol_search.lua does not read.
local DEFINED_KINDS = { f = true, v = true }

local function path_of(hit)
  return hit.filename
end

-- What the name's tags and the project's index say of it, each hit that is said to define it marked so; and the index.
---@param at asm_word
---@return table[] hits
---@return symbol_index? index
function M.indexed(at)
  local index = indexes.index(at.source.file)
  local hits = indexes.tags(at.source.buf, at.word, function(tag, path)
    if at.in_comment and not at.wants_uses then
      return true
    elseif tag.struct or tag.union or tag.class then
      return false
    end

    -- A #define of a .c file is its own, and so is a static name.
    return reader.in_assembler(path)
      or not C_ONLY_KINDS[tag.kind] and (tag.static == 0 or (tag.kind == "d" and not path:find("%.c$")))
  end)

  vim.list_extend(hits, index and index.definitions(at.word) or {})
  hits = vim.tbl_map(function(hit)
    return vim.tbl_extend("force", hit, { is_definition = true })
  end, hits)

  return vim.list_extend(hits, index and index.uses(at.word) or {}), index
end

-- Whether the text that came with a hit leaves open what its line is. Most lines are uses inside a function: cscope
-- names the function, and other text keeps the line's indentation.
---@param hit table
---@param pattern string finds the name as a whole word
---@return boolean
local function is_open(hit, pattern)
  if hit.is_definition or not hit.text:find(pattern) then
    return hit.is_definition == true
  elseif reader.in_assembler(hit.filename) or reader.in_linker_script(hit.filename) then
    return not reader.only_used(hit.text, pattern)
  elseif hit.context then
    -- cscope takes a macro's call at file scope for a function at times.
    return hit.context == "<global>" or not hit.context:find("%l")
  end

  -- Besides what stands at the margin: an argument on a line of its own, and what a header defines for assembler.
  return hit.text:find("^%S") ~= nil
    or hit.text:find("^%s+" .. pattern .. "%s*[,)%[]") ~= nil
    or hit.text:find("^%s*%.%l") ~= nil
end

-- Whether an assembler file lets others use the name: by a directive, or by a macro as far as its call shows. Of a label
-- that a macro spells only a directive tells, since L(name): is most often a local one.
local function exports(code, pattern, is_wrapped)
  for _, line in ipairs(code) do
    local first, last = line:find(pattern)

    if
      first
      and (
        macro_calls.exports(reader.statement_before(line:sub(1, first - 1)))
        or not is_wrapped and reader.macro_around(line, first, last)
      )
    then
      return true
    end
  end

  return false
end

-- Whether the call on a line makes the word: the first one that may does, in a file that nowhere spells its definition.
-- Those below it, such as EXPORT_SYMBOL(word), only name it.
local function is_maker(code, lnum, pattern)
  for row, line in ipairs(code) do
    local first, last = line:find(pattern)

    if first and (reader.spelled(line, pattern) or (row < lnum and reader.may_make(line, first, last))) then
      return false
    end
  end

  return true
end

local function assembler_role(code, lnum, pattern, wanted)
  local line = code[lnum] or ""
  local first, last = line:find(pattern)

  while first do
    if reader.spelled_here(line, first, last) then
      if line:find("^%s*#") or line:sub(1, first - 1):find("%.macro%s+$") then
        return wanted.macros and "definition" or nil
      end

      local is_exported = wanted.symbols and exports(code, pattern, reader.wrapper(line, first, last) ~= nil)

      return is_exported and "definition" or wanted.symbols and "unexported" or nil
    elseif wanted.symbols and reader.may_make(line, first, last) then
      return is_maker(code, lnum, pattern) and "definition" or "mentioned"
    end

    first, last = line:find(pattern, last + 1)
  end

  return nil
end

-- Whether a line of a source file shows by itself that it starts a function with external linkage: type name(parameters),
-- and no semicolon. Common names such as main stand in thousands of files.
local function shows_function(hit, word)
  local specifiers = hit.text:match("^([%a_][%w_%s*]-)%f[%w_]" .. word .. "%s*%b()[%s{]*$")

  return specifiers ~= nil
    and not reader.in_header(hit.filename)
    and not specifiers:find("%f[%w_]static%f[^%w_]")
    and not specifiers:find("%f[%w_]extern%f[^%w_]")
end

---@class wanted_names what a line may define
---@field symbols boolean? functions, variables and labels
---@field macros boolean? .macro and #define
---@field static boolean? static names of C too

-- A function that tells the role of a hit whose line is_open, nil for a use of the name.
---@param at asm_word
---@param wanted wanted_names
---@return fun(hit: table): string?
function M.judge(at, wanted)
  local word, pattern = vim.pesc(at.word), reader.whole_word(at.word)
  local deadline = vim.uv.hrtime() + READING_BUDGET_NS
  local files, codes, comments = {}, {}, {}

  return function(hit)
    local path = hit.filename

    if wanted.symbols and not hit.is_definition and shows_function(hit, word) then
      return "definition"
    elseif not files[path] then
      files[path] = vim.uv.hrtime() < deadline and source_file.lines(path) or nil
    end

    local lines = files[path]
    local line = lines and lines[hit.lnum]

    if not line then
      return nil
    elseif not line:find(pattern) then
      -- The index knows more than the line spells: CONFIG_SMP for "config SMP", or what a macro makes.
      return hit.is_definition and "definition" or nil
    elseif line:find("^%s*#%s*define%s+" .. word .. "%f[^%w_]") then
      return wanted.macros and "definition" or nil
    elseif reader.in_linker_script(path) then
      return wanted.symbols and line:find(pattern .. "%s*=[^=]") and "definition" or nil
    elseif reader.in_assembler(path) or line:find("%.macro%s+" .. word .. "%f[^%w_.$]") then
      codes[path] = codes[path] or source_text.without_comments(lines)

      return assembler_role(codes[path], hit.lnum, pattern, wanted)
    elseif not wanted.symbols then
      return nil
    end

    comments[path] = comments[path] or source_text.rows_in_comments(table.concat(lines, "\n"))
    if comments[path][hit.lnum] then
      return nil
    end

    local role = symbol_search.role(lines, hit.lnum, pattern, { static = wanted.static })

    if not role and wanted.macros and reader.in_header(path) and reader.spelled(line, pattern) then
      -- .set and the like, for the assembler files that include the header.
      return line:find("^%s*%.") and "definition" or nil
    end

    return role or DEFINED_KINDS[hit.kind] and "definition" or nil
  end
end

-- The source files of the hits that are compiled into the program, as a set: those that a compile database names; and the
-- directories of all that it names. nil without a database. It names no header and no linker script.
---@param hits table[]
---@param await await
---@return table<string, true>?
---@return table<string, true>?
function M.compiled(hits, await)
  local paths, seen = {}, {}

  for _, hit in ipairs(hits) do
    local path = hit.filename

    if not seen[path] and not reader.in_header(path) and not reader.in_linker_script(path) then
      seen[path] = true
      paths[#paths + 1] = path
    end
  end

  return compile_commands.named(paths, await)
end

-- A function that tells whether a file is part of the program, as far as a compile database does: "source" for one that it
-- names, "other" for a header or a linker script within its reach, by the buffer's include directories or beside the
-- sources, else nil. No function where the database names neither the buffer's file nor a source of the hits.
---@param at asm_word
---@param hits table[]
---@param included included_files
---@param await await
---@return (fun(path: string): "source"|"other"|nil)?
local function program_of(at, hits, included, await)
  local own = { filename = at.source.file }
  local compiled, directories = M.compiled(vim.list_extend({ own }, hits), await)

  if not compiled or not directories or vim.tbl_isempty(compiled) then
    return nil
  end

  -- A directory that everything is in tells nothing.
  local searched = vim.tbl_filter(function(directory)
    for _, path in ipairs(included.paths) do
      if not vim.startswith(path, directory .. "/") then
        return true
      end
    end

    return false
  end, included.directories)

  local function is_reachable(path)
    local directory = vim.fs.dirname(path)

    for _, searched_directory in ipairs(searched) do
      if vim.startswith(path, searched_directory .. "/") then
        return true
      end
    end

    return directories[compare_paths.key(directory)] ~= nil
      or directories[compare_paths.key(vim.fs.dirname(directory))] ~= nil
      or vim.list_contains(included.paths, path)
  end

  local known = {}

  return function(path)
    if known[path] == nil then
      local is_other = reader.in_header(path) or reader.in_linker_script(path)

      known[path] = compiled[path] and "source" or is_other and is_reachable(path) and "other" or false
    end

    return known[path] or nil
  end
end

-- The hits in files that are part of the program, all of them where nothing tells which are, or none is.
---@param at asm_word
---@param hits table[]
---@param included included_files
---@param pace fun()
---@param await await
---@return table[]
function M.in_program(at, hits, included, pace, await)
  local part_of = program_of(at, hits, included, await)

  if not part_of then
    return hits
  end

  local kept = vim.tbl_filter(function(hit)
    pace()

    return part_of(hit.filename) ~= nil
  end, hits)

  return #kept > 0 and kept or hits
end

-- The hits outside the buffer's file that are worth a look in theirs, each place once.
---@param at asm_word
---@param hits table[]
---@param pace fun()
---@return table[]
function M.open(at, hits, pace)
  local key, pattern = compare_paths.remembering_key(), reader.whole_word(at.word)
  local home, kept, seen = key(at.source.file), {}, {}

  for _, hit in ipairs(hits) do
    pace()
    if is_open(hit, pattern) then
      local file = key(hit.filename)
      local place = file .. ":" .. hit.lnum

      if file ~= home and not seen[place] then
        seen[place] = true
        kept[#kept + 1] = hit
      end
    end
  end

  return kept
end

-- Hits without those in a linker script that the preprocessor made of another one: file.lds of file.lds.S.
local function without_generated(hits)
  local files = {}

  for _, hit in ipairs(hits) do
    files[hit.filename] = true
  end

  return vim.tbl_filter(function(hit)
    return not (reader.in_linker_script(hit.filename) and files[hit.filename .. ".S"])
  end, hits)
end

-- Hits that define the word, those in sources of the program alone if there are any, the nearest first.
---@param hits table[]
---@param at asm_word
---@param await await
---@return table[]
local function first_compiled(hits, at, await)
  local compiled = M.compiled(hits, await) or {}

  local sources = vim.tbl_filter(function(hit)
    return compiled[hit.filename] ~= nil
  end, hits)

  return compare_paths.nearest_first(indexes.in_order(#sources > 0 and sources or hits), at.source.file, path_of)
end

-- The likeliest definitions among the hits, the nearest first, and their role. One that is built comes before a surer one
-- that is not.
---@param at asm_word
---@param wanted wanted_names
---@param included included_files
---@param hits table[]
---@param await await
---@return table[] hits
---@return string? role
function M.likeliest(at, wanted, included, hits, await)
  local pace = steps.pacer(await)
  local open = M.open(at, hits, pace)
  local part_of = program_of(at, open, included, await)
  local role_of, by_role = M.judge(at, wanted), {}

  for _, role in ipairs(ROLES) do
    by_role[role] = {}
  end

  for _, part in ipairs({ "source", "other", "none" }) do
    for _, hit in ipairs(open) do
      local role = (part_of and part_of(hit.filename) or "none") == part and role_of(hit)

      pace()
      if role then
        table.insert(by_role[role], hit)
      end
    end

    if #by_role.definition + #by_role.made > 0 then
      break
    end
  end

  -- Of declarations those count that the file includes.
  local declared_here = vim.tbl_filter(function(hit)
    return vim.list_contains(included.paths, hit.filename)
  end, by_role.declaration)

  if #declared_here > 0 then
    by_role.declaration = declared_here
  end

  for _, role in ipairs(ROLES) do
    if #by_role[role] > 0 then
      local found = without_generated(by_role[role])

      return compare_paths.nearest_first(indexes.in_order(found), at.source.file, path_of), role
    end
  end

  return {}, nil
end

-- The hits in assembler files where a .macro that is called with the word defines it, as func name and
-- function name, export=1 do. The macro is looked for by its name, and its body followed.
---@param at asm_word
---@param hits table[]
---@param await await
---@return table[]
local function made_by_macros(at, hits, await)
  local key, pattern = compare_paths.remembering_key(), reader.whole_word(at.word)
  local calls, names, macros, seen = {}, {}, {}, {}

  for _, hit in ipairs(hits) do
    local place = key(hit.filename) .. ":" .. hit.lnum
    local first = reader.in_assembler(hit.filename) and hit.text:find(pattern)
    local statement = first and reader.statement_before(hit.text:sub(1, first - 1)) or ""
    local name = statement:match("^%s*([%a_][%w_]*)%s")

    -- An index and ripgrep find the same line.
    if name and not seen[place] then
      names[name], seen[place] = true, true
      calls[#calls + 1] = { hit = hit, statement = statement .. hit.text:sub(first):match("^[^;]*") }
    end
  end

  if #calls == 0 then
    return {}
  end

  local found = await(function(done)
    local line = "^\\s*\\.macro\\s+(" .. table.concat(vim.tbl_keys(names), "|") .. ")\\b"

    indexes.matches(at.source.buf, indexes.SOURCE_GLOBS, { "--", line }, done)
  end)

  for _, hit in ipairs(compare_paths.nearest_first(indexes.in_order(found), at.source.file, path_of)) do
    local name = hit.text:match("%.macro%s+([%w_]+)")
    local lines = not macros[name] and source_file.lines(hit.filename)

    if lines and lines[hit.lnum] then
      macros[name] = macro_calls.read(source_text.without_comments(lines), hit.lnum)
    end
  end

  local making, exporting = {}, {}

  for _, call in ipairs(calls) do
    local effect = macro_calls.follow(call.statement, at.word, function(name)
      return macros[name]
    end)

    making[#making + 1] = effect.defines and call.hit or nil
    exporting[#exporting + 1] = effect.defines and effect.exports and call.hit or nil
  end

  return #exporting > 0 and exporting or making
end

-- The lines of the project that define the word, the nearest first; its declarations where there is no definition.
---@param at asm_word
---@param wanted wanted_names
---@param included included_files
---@param lines_with fun(done: fun(hits: table[])) the lines of the project that hold the word
---@param await await
---@return table[]
function M.find(at, wanted, included, lines_with, await)
  if not wanted.macros and not wanted.symbols then
    return {}
  end

  local known, index = M.indexed(at)
  local hits, role = M.likeliest(at, wanted, included, known, await)

  local is_defined = role == "definition" or role == "made"

  -- Prose calls for no search through every file, unless all uses are asked for.
  if (at.in_comment and not at.wants_uses) or (is_defined and not (index and index.lacks_files())) then
    return hits
  end

  local found = await(function(done)
    if wanted.symbols then
      return lines_with(done)
    end

    local name = ('^\\s*"?\\s*(\\.macro|#\\s*define)\\s+%s\\b'):format(at.word)

    indexes.matches(at.source.buf, indexes.SOURCE_GLOBS, { "--", name }, done)
  end)

  vim.list_extend(known, found)
  hits, role = M.likeliest(at, wanted, included, known, await)
  if not wanted.symbols or role == "definition" or role == "made" then
    return hits
  end

  local made = made_by_macros(at, known, await)

  return #made > 0 and first_compiled(made, at, await) or hits
end

return M
