-- gr in assembler, and in the templates of GNU C inline assembly: every use of the word, in the picker of <leader>i.
-- What a name can reach says where to look: an operand, a numeric or .L label and a macro's parameter stay in the
-- buffer, a register or a keyword too; anything else may be used across the project.
local clangd_asm = require("features.lang.asm.clangd_asm")
local definition_navigation = require("features.lang.asm.definition_navigation")
local indexes = require("features.lang.asm.symbol_indexes")
local inline_templates = require("features.lang.asm.inline_templates")
local reader = require("features.lang.asm.statement_reader")
local search_job = require("features.editor.code_search.search_job")
local source_text = require("features.lang.asm.source_text")

local M = {}

local function hit_at(source, row, column)
  return {
    filename = source.file,
    bufnr = source.fileless,
    lnum = row,
    col = column and column - 1,
    text = vim.trim(source.lines[row]),
  }
end

-- The rows of FROM that hold the pattern, of the buffer's lines between two rows.
local function rows_with(source, from, pattern, first, last)
  local hits = {}

  for row = first or 1, last or #from do
    local column = from[row]:find(pattern)

    if column then
      hits[#hits + 1] = hit_at(source, row, column)
    end
  end

  return hits
end

-- The row where the macro that starts at ROW ends.
local function macro_end(code, row)
  if code[row]:find("^%s*#") then
    while code[row]:find("\\%s*$") and code[row + 1] do
      row = row + 1
    end

    return row
  end

  local depth = 0

  for at = row, #code do
    if code[at]:find("^%s*%.macro%s") or code[at]:find("^%s*%.irpc?%s") or code[at]:find("^%s*%.rept%s") then
      depth = depth + 1
    elseif code[at]:find("^%s*%.endm%f[^%w_]") or code[at]:find("^%s*%.endr%f[^%w_]") then
      depth = depth - 1
    end

    if depth == 0 then
      return at
    end
  end

  return #code
end

-- Where the buffer uses the numeric label under the cursor, or the one its reference names. nil for no such label.
local function numeric_label_uses(at)
  local code = at.source.code
  local number, direction = reader.numeric_reference(code[at.row], at.first, at.last)
  local row

  if number and direction then
    row = reader.numeric_label(code, at.row, at.first, number, direction)
  elseif at.word:find("^%d+$") and code[at.row]:find("^:", at.last + 1) then
    number, row = at.word, at.row
  end

  if not number then
    return nil
  end

  return vim.tbl_map(function(used)
    return hit_at(at.source, used)
  end, row and reader.numeric_label_uses(code, row, number) or {})
end

-- The uses of a macro's parameter: \name in the body of a .macro, the name itself in a #define's.
local function parameter_uses(at, declaration)
  local code, row = at.source.code, declaration.lnum
  local name = vim.pesc(at.word)

  if code[row]:find("^%s*#") then
    return rows_with(at.source, code, reader.whole_word(at.word), row, macro_end(code, row))
  end

  local uses = rows_with(at.source, code, "\\" .. name .. "%f[^%w_]", row + 1, macro_end(code, row))

  return vim.list_extend({ hit_at(at.source, row) }, uses)
end

-- What the buffer alone can hold: the uses of an operand, a numeric or .L label, a macro's parameter, a register or
-- a keyword. nil for a name that reaches further.
---@param at asm_word
---@return table[]?
local function local_uses(at)
  local source = at.source
  local line = source.code[at.row]

  if at.statement then
    local operand, is_operand = at.operand, at.operand ~= nil

    if not is_operand then
      operand, is_operand = inline_templates.operand(at.statement, line, at.first)
    end

    if is_operand then
      local uses = operand and inline_templates.operand_uses(source.inline, at.statement, operand) or {}

      if operand then
        table.insert(uses, 1, { source.inline.position(operand.offset) })
      end

      return vim.tbl_map(function(use)
        return hit_at(source, use[1], use[2])
      end, uses)
    end
  end

  local of_label = numeric_label_uses(at)

  if of_label then
    return of_label
  end

  local declared = definition_navigation.local_reference(at)

  if declared then
    return declared[1] and parameter_uses(at, declared[1]) or {}
  end

  -- GAS keeps names that start with .L out of the object file.
  if at.word:sub(1, 1) == "L" and line:sub(1, at.first - 1):find("%f[%w_.$]%.$") then
    return rows_with(source, source.code, "%f[%w_.$]%." .. vim.pesc(at.word) .. "%f[^%w_]")
  elseif at.role and at.role ~= "instruction" then
    return rows_with(source, source.code, reader.whole_word(at.word))
  end
end

local function merged(...)
  local items, seen = {}, {}

  for _, list in ipairs({ ... }) do
    for _, item in ipairs(list) do
      local place = source_text.comparable(item.filename) .. ":" .. item.lnum

      if not seen[place] then
        seen[place] = true
        items[#items + 1] = {
          filename = item.filename,
          bufnr = item.bufnr,
          lnum = item.lnum,
          col = item.col,
          text = vim.trim(item.text),
        }
      end

      if #items >= search_job.MAX_RESULTS then
        return items, true
      end
    end
  end

  return items, false
end

-- done(hits): the uses of a #define that clangd_asm sees in the file and the headers it includes.
local function macro_uses(at, done)
  definition_navigation.preprocessed(at, function(defined)
    local client = clangd_asm.client(at.source.buf)

    if #defined == 0 or not client or not client:supports_method("textDocument/references") then
      return done(defined)
    end

    clangd_asm.request(client, "textDocument/references", at, { includeDeclaration = true }, function(used)
      done(vim.list_extend(defined, used))
    end)
  end)
end

-- done(hits): an index's answer, else ripgrep's over the project, and the word's tags.
local function project_uses(at, done)
  local index = indexes.index(vim.fs.dirname(at.source.file))

  local function finish(hits)
    local tags = indexes.tags(at.source.buf, at.word, function()
      return true
    end)

    done(vim.list_extend(hits, tags))
  end

  if index then
    return finish(index.uses(at.word))
  end

  indexes.ripgrep(at.source.buf, at.word, finish)
end

local function show(at, hits, truncated)
  local is_local_label = at.word:sub(1, 1) == "L" and at.source.code[at.row]:sub(at.first - 1, at.first - 1) == "."
  local name = (is_local_label and "." or "") .. at.word

  if #hits == 0 then
    return vim.notify(("No references to %s"):format(name), vim.log.levels.INFO)
  end

  local title = (truncated and "first %d references to %s" or "%d references to %s"):format(#hits, name)

  require("features.editor.code_search.results_picker").open(title, hits, name)
end

function M.references()
  local at = source_text.word_at_cursor()

  if not at then
    return vim.notify("No word under the cursor", vim.log.levels.INFO)
  end

  local in_buffer = local_uses(at)

  if in_buffer then
    return show(at, (merged(in_buffer)))
  end

  macro_uses(at, function(of_macro)
    project_uses(at, function(in_project)
      if not source_text.is_current(at) then
        return
      end

      -- The lines as they are now, unsaved changes included; in C those outside the templates too.
      local pattern = reader.whole_word(at.word)
      local own = rows_with(at.source, at.source.code, pattern)

      if at.source.inline or at.in_comment then
        vim.list_extend(own, rows_with(at.source, at.source.lines, pattern))
      end

      show(at, merged(of_macro, own, in_project))
    end)
  end)
end

return M
