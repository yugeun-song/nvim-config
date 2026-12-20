-- What an assembler file itself says of a name: the lines that define it, as the build sees them, and whether other
-- files can use the name.
local conditional_code = require("features.lang.asm.conditional_code")
local macro_calls = require("features.lang.asm.macro_calls")
local preprocessor = require("features.lang.asm.preprocessor")
local reader = require("features.lang.asm.statement_reader")
local source_file = require("features.util.source_file")
local source_text = require("features.lang.asm.source_text")
local steps = require("features.util.steps")
local symbol_search = require("features.lang.c.symbol_search")

local M = {}

-- A name is the argument of a few macro calls in its file; each is a question to clangd.
local MAX_CALLS = 50

-- The lines that the build leaves out. With the cursor in them they are what is asked about.
local function unseen_lines(at)
  local source = at.source
  local ranges = preprocessor.left_out(source.buf) or not source.inline and conditional_code.hidden(source.lines) or {}

  return conditional_code.is_hidden(ranges, at.row) and {} or ranges
end

-- The places that hold the word in the assembler that the build sees.
---@param at asm_word
---@return { row: integer, first: integer, last: integer }[]
local function occurrences(at)
  local pattern, unseen, places = reader.whole_word(at.word), unseen_lines(at), {}

  for row, line in ipairs(at.source.code) do
    local first, last = line:find(pattern)

    if first and not conditional_code.is_hidden(unseen, row) then
      while first do
        places[#places + 1] = { row = row, first = first, last = last }
        first, last = line:find(pattern, last + 1)
      end
    end
  end

  return places
end

-- The first and last row of the .macro around a row, of the whole file outside of one; and whether there is one.
local function scope_of(code, row)
  local opened = {}

  for lnum, line in ipairs(code) do
    if line:find("^%s*%.macro%s") then
      opened[#opened + 1] = lnum
    elseif line:find("^%s*%.endm%f[^%w_]") and #opened > 0 then
      local first = table.remove(opened)

      if #opened == 0 and row > first and row <= lnum then
        return first, lnum, true
      end
    end
  end

  return 1, #code, false
end

-- The branches of .if around each of some rows, each branch by the row it starts at; those of #if too, unless the lines
-- it leaves out are known.
---@return table<integer, table<integer, true>>
local function branches_of(at, rows)
  local knows_lines = preprocessor.left_out(at.source.buf) ~= nil
  local around, open, wanted = {}, {}, { [at.row] = true }

  for _, row in ipairs(rows) do
    wanted[row] = true
  end

  for row, line in ipairs(at.source.code) do
    local directive = line:match("^%s*%.(%l+)") or not knows_lines and line:match("^%s*#%s*(%l+)") or ""

    if directive:find("^if") then
      open[#open + 1] = row
    elseif directive:find("^el") and #open > 0 then
      open[#open] = row
    elseif directive:find("^endif") then
      open[#open] = nil
    end

    if wanted[row] then
      around[row] = {}
      for _, start in ipairs(open) do
        around[row][start] = true
      end
    end
  end

  return around
end

-- Of the rows that give the word a value, a register or a body, those that may hold where it is used: from the last one
-- above up to one that is there for sure, since a branch that the use is not in may be left out. In a .macro one outside
-- of it may hold as well, whichever came last before the macro's call.
local function holding(at, rows)
  local code = at.source.code
  local first, _, is_macro = scope_of(code, at.row)
  local around, held, is_sure = branches_of(at, rows), {}, false

  for i = #rows, 1, -1 do
    local row = rows[i]

    if row == at.row and reader.spelled_here(code[row], at.first, at.last) then
      return { row }
    elseif row < at.row and row >= first and not is_sure then
      table.insert(held, 1, row)
      is_sure = true
      for start in pairs(around[row]) do
        is_sure = is_sure and around[at.row][start] ~= nil
      end
    end
  end

  if is_sure or (#held > 0 and not is_macro) then
    return held
  end

  -- Above all of them, and in a macro, any may.
  return rows
end

local function hits_at(source, rows)
  return vim.tbl_map(function(row)
    return { filename = source.file, bufnr = source.fileless, lnum = row, text = source.lines[row] }
  end, vim.list.unique(rows))
end

-- The lines that spell a definition of the word: a label, an assignment, .req, .macro, in C also a function or a
-- variable. What heads a statement can only be a macro, and a register or a keyword means something else only where a
-- line gives it a meaning of its own. Second come labels that only share the name as far as the file shows: L(name):
-- where the word is not in L() too and nothing exports it.
---@param at asm_word
---@return table[] hits
---@return table[] unlikely
function M.spelled(at)
  local source, pattern = at.source, reader.whole_word(at.word)
  local labels, assigned, macros, defined, unlikely = {}, {}, {}, {}, {}
  local wrapper = reader.wrapper(source.code[at.row], at.first, at.last)
  local places = occurrences(at)

  local is_shared = false

  for _, place in ipairs(places) do
    local before = source.code[place.row]:sub(1, place.first - 1)

    is_shared = is_shared or macro_calls.exports(reader.statement_before(before))
  end

  for _, place in ipairs(places) do
    local line = source.code[place.row]

    if reader.spelled_here(line, place.first, place.last) then
      local is_macro = line:sub(1, place.first - 1):find("%.macro%s+$") ~= nil
      local label_wrapper = reader.wrapper(line, place.first, place.last)
      local list = line:find("^%s*#") and defined
        or is_macro and macros
        or label_wrapper and label_wrapper ~= wrapper and not is_shared and unlikely
        or (label_wrapper or line:find("^%s*:", place.last + 1)) and labels
        or assigned

      list[#list + 1] = place.row
    end
  end

  if source.inline and not at.role then
    for row in ipairs(source.lines) do
      if symbol_search.is_definition(source.lines, row, pattern, { static = true }) then
        labels[#labels + 1] = row
      end
    end
  end

  if at.role == "instruction" then
    labels, assigned = {}, {}
  end

  if at.role then
    labels, unlikely = {}, {}
  end

  local rows = #labels > 0 and labels
    or #assigned > 0 and holding(at, assigned)
    or #macros > 0 and holding(at, macros)
    -- clangd would have said that the word is a macro here, if it were one.
    or defined

  return hits_at(source, rows), hits_at(source, unlikely)
end

-- Whether a C file defines the word for other files too.
---@param at asm_word
---@return boolean
function M.is_shared_in_c(at)
  local source, pattern = at.source, reader.whole_word(at.word)

  for row in ipairs(source.inline and source.lines or {}) do
    if symbol_search.is_definition(source.lines, row, pattern, {}) then
      return true
    end
  end

  return false
end

-- A function that finds the .macro of a name in the buffer, then in what it includes.
---@param at asm_word
---@param included included_files?
---@return fun(name: string): gas_macro?
function M.macros(at, included)
  local source, known = at.source, {}

  local function find(name)
    local pattern = "^%s*%.macro%s+" .. vim.pesc(name) .. "%f[^%w_.$]"

    for row, line in ipairs(source.code) do
      if line:find(".macro", 1, true) and line:find(pattern) then
        return macro_calls.read(source.code, row)
      end
    end

    for _, hit in ipairs(included and included.definitions(name) or {}) do
      local lines = hit.text:find(pattern) and source_file.lines(hit.filename)
      local macro = lines and macro_calls.read(source_text.without_comments(lines), hit.lnum)

      -- The other branch of an #if often has one without a body.
      if macro and macro.body:find("%S") then
        return macro
      end
    end
  end

  return function(name)
    if known[name] == nil then
      known[name] = find(name) or false
    end

    return known[name] or nil
  end
end

-- The lines that #define the word and that the buffer does not plainly leave out.
---@param at asm_word
---@return table[]
function M.defines(at)
  local rows = {}

  for _, place in ipairs(occurrences(at)) do
    local line = at.source.code[place.row]

    if line:find("^%s*#") and reader.spelled_here(line, place.first, place.last) then
      rows[#rows + 1] = place.row
    end
  end

  return hits_at(at.source, rows)
end

-- done(hits, is_exported, unlikely): the lines of the buffer whose macro calls define the word, and whether a line lets
-- other files use it. Where nothing says what the macros expand to, the first call that may define it counts, since those
-- below most often only name it (EXPORT_SYMBOL(name)); and the unlikely ones give the word to a macro that closes
-- something, which may be the name of the end or anything else.
---@param at asm_word
---@param included included_files?
---@param done fun(hits: table[], is_exported: boolean, unlikely: table[])
function M.made(at, included, done)
  local source, macro_of = at.source, M.macros(at, included)
  local is_exported, calls = false, {}

  for _, place in ipairs(occurrences(at)) do
    local line = source.code[place.row]
    local statement = reader.statement_before(line:sub(1, place.first - 1))

    if statement:find("^%s*%.%a") then
      is_exported = is_exported or macro_calls.exports(statement)
    elseif #calls < MAX_CALLS and not reader.directive_at(source.code, place.row) then
      calls[#calls + 1] = place
    end
  end

  steps.gather(calls, function(place, answered)
    macro_calls.effect(source, place.row, place.first, place.last, macro_of, answered)
  end, function(effects)
    local making, may_make, unlikely = {}, {}, {}

    for i, place in ipairs(calls) do
      local effect = effects[i]

      if effect then
        local is_closed = effect.is_guess and reader.closes_around(source.code[place.row], place.first, place.last)
        local list = is_closed and unlikely or effect.is_guess and may_make or making

        list[#list + 1] = effect.defines and place.row or nil
        is_exported = is_exported or effect.exports
      end
    end

    done(hits_at(source, #making > 0 and making or { may_make[1] }), is_exported, hits_at(source, unlikely))
  end)
end

return M
