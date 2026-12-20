-- What gd, gr and K read from a buffer: the assembler in it, line for line and column for column, and the word under
-- the cursor. In an assembler file that is everything but the comments; in C, the templates of its asm statements, and
-- the macros a header holds for assembler files, from .macro to .endm.
local inline_templates = require("features.lang.asm.inline_templates")
local statement_reader = require("features.lang.asm.statement_reader")

local M = {}

local PREPROCESSOR_DIRECTIVES = {
  include = true,
  include_next = true,
  define = true,
  undef = true,
  ["if"] = true,
  ifdef = true,
  ifndef = true,
  elif = true,
  elifdef = true,
  elifndef = true,
  ["else"] = true,
  endif = true,
  error = true,
  warning = true,
  pragma = true,
  line = true,
  ident = true,
}

-- Where a comment starts, from POS on, that the preprocessor does not know: x86's and RISC-V's #, ARM's @. Only with
-- blanks around it, since #16 and @PLT are operands; a line that starts with # and no directive is one too.
local function assembler_comment(line, pos)
  local directive = line:match("^%s*#%s*([%a_%d]*)")

  if directive then
    local is_directive = PREPROCESSOR_DIRECTIVES[directive] or directive:find("^%d")

    return not is_directive and line:find("#", pos, true) or nil
  end

  local blank = line:find("%s[#@]%f[%s%z]", pos)

  return blank and blank + 1
end

-- The rows that start inside a /* comment */ that an earlier row opened. Of a search's hit only its own line is known, and
-- the middle of such a comment shows nothing of it. Whole files are asked about by the hundred, so the text is crossed
-- from one mark to the next.
---@param text string
---@return table<integer, true>
function M.rows_in_comments(text)
  local rows, row, pos, in_comment = {}, 1, 1, false

  while true do
    local first, last = text:find(in_comment and "*/" or "/*", pos, true)
    local passed = text:sub(pos, last)
    local _, newlines = passed:gsub("\n", "")

    if in_comment then
      for inside = row + 1, row + newlines do
        rows[inside] = true
      end
    end

    if not first then
      return rows
    end

    local line = passed:match("^.*\n(.*)$") or passed
    local _, quotes = line:gsub('"', "")

    -- None in a string ("dir/*") or behind //.
    if in_comment or (quotes % 2 == 0 and not line:find("//", 1, true)) then
      in_comment = not in_comment
    end

    row, pos = row + newlines, last + 1
  end
end

-- Comments blanked column for column, so what is left is code and every column still means the same.
---@param lines string[]
---@return string[]
function M.without_comments(lines)
  local code, in_comment, continued = {}, false, false

  for i, line in ipairs(lines) do
    local parts, pos = {}, 1

    while pos <= #line do
      if in_comment then
        local _, close = line:find("*/", pos, true)
        local stop = close or #line

        parts[#parts + 1] = (" "):rep(stop - pos + 1)
        pos, in_comment = stop + 1, close == nil
      else
        local start = line:find("/[*/]", pos)
        -- In a macro's continued lines # is the preprocessor's.
        local other = not continued and assembler_comment(line, pos)

        if other and (not start or other < start) then
          start = other
        end

        if not start then
          parts[#parts + 1] = line:sub(pos)

          break
        end

        parts[#parts + 1] = line:sub(pos, start - 1)
        in_comment = line:sub(start, start + 1) == "/*"
        if not in_comment then
          parts[#parts + 1] = (" "):rep(#line - start + 1)

          break
        end

        parts[#parts + 1] = "  "
        pos = start + 2
      end
    end

    code[i] = table.concat(parts)
    continued = line:find("\\%s*$") ~= nil
  end

  return code
end

-- The .macro to .endm blocks of a C file, the first and last line of each. One without its .endm is none yet.
---@param lines string[]
---@return integer[][]
function M.macro_blocks(lines)
  local blocks, depth, first = {}, 0, nil

  for i, line in ipairs(lines) do
    if line:find(".macro", 1, true) and line:find("^%s*%.macro%s") then
      depth = depth + 1
      first = first or i
    elseif first and line:find("^%s*%.endm%f[^%w_]") then
      depth = depth - 1
      if depth == 0 then
        blocks[#blocks + 1], first = { first, i }, nil
      end
    end
  end

  return blocks
end

---@class asm_source
---@field buf integer
---@field file string
---@field fileless integer? the buffer, where no file holds its text: piped in, never written, a commit's version
---@field lines string[]
---@field code string[]
---@field inline inline_assembly? in C
---@field blocks integer[][]? in C: its macro_blocks

local latest = {}

---@param buf integer
---@return asm_source
function M.of(buf)
  local file = vim.api.nvim_buf_get_name(buf)
  local state = ("%d %d %s %s"):format(buf, vim.api.nvim_buf_get_changedtick(buf), vim.bo[buf].filetype, file)

  if latest.state == state then
    return latest.source
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local source = { buf = buf, file = file, lines = lines }

  source.fileless = vim.fn.filereadable(file) == 0 and buf or nil

  if vim.bo[buf].filetype == "asm" then
    source.code = M.without_comments(lines)
  else
    source.inline = inline_templates.read(lines)
    source.code = source.inline.code
    source.blocks = M.macro_blocks(lines)

    for _, block in ipairs(source.blocks) do
      for i, line in ipairs(M.without_comments(vim.list_slice(lines, block[1], block[2]))) do
        source.code[block[1] + i - 1] = line
      end
    end
  end

  latest = { state = state, source = source }

  return source
end

-- How the assembler around a word writes its registers. In C each asm statement speaks for itself: a file may hold one
-- for every architecture.
local function register_style(source, statement)
  local owner = statement or source

  if owner.register_style == nil then
    local first, last = 1, #source.code

    if statement then
      first = source.inline.position(statement.templates[1].first)
      last = source.inline.position(statement.templates[#statement.templates].last)
    end

    local is_intel = source.file:lower():find("%.asm$") ~= nil

    owner.register_style = is_intel and "x86" or statement_reader.register_style(source.code, first, last) or false
  end

  return owner.register_style or nil
end

-- The first word of LINE that ends at COLUMN or after it.
local function word_from(line, column)
  local first, last = line:find("[%w_]+")

  while first and last < column do
    first, last = line:find("[%w_]+", last + 1)
  end

  return first, last
end

local function in_macro_block(source, row)
  for _, block in ipairs(source.blocks or {}) do
    if row >= block[1] and row <= block[2] then
      return true
    end
  end

  return false
end

---@class asm_word
---@field source asm_source
---@field win integer
---@field row integer
---@field column integer the cursor's, 1-based
---@field first integer
---@field last integer
---@field word string
---@field in_comment boolean
---@field wants_uses boolean? for gr: a comment's word is looked for in every file, as the code's are
---@field role "register"|"keyword"|"directive"|"number"|"string"|"instruction"|nil why it names no symbol
---@field statement asm_statement? in C, around a template's word
---@field operand { name: string?, offset: integer }? in C, when the word is an operand's own name, outside the template
---@field included included_files? what the buffer includes, once it was asked for (definition_lookup.lua)

-- The word under the cursor, or the next one on the line, as <cword> finds it. nil without one, and in C outside a
-- .macro, an asm statement's template and its operands' names.
---@return asm_word?
function M.word_at_cursor()
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  local row, column = unpack(vim.api.nvim_win_get_cursor(win))

  column = column + 1

  local source = M.of(buf)
  local line = source.lines[row] or ""
  local first, last = word_from(line, column)
  local statement, operand
  local is_c = source.inline ~= nil and not in_macro_block(source, row)

  if first and is_c then
    local offset = source.inline.offset(row, math.max(column, first))

    statement = inline_templates.statement_around(source.inline, offset)
    if statement then
      -- The word of "\tmov" is mov.
      line = source.code[row]
      first, last = word_from(line, math.max(column, first))
      statement = first and inline_templates.statement_around(source.inline, source.inline.offset(row, first))
    else
      statement, operand = inline_templates.declared_operand(source.inline, offset)
    end
  end

  if not first or (is_c and not statement) then
    return nil
  end

  local in_comment = not is_c and source.code[row]:sub(first, first) == " "
  local has_role = not in_comment and not operand

  return {
    source = source,
    win = win,
    row = row,
    column = column,
    first = first,
    last = last,
    word = line:sub(first, last),
    in_comment = in_comment,
    role = has_role and statement_reader.reserved_as(source.code[row], first, last, register_style(source, statement))
      or nil,
    statement = statement,
    operand = operand,
  }
end

-- For a word of a comment the same word in the buffer's code, the next one or else the last one before: there it has the
-- meaning that the comment speaks of. AT itself where the code does not hold it, or the cursor is in no comment.
---@param at asm_word
---@return asm_word
function M.in_code(at)
  if not at.in_comment then
    return at
  end

  local source, pattern, row = at.source, statement_reader.whole_word(at.word), nil

  for lnum, line in ipairs(source.code) do
    if line:find(pattern) then
      row = lnum
      if lnum >= at.row then
        break
      end
    end
  end

  if not row then
    return at
  end

  local first = assert(source.code[row]:find(pattern))
  local last = first + #at.word - 1

  return vim.tbl_extend("force", at, {
    row = row,
    column = first,
    first = first,
    last = last,
    in_comment = false,
    role = statement_reader.reserved_as(source.code[row], first, last, register_style(source, nil)),
  })
end

-- Whether the cursor is still where AT found its word: an answer that comes later must not move it.
---@param at asm_word
function M.is_current(at)
  return vim.api.nvim_get_current_win() == at.win
    and vim.api.nvim_win_get_buf(at.win) == at.source.buf
    and vim.deep_equal(vim.api.nvim_win_get_cursor(at.win), { at.row, at.column - 1 })
end

return M
