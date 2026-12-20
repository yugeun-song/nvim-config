-- What a word of assembler refers to, for gd, gr and K: something inside the buffer, a macro of the preprocessor's, what
-- the buffer or a file that it includes defines, then a symbol of the rest of the project.
local clangd_asm = require("features.lang.asm.clangd_asm")
local compare_paths = require("features.util.compare_paths")
local conditional_code = require("features.lang.asm.conditional_code")
local included_files = require("features.lang.asm.included_files")
local indexes = require("features.lang.c.symbol_indexes")
local inline_templates = require("features.lang.asm.inline_templates")
local own_definitions = require("features.lang.asm.own_definitions")
local preprocessor = require("features.lang.asm.preprocessor")
local project_definitions = require("features.lang.asm.project_definitions")
local reader = require("features.lang.asm.statement_reader")
local source_file = require("features.util.source_file")
local steps = require("features.util.steps")

local M = {}

-- done(items): clangd_asm's answer for a word's #define or on an #include line, nil without one. Read as C, instructions
-- come back as declarations; only what the preprocessor did is true.
---@param at asm_word
---@param done fun(items: table[]?)
function M.preprocessed(at, done)
  local is_include = at.source.code[at.row]:find("^%s*#%s*include") ~= nil
  local define = "^%s*#%s*define%s+" .. vim.pesc(at.word) .. "%f[^%w_]"

  preprocessor.locations("textDocument/definition", at, nil, function(hits)
    done(hits and vim.tbl_filter(function(hit)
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

-- Runs body(await) for a word. Its buffer may be gone before an answer comes, and what fails then says nothing.
---@param at asm_word
---@param body fun(await: await)
function M.run(at, body)
  steps.run(body, function(message)
    if vim.api.nvim_buf_is_valid(at.source.buf) then
      vim.notify(message, vim.log.levels.ERROR)
    end
  end)
end

-- What the buffer includes. In a header most of what its .macros use comes from the files that include it.
---@param at asm_word
---@param await await
---@return included_files
function M.included(at, await)
  if at.included then
    return at.included
  end

  local file = at.source.file
  local client = clangd_asm.client(at.source.buf)
  local root = client and client.root_dir or vim.fs.root(file, indexes.ROOT_MARKERS)
  local included = included_files.of(at.source, root, await)

  included.is_complete = included.is_complete and not at.source.inline
  at.included = included

  return included
end

-- The definitions in the included files that the word can mean, in lines that the build sees.
local function in_included(at, included, await)
  local pattern = reader.whole_word(at.word)
  local hits = vim.tbl_filter(function(hit)
    local is_macro = hit.text:find("%.macro%s+" .. pattern) ~= nil

    if at.role == "instruction" then
      return is_macro
    end

    return not at.role or reader.redefines(hit.text, pattern)
  end, included.definitions(at.word))

  if #hits < 2 then
    return hits
  end

  local ranges = {}

  local seen = vim.tbl_filter(function(hit)
    local path = hit.filename

    ranges[path] = ranges[path]
      or await(function(done)
        preprocessor.left_out_of(at.source, path, done)
      end)
      or {}

    return not conditional_code.is_hidden(ranges[path], hit.lnum)
  end, hits)

  return #seen > 0 and seen or hits
end

-- The word's definitions, the surest place first: the buffer's own lines, its macro calls, the files it includes, and
-- the rest of the project. IS_NO_DEFINE says that clangd knows no #define of the name.
local function search(at, is_no_define, lines_with, await)
  local items, unlikely = own_definitions.spelled(at)

  if #items > 0 then
    return items
  end

  local included = M.included(at, await)
  local directive = reader.directive_at(at.source.code, at.row)
  -- What #if, #undef and the like name is a macro, if it is anything. The body of a #define can name a symbol.
  local may_be_symbol = directive == nil or directive == "define"

  if not at.role and not at.in_comment and may_be_symbol then
    local _, closing

    items, _, closing = await(function(done)
      own_definitions.made(at, included, done)
    end)

    vim.list_extend(unlikely, closing)
  end

  if #items == 0 and not at.statement then
    items = in_included(at, included, await)
  end

  local is_symbol = not at.role or at.role == "instruction"

  -- What names no symbol and is no macro's name is nothing that another file defines.
  if #items > 0 or not is_symbol then
    return items
  end

  local wanted = {
    macros = at.in_comment or directive ~= nil or not (is_no_define and included.is_complete),
    symbols = at.role ~= "instruction" and may_be_symbol,
  }

  items = project_definitions.find(at, wanted, included, lines_with, await)

  return #items > 0 and items or unlikely
end

-- Where the project does not say how the file is compiled, clangd reads it with guessed flags: a #define that it finds
-- in a system's header, or in a branch of #if, may be another one than the build's. Then the project's own ones count
-- too.
local function with_others(at, items, lines_with, await)
  local client = clangd_asm.client(at.source.buf)
  local root = client and client.root_dir

  local function is_foreign(hit)
    return root ~= nil and not vim.fs.relpath(root, hit.filename)
  end

  local function is_sure(hit)
    local lines = hit.filename == at.source.file and at.source.lines or source_file.lines(hit.filename) or {}

    return not is_foreign(hit) and not conditional_code.is_conditional(lines, hit.lnum)
  end

  local directive = reader.directive_at(at.source.code, at.row)
  local names_file = directive ~= nil and directive:find("^include") ~= nil

  if names_file or preprocessor.knows(at.source.buf) or vim.iter(items):all(is_sure) then
    return items
  end

  local included = M.included(at, await)
  local others = own_definitions.defines(at)
  local is_own = vim.iter(items):all(function(hit)
    return not is_foreign(hit)
  end)

  -- And where the build leaves the #define out, the name may be a symbol's.
  local wanted = { macros = true, symbols = at.role ~= "instruction" and directive == nil }

  vim.list_extend(others, project_definitions.find(at, wanted, included, lines_with, await))
  if not is_own and #others > 0 then
    return others
  end

  local seen = {}

  return vim.tbl_filter(function(hit)
    local place = compare_paths.key(hit.filename) .. ":" .. hit.lnum
    local is_new = not seen[place]

    seen[place] = true

    return is_new
  end, vim.list_extend(vim.list_slice(items), others))
end

-- The lines of the project that hold the word, looked for once.
---@param at asm_word
---@return fun(done: fun(hits: table[]))
function M.lines_with(at)
  return steps.once(function(done)
    indexes.lines_with(at.source.buf, at.word, done)
  end)
end

-- done(items, is_preprocessed): what defines the word, the nearest first. A macro without a place is the compiler's own
-- or its command line's (__x86_64__, -DNAME).
---@param at asm_word
---@param done fun(items: table[], is_preprocessed: boolean?)
---@param lines_with (fun(done: fun(hits: table[])))? M.lines_with, for who needs the lines too
function M.definitions(at, done, lines_with)
  local found = M.local_reference(at)

  if found or at.role == "number" then
    return done(found or {})
  end

  M.run(at, function(await)
    local items = await(function(answered)
      M.preprocessed(at, answered)
    end)

    lines_with = lines_with or M.lines_with(at)
    if items and #items > 0 then
      return done(with_others(at, items, lines_with, await), true)
    end

    local directive = reader.directive_at(at.source.code, at.row)
    local is_condition = directive ~= nil and directive:find("^e?l?if") ~= nil

    if is_condition and await(function(answered)
      preprocessor.is_macro(at, answered)
    end) then
      return done({}, true)
    end

    done(search(at, items ~= nil and preprocessor.knows(at.source.buf), lines_with, await))
  end)
end

return M
