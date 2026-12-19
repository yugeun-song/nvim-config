-- gd and K in assembler, and in the templates of GNU C inline assembly, where the language server sees a string.
-- What the preprocessor did comes from clangd_asm; everything else from the buffer and the project's own indexes, the
-- nearest answer first (docs/features/lang.md#assembly).
local clangd_asm = require("features.lang.asm.clangd_asm")
local indexes = require("features.lang.asm.symbol_indexes")
local inline_templates = require("features.lang.asm.inline_templates")
local reader = require("features.lang.asm.statement_reader")
local source_text = require("features.lang.asm.source_text")

local M = {}

-- Reading C files to prove what they define stops after this long; the rest of the hits then count as unproven.
local READING_BUDGET_NS = 300 * 1e6

local PREVIEW_LINES = 12

-- The longest parameter list read to tell a C definition from a prototype.
local MAX_PARAMETER_LINES = 30

-- ctags' kinds of C names that assembler cannot use: types, enumerators, what lives in a function.
local C_ONLY_KINDS = { s = true, u = true, g = true, t = true, e = true, l = true, z = true, L = true, D = true }

local NOT_EXTERNAL = { typedef = true, extern = true }

local TAG_KEYWORDS = { struct = true, union = true, enum = true }

local comparable = source_text.comparable

-- ctags' assembler parser also lists a .globl, a macro called at the start of a line as a label, and
-- a macro's use as a define.
local function defines(hit, pattern, word)
  if hit.kind == "p" or hit.kind == "x" then
    return false
  elseif not reader.in_assembler(hit.filename) then
    return true
  elseif hit.kind == "s" then
    return not hit.text:find("^%s*%.%a")
  elseif hit.kind == "d" then
    return not reader.only_used(hit.text, pattern)
  elseif hit.kind ~= "l" then
    return true
  end

  local name = vim.pesc(word)

  return hit.text:find("^%s*%.?" .. name .. "%s*[:=]") ~= nil or hit.text:find("^%s*" .. name .. "%s+%.%a") ~= nil
end

-- Tags assembler could mean. Code cannot name a member, a C type or a C static of another file, nor
-- another C file's #define, as no assembler includes a .c; a template cannot name a C macro at all. A macro local to
-- another assembler file can reach this one through an #include. A comment can name anything.
local function nameable_tags(at)
  local file = comparable(at.source.file)

  return indexes.tags(at.source.buf, at.word, function(tag, path)
    if at.in_comment then
      return true
    elseif tag.struct or tag.union or tag.class then
      return false
    elseif reader.in_assembler(path) then
      return true
    elseif C_ONLY_KINDS[tag.kind] or (at.statement and tag.kind == "d") then
      return false
    end

    return tag.static == 0 or comparable(path) == file or (tag.kind == "d" and not path:find("%.c$"))
  end)
end

-- Whether line LNUM of a C file defines the word at file scope: a function or a variable. One declared static counts
-- only in its own file.
local function is_c_definition(lines, lnum, pattern, in_same_file)
  local line = lines[lnum] or ""
  local first, last = line:find(pattern)

  if not first then
    return false
  end

  -- What stands before the name, the line above when the name starts its own: types and qualifiers, with attributes
  -- in parentheses.
  local specifiers = first > 1 and line:sub(1, first - 1) or lines[lnum - 1] or ""

  specifiers = specifiers:gsub('^extern%s+"C"%s*', ""):gsub("%b()", "")
  if not specifiers:find("^[%a_][%w_%s*]*$") or TAG_KEYWORDS[specifiers:match("([%a_][%w_]*)[%s*]*$")] then
    return false
  end

  for name in specifiers:gmatch("[%a_][%w_]*") do
    if NOT_EXTERNAL[name] or (name == "static" and not in_same_file) then
      return false
    end
  end

  local after = line:sub(last + 1)

  if not after:find("^%s*%(") then
    return true
  end

  -- A prototype ends at a semicolon, a definition opens a body.
  for i = lnum, math.min(lnum + MAX_PARAMETER_LINES, #lines) do
    local mark = (i == lnum and after or lines[i]):match("[;{]")

    if mark then
      return mark == "{"
    end
  end

  return false
end

-- The buffer's own lines that can define the word. ctags knows no .req and no label a macro call makes
-- (SYM_FUNC_ALIAS, SYM_INNER_LABEL; its first argument). depth: how many #if or .if enclose each line.
local function own_lines(source, pattern)
  local own = { spelled = {}, calls = {}, operands = {}, depth = {} }
  local depth = 0

  for lnum, line in ipairs(source.code) do
    local written = source.lines[lnum]

    if written:find("^%s*#%s*if") or line:find("^%s*%.if") then
      depth = depth + 1
    elseif written:find("^%s*#%s*endif") or line:find("^%s*%.endif") then
      depth = math.max(depth - 1, 0)
    end

    own.depth[lnum] = depth

    local first, last = line:find(pattern)
    local kind, operation

    while first and kind ~= own.spelled do
      local statement = reader.statement_before(line:sub(1, first - 1))

      if reader.spelled_here(line, first, last) then
        kind = own.spelled
      elseif not reader.used_here(line, first, last) and not kind then
        if statement:find("^%s*[%a_][%w_$]*%s*%(%s*%.?$") then
          kind, operation = own.calls, statement:match("^%s*([%a_][%w_$]*)")
        elseif statement:find("^%s*[%a_][%w_$]*%s") then
          kind, operation = own.operands, statement:match("^%s*([%a_][%w_$]*)")
        elseif statement:find("^%s*$") and line:sub(last + 1):find("^%s*[,)]") then
          kind = own.calls
        end
      end

      first, last = line:find(pattern, last + 1)
    end

    if source.inline and is_c_definition(source.lines, lnum, pattern, true) then
      kind = own.spelled
    end

    if kind then
      kind[#kind + 1] = {
        filename = source.file,
        bufnr = source.fileless,
        lnum = lnum,
        text = written,
        operation = operation,
      }
    end
  end

  local opening = vim.tbl_filter(function(call)
    return not (call.operation and reader.closes(call.operation))
  end, own.calls)

  own.calls = #opening > 0 and opening or own.calls

  return own
end

local function merged(...)
  local items, seen = {}, {}

  for _, list in ipairs({ ... }) do
    for _, item in ipairs(list) do
      local place = comparable(item.filename) .. ":" .. tostring(item.lnum)

      if not seen[place] then
        seen[place] = true
        items[#items + 1] = item
      end
    end
  end

  return items
end

local function included_files(code)
  local tails = {}

  for _, line in ipairs(code) do
    local name = line:find("include", 1, true)
      and (line:match('^%s*#%s*include%s*["<]([^">]+)[">]') or line:match('^%s*%.include%s+"([^"]+)"'))

    if name then
      tails[#tails + 1] = name:gsub("\\", "/"):gsub("^[./]+", "")
    end
  end

  return tails
end

local function among_files(path, tails)
  path = comparable(path)

  for _, tail in ipairs(tails) do
    if path == tail or vim.endswith(path, "/" .. tail) then
      return true
    end
  end

  return false
end

-- What a macro call makes is in no index as a definition: SYM_INNER_LABEL(name, ...) in assembler,
-- DEFINE_PER_CPU(type, name) in C. A file whose tags define the word adds nothing but its uses.
local function macro_made(uses, pattern, defined_in, is_template)
  return vim.tbl_filter(function(hit)
    if defined_in[comparable(hit.filename)] then
      return false
    end

    local line = hit.text

    if reader.in_assembler(hit.filename) then
      local first, last = line:find(pattern)

      if not first or reader.used_here(line, first, last) then
        return false
      end

      local macro = reader.statement_before(line:sub(1, first - 1)):match("^%s*([%a_][%w_$]*)%s*%(%s*%.?$")

      return macro ~= nil and not reader.closes(macro)
    end

    if
      not is_template
      and reader.in_header(hit.filename)
      and reader.spelled(line, pattern)
      and not line:find("^[^#]*;%s*$")
    then
      return true
    end

    -- File scope is where cscope sees no function, or takes the last macro call for one; without cscope, a line that
    -- starts in the first column.
    local context = hit.context or (line:find("^%S") and "<global>" or "local")

    if (context ~= "<global>" and context:find("%l")) or line:find("^%s*#") then
      return false
    end

    local macro = line:match("^%s*(_*%u[%u%d_]*)%s*%(")

    return macro ~= nil and line:find(pattern, #macro + 1) ~= nil
  end, uses)
end

-- The hits in C files that define the word where assembler can call it.
local function c_definitions(hits, pattern)
  local files, deadline = {}, vim.uv.hrtime() + READING_BUDGET_NS

  return vim.tbl_filter(function(hit)
    local path = hit.filename

    if not path:find("%.c%a*$") or (not files[path] and vim.uv.hrtime() > deadline) then
      return false
    end

    if not files[path] then
      local stat = vim.uv.fs_stat(path)

      files[path] = stat and stat.type == "file" and vim.fn.readfile(path) or {}
    end

    return is_c_definition(files[path], hit.lnum, pattern, false)
  end, hits)
end

-- Outside assembler, spelling proves less: in C .name = is an initializer, name:3 a bit field, and C assigns as
-- assembler defines. No #define reaches into a template, which is a string.
local function spelled_hits(hits, pattern, is_template)
  return vim.tbl_filter(function(hit)
    local line = hit.text

    if is_template and line:find("^%s*#") then
      return false
    elseif reader.in_assembler(hit.filename) or reader.in_linker_script(hit.filename) then
      return reader.spelled(line, pattern)
    end

    return reader.in_header(hit.filename)
      and reader.spelled(line, pattern)
      and not line:find("^%s*%.[%w_.%[%]]+%s*=")
      and not line:find(":%s*%d+%s*[,;]")
      and not line:find("^[^#]*;%s*$")
  end, hits)
end

-- The hits nearest to FILE in the tree first, those as near in the order they came.
local function by_nearness(hits, file)
  local home = comparable(file)
  local places = {}

  for i, hit in ipairs(hits) do
    local path, shared = comparable(hit.filename), 0

    for at = 1, math.min(#path, #home) do
      if path:byte(at) ~= home:byte(at) then
        break
      elseif path:sub(at, at) == "/" then
        shared = shared + 1
      end
    end

    places[hit] = { shared, i }
  end

  table.sort(hits, function(a, b)
    local of_a, of_b = places[a], places[b]

    if of_a[1] ~= of_b[1] then
      return of_a[1] > of_b[1]
    end

    return of_a[2] < of_b[2]
  end)

  return hits
end

---@class asm_hits
---@field definitions fun(word: string): table[]
---@field uses fun(word: string): table[]

-- Nothing that may be a real definition is dropped: a tier stops the search only when it cannot be wrong. What may
-- only be a guess comes apart: the tags that define nothing, and the lines whose operation, if it is a macro, may
-- emit the word as a label.
---@param at asm_word
---@param found asm_hits? what an index says, or ripgrep
---@return table[] likely, { tags: table[], operands: table[] } guesses
local function candidates(at, found)
  local source, word = at.source, at.word
  local is_template = at.statement ~= nil
  local pattern = reader.whole_word(word)
  local tags = by_nearness(nameable_tags(at), source.file)
  local own = own_lines(source, pattern)

  local defining = vim.tbl_filter(function(hit)
    return defines(hit, pattern, word)
  end, tags)

  -- An instruction, a register or a keyword means something else only where a line says so: .macro, #define, .req.
  local function redefines(hit)
    return reader.redefines(hit.text, pattern)
  end

  if at.role then
    defining = vim.tbl_filter(redefines, spelled_hits(defining, pattern, is_template))
    own.spelled = vim.tbl_filter(redefines, own.spelled)
    own.calls, own.operands = {}, {}
  end

  local at_home = merged(
    vim.tbl_filter(function(hit)
      return comparable(hit.filename) == comparable(source.file)
    end, defining),
    own.spelled
  )

  -- A definition inside #if or .if may not be the one built.
  local conditional = vim.tbl_filter(function(hit)
    return (own.depth[hit.lnum] or 0) > 0
  end, at_home)

  if #at_home > 0 and #conditional == 0 then
    return at_home, { tags = {}, operands = {} }
  end

  local hits = by_nearness(found and found.definitions(word) or {}, source.file)
  local spelled = spelled_hits(hits, pattern, is_template)
  local includes = included_files(source.lines)

  local function is_included(hit)
    return among_files(hit.filename, includes)
  end

  local close_by = merged(vim.tbl_filter(is_included, defining), vim.tbl_filter(is_included, spelled))

  if at.role then
    local redefining = vim.tbl_filter(redefines, merged(at_home, close_by, defining, spelled))

    return redefining, { tags = {}, operands = {} }
  end

  local own_macros = {}

  for lnum, line in ipairs(source.code) do
    local name = line:find(".macro", 1, true) and line:match("^%s*%.macro%s+([%w_$.]+)")

    if name then
      own_macros[name] = lnum
    end
  end

  local operands = {}

  for _, hit in ipairs(merged(own.operands, hits)) do
    local operation, first = hit.text:match("^%s*([%a_][%w_$]*)%s+([%w_.$]*)")

    if operation and reader.in_assembler(hit.filename) and not reader.closes(operation) then
      operands[#operands + 1] = vim.tbl_extend("force", hit, { operation = operation, is_first = first == word })
    end
  end

  -- A macro of this very file that takes the word first is most likely what makes it.
  local own_macro_calls = vim.tbl_filter(function(hit)
    return hit.is_first and own_macros[hit.operation] ~= nil
  end, operands)

  local defined_in = {}

  for _, hit in ipairs(defining) do
    defined_in[comparable(hit.filename)] = true
  end

  -- Prose calls for no search through every use of its words.
  local uses = not at.in_comment and found and by_nearness(found.uses(word), source.file) or {}
  local made = macro_made(uses, pattern, defined_in, is_template)

  -- A macro call in a header more often declares what one in a source file defines.
  local made_in_sources = vim.tbl_filter(function(hit)
    return not reader.in_header(hit.filename)
  end, made)

  local likely = merged(
    at_home,
    close_by,
    own.calls,
    own_macro_calls,
    defining,
    spelled,
    c_definitions(hits, pattern),
    made_in_sources,
    made
  )

  return likely, { tags = tags, operands = operands }
end

-- done(items): the guesses worth showing. An operand defines nothing unless its operation is an assembler macro, and a
-- macro that makes a label most often takes its name first.
local function confirmed(at, guesses, done)
  local operands = vim.tbl_filter(function(hit)
    return hit.lnum ~= at.row or comparable(hit.filename) ~= comparable(at.source.file)
  end, guesses.operands)

  local names = {}

  for _, hit in ipairs(operands) do
    names[hit.operation] = true
  end

  local function finish(is_macro)
    local taken = vim.tbl_filter(function(hit)
      return is_macro[hit.operation] == true
    end, operands)

    local named_first = vim.tbl_filter(function(hit)
      return hit.is_first
    end, taken)

    done(merged(guesses.tags, #named_first > 0 and named_first or taken))
  end

  if #vim.fn.tagfiles() == 0 then
    return indexes.assembler_macros(at.source.buf, vim.tbl_keys(names), finish)
  end

  for name in pairs(names) do
    local macros = vim.tbl_filter(function(tag)
      return tag.kind == "A" or (tag.kind == "m" and reader.in_assembler(tag.filename))
    end, indexes.raw_tags(at.source.buf, name))

    names[name] = #macros > 0
  end

  finish(names)
end

-- done(items): clangd_asm's answer for a word's #define or on an #include line. Read as C, instructions come back as
-- declarations; only what the preprocessor did is true.
---@param at asm_word
---@param done fun(items: table[])
function M.preprocessed(at, done)
  local client = clangd_asm.client(at.source.buf)

  if not client then
    return done({})
  end

  local is_include = at.source.code[at.row]:find("^%s*#%s*include") ~= nil
  local define = "^%s*#%s*define%s+" .. vim.pesc(at.word) .. "%f[^%w_]"

  clangd_asm.request(client, "textDocument/definition", at, nil, function(hits)
    done(vim.tbl_filter(function(hit)
      return is_include or hit.text:find(define) ~= nil
    end, hits))
  end)
end

-- What the word refers to inside the buffer alone: an operand of its asm statement, a numeric label, or a parameter
-- of the macro around it. nil when it is none of these; an empty list when it is one that nothing declares.
---@param at asm_word
---@return { filename: string, lnum: integer, col: integer?, text: string }[]?
function M.local_reference(at)
  local source = at.source
  local code = source.code[at.row]

  local function item(row, column)
    return {
      filename = source.file,
      bufnr = source.fileless,
      lnum = row,
      col = column - 1,
      text = source.lines[row],
    }
  end

  if at.statement then
    local operand, is_operand = at.operand, at.operand ~= nil

    if not is_operand then
      operand, is_operand = inline_templates.operand(at.statement, code, at.first)
    end

    if is_operand then
      return { operand and item(source.inline.position(operand.offset)) }
    end
  end

  local number, direction = reader.numeric_reference(code, at.first, at.last)

  if number and direction then
    local row, column = reader.numeric_label(source.code, at.row, at.first, number, direction)

    return { row and item(row, column) }
  elseif at.word:find("^%d+$") and not at.role then
    return { item(at.row, at.first) }
  end

  local is_parameter = code:sub(1, at.first - 1):find("\\$") ~= nil
  local row = reader.parameter_row(source.code, at.row, at.word)
  local declaration = row and source.code[row] or ""

  -- Without the backslash only the line that declares it, and a #define's body, name a parameter.
  if row and (is_parameter or row == at.row or declaration:find("^%s*#")) then
    local pattern = reader.whole_word(at.word)
    local _, name_ends = declaration:find("^%s*[#.]%s*%a+%s+[%w_.$]+")
    local column = declaration:find(pattern, (name_ends or 0) + 1) or declaration:find(pattern)

    return { item(row, column) }
  end

  return is_parameter and {} or nil
end

-- done(items, is_preprocessed): what defines the word, the nearest first.
---@param at asm_word
---@param done fun(items: table[], is_preprocessed: boolean?)
local function definitions(at, done)
  local found = M.local_reference(at)

  if found or at.role == "number" then
    return done(found or {})
  end

  M.preprocessed(at, function(items)
    if #items > 0 then
      return done(items, true)
    end

    local index = indexes.index(vim.fs.dirname(at.source.file))
    local likely, guesses = candidates(at, index)

    -- The files themselves, when no index knows the word. Not for a word of prose, for one that can be no macro's
    -- name, or for an instruction where an index would list its macro.
    if #likely > 0 or at.in_comment or (at.role and (at.role ~= "instruction" or index)) then
      return done(#likely > 0 and likely or guesses.tags)
    end

    indexes.ripgrep(at.source.buf, at.word, function(hits)
      local function same()
        return hits
      end

      if #hits > 0 then
        likely, guesses = candidates(at, { definitions = same, uses = same })
      end

      if #likely > 0 then
        return done(likely)
      end

      confirmed(at, guesses, done)
    end)
  end)
end

local function run_builtin(keys)
  local ok, err = pcall(vim.cmd.normal, { keys, bang = true })

  if not ok then
    vim.api.nvim_echo({ { tostring(err):match("E%d+:.*") or tostring(err), "ErrorMsg" } }, true, {})
  end
end

local function open(items, at)
  local results_picker = require("features.editor.code_search.results_picker")

  if #items > 1 then
    return results_picker.open("definitions of " .. at.word, items, at.word)
  end

  local item = items[1]
  local position = { line = item.lnum - 1, character = item.col or 0 }

  if item.filename == at.source.file then
    -- No URI says a buffer without a file.
    results_picker.remember_origin(at.word)
    vim.api.nvim_win_set_cursor(at.win, { item.lnum, position.character })
    vim.cmd.normal({ "zv", bang = true })
  else
    local uri = require("features.util.uri").from_fname(vim.fn.fnamemodify(item.filename, ":p"))
    local range = { start = position, ["end"] = position }

    vim.lsp.util.show_document({ uri = uri, range = range }, "utf-8", { focus = true })
  end

  if not item.col then
    vim.fn.search("\\C\\<" .. vim.fn.escape(at.word, [[\.*$^~[]]) .. "\\>", "c", item.lnum)
  end
end

local ROLES = {
  register = "a register",
  keyword = "a keyword",
  directive = "a directive",
  instruction = "an instruction",
  string = "part of a string",
}

local function say_undefined(at)
  local what = "not defined here"

  if at.role == "number" then
    what = "a number"
  elseif at.role then
    what = ("%s here, and no macro has its name"):format(ROLES[at.role])
  end

  vim.notify(("%s is %s"):format(at.word, what), vim.log.levels.INFO)
end

function M.definition()
  local at = source_text.word_at_cursor()

  if not at then
    return run_builtin("gd")
  end

  definitions(at, function(items)
    if not source_text.is_current(at) then
      return
    elseif #items > 0 then
      return open(items, at)
    elseif at.role or M.local_reference(at) then
      return say_undefined(at)
    end

    run_builtin("gd")
  end)
end

-- The lines a definition takes: a macro to its end, a C function to its body, a label with what follows it.
local function definition_lines(item, source)
  local last = item.lnum + PREVIEW_LINES - 1
  local file = item.filename == source.file and source.lines or vim.fn.readfile(item.filename, "", last)
  local lines = vim.list_slice(file, item.lnum, last)
  local first = lines[1] or ""
  local ends = "^%s*$"

  if first:find("^%s*#") then
    for i, line in ipairs(lines) do
      if not line:find("\\%s*$") then
        return vim.list_slice(lines, 1, i)
      end
    end

    return lines
  elseif first:find("^%s*%.macro%s") then
    ends = "^%s*%.endm"
  elseif not reader.in_assembler(item.filename) then
    ends = "[;{]"
  end

  for i, line in ipairs(lines) do
    if line:find(ends) then
      return vim.list_slice(lines, 1, ends == "^%s*$" and i - 1 or i)
    end
  end

  return lines
end

local function preview(items, source)
  local item = items[1]
  local readable, lines = pcall(definition_lines, item, source)

  if not readable then
    return
  end

  local is_assembler = reader.in_assembler(item.filename)
    or (item.filename == source.file and not source.inline)
    or (lines[1] or ""):find("^%s*%.macro%s")

  local language = is_assembler and "asm" or "c"
  local where = ("%s:%d"):format(vim.fn.fnamemodify(item.filename, ":~:."), item.lnum)

  if #items > 1 then
    where = ("%s, and %d more through gd"):format(where, #items - 1)
  end

  local text = vim.list_extend({ "```" .. language }, vim.list_extend(lines, { "```", "", where }))

  vim.lsp.util.open_floating_preview(text, "markdown", { border = "rounded", focus_id = "assembler_definition" })
end

-- A #define through clangd_asm's hover, anything else as its definition's own lines; then Vim's K (a man page).
function M.hover()
  local at = source_text.word_at_cursor()

  if not at then
    return run_builtin("K")
  end

  definitions(at, function(items, is_preprocessed)
    if not source_text.is_current(at) then
      return
    elseif is_preprocessed then
      return vim.lsp.buf.hover()
    elseif #items > 0 then
      return preview(items, at.source)
    elseif at.role then
      return say_undefined(at)
    end

    run_builtin("K")
  end)
end

return M
