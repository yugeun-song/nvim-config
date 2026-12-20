-- gd and K in assembler, and in the templates of GNU C inline assembly, where the language server sees a string: the
-- jump, the picker and the preview of what definition_lookup.lua finds.
local lookup = require("features.lang.asm.definition_lookup")
local reader = require("features.lang.asm.statement_reader")
local source_text = require("features.lang.asm.source_text")

local M = {}

local PREVIEW_LINES = 12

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

  lookup.definitions(at, function(items, is_preprocessed)
    if not source_text.is_current(at) then
      return
    elseif #items > 0 then
      return open(items, at)
    elseif is_preprocessed then
      return vim.notify(("%s is defined by the compiler or its command line"):format(at.word), vim.log.levels.INFO)
    elseif at.role or lookup.local_reference(at) then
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

  lookup.definitions(at, function(items, is_preprocessed)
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
