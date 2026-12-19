-- GNU C inline assembly: where the asm statements of a C, C++ or CUDA file are, the text of their templates, and their
-- operands. Read from the text itself, not from a syntax tree: an asm statement in a macro's body reads like any
-- other, and an error elsewhere in the file costs nothing.
local M = {}

-- asm, __asm__, and macros that stand for it and take the same arguments: the kernel's asm_inline, asm_goto_output.
local KEYWORD = "%f[%w_]_*asm%f[^%a][%w_]*"

local QUALIFIERS = {
  volatile = true,
  __volatile__ = true,
  __volatile = true,
  inline = true,
  __inline__ = true,
  __inline = true,
  ["goto"] = true,
  const = true,
}

-- The sections between an asm statement's colons.
local TEMPLATE, OUTPUTS, INPUTS, LABELS = 1, 2, 3, 5

-- The end of the string literal that opens at I, and where its content starts and ends: at its line's end when nothing
-- closes it there. C++'s raw strings too.
local function string_literal(text, i)
  local delimiter = text:sub(i - 1, i - 1) == "R" and text:match('^"([^%s()\\]*)%(', i)

  if delimiter then
    local first, last = text:find(")" .. delimiter .. '"', i, true)

    return last or #text, i + #delimiter + 2, (first or #text + 1) - 1
  end

  local at = i + 1

  while true do
    local stop = text:find('[\\"\n]', at)

    if not stop then
      return #text, i + 1, #text
    elseif text:sub(stop, stop) ~= "\\" then
      return stop, i + 1, stop - 1
    end

    at = stop + 2
  end
end

-- The last offset of the character literal that opens at I; I itself for C++'s digit separator (1'000).
local function character_literal(text, i)
  return select(2, text:find("^'\\?.[^'\n]*'", i)) or i
end

-- The offset after the comment that opens at I, or I when none does.
local function skip_comment(text, i)
  local two = text:sub(i, i + 1)

  if two == "/*" then
    return (select(2, text:find("*/", i + 2, true)) or #text) + 1
  elseif two == "//" then
    return text:find("\n", i, true) or #text + 1
  end

  return i
end

-- Past blanks, comments and the backslashes that continue a macro's lines.
local function skip_blanks(text, i)
  while true do
    local from = i

    i = skip_comment(text, text:find("[^%s\\]", i) or #text + 1)
    if i == from then
      return i
    end
  end
end

-- The end of the next asm keyword from POS on that is code: not in a string, a character or a comment.
local function next_keyword(text, pos)
  local first, last = text:find(KEYWORD, pos)

  while first do
    local at = text:find("[\"'/]", pos)

    if not at or at > first then
      return last
    end

    local c = text:sub(at, at)

    if c == '"' then
      pos = string_literal(text, at) + 1
    elseif c == "'" then
      pos = character_literal(text, at) + 1
    else
      pos = math.max(skip_comment(text, at), at + 1)
    end

    if pos > first then
      first, last = text:find(KEYWORD, pos)
    end
  end
end

---@class asm_template
---@field first integer where a string's content starts
---@field last integer
---@field after "macro"|"argument"|nil what precedes the string: a macro (LOCK_PREFIX "addl %1, %0"), the opening or a
--- comma of a macro's arguments (ALTERNATIVE("nop", "lfence", ...)), or another string

---@class asm_statement
---@field templates asm_template[]
---@field operands { name: string?, offset: integer }[] outputs, inputs, then an asm goto's labels: the order %0 counts
---@field is_extended boolean whether a colon follows the template, which makes % special in it
---@field is_closed boolean whether the text holds its end
---@field last integer

-- The asm statement whose keyword ends before I, or nil when it is none.
---@return asm_statement?
local function statement_at(text, i)
  i = skip_blanks(text, i)

  while QUALIFIERS[text:match("^[%a_][%w_]*", i)] do
    i = skip_blanks(text, i + #text:match("^[%a_][%w_]*", i))
  end

  if text:sub(i, i) ~= "(" then
    return nil
  end

  local statement = { templates = {}, operands = {}, is_extended = false, is_closed = false, last = #text }
  local section, depth, starts = TEMPLATE, 0, true
  local after

  i = skip_blanks(text, i + 1)
  while i <= #text do
    local c = text:sub(i, i)
    local is_operand = section == OUTPUTS or section == INPUTS or section == LABELS

    if starts and is_operand and not c:find("[:),]") then
      local name = section == LABELS and text:match("^[%a_][%w_]*", i) or text:match("^%[%s*([%w_]+)%s*%]", i)

      statement.operands[#statement.operands + 1] = { name = name, offset = i }
      starts = false
    end

    if c == '"' then
      local last, from, to = string_literal(text, i)

      if section == TEMPLATE then
        statement.templates[#statement.templates + 1] = { first = from, last = to, after = after }
      end

      i, after = last, nil
    elseif c == "'" then
      i = character_literal(text, i)
    elseif c:find("[%a_]") then
      local word = text:match("^[%w_]+", i)

      i = i + #word - 1
      if not word:find("^[LuU]?8?R?$") then
        after = "macro"
      end
    elseif c:find("[%(%[{]") then
      depth, after = depth + 1, "argument"
    elseif c:find("[%)%]}]") then
      if depth == 0 then
        statement.is_closed, statement.last = true, i

        break
      end

      depth, after = depth - 1, "macro"
    elseif c == "," then
      starts, after = starts or depth == 0, "argument"
    elseif depth == 0 and c == ":" then
      section, starts, statement.is_extended = section + 1, true, true
    end

    i = skip_blanks(text, i + 1)
  end

  return #statement.templates > 0 and statement or nil
end

-- A template's text as the assembler gets it, in as many columns: \n ends a statement, \t is blank.
local function unescaped(content)
  return (
    content:gsub("\\(.)", function(escaped)
      return escaped == "n" and "; " or escaped == "\n" and " \n" or escaped:find('["\\\\]') and " " .. escaped or "  "
    end)
  )
end

---@class asm_statements
---@field text string the lines, joined
---@field statements asm_statement[]
---@field offset fun(row: integer, column: integer): integer
---@field position fun(offset: integer): integer, integer row and column, 1-based both

---@param lines string[]
---@return asm_statements
function M.statements(lines)
  local text = table.concat(lines, "\n")
  local starts, at = {}, 1

  for i, line in ipairs(lines) do
    starts[i], at = at, at + #line + 1
  end

  local statements, last = {}, next_keyword(text, 1)

  while last do
    local statement = statement_at(text, last + 1)

    statements[#statements + 1] = statement
    last = next_keyword(text, (statement and statement.last or last) + 1)
  end

  return {
    text = text,
    statements = statements,
    offset = function(row, column)
      return starts[row] + column - 1
    end,
    position = function(offset)
      local low, high = 1, #starts

      while low < high do
        local middle = math.ceil((low + high) / 2)

        if starts[middle] <= offset then
          low = middle
        else
          high = middle - 1
        end
      end

      return low, offset - starts[low] + 1
    end,
  }
end

---@class inline_assembly: asm_statements
---@field code string[] the lines with everything but the templates' assembler blanked

---@param lines string[]
---@return inline_assembly
function M.read(lines)
  local inline = M.statements(lines)
  local text, parts, from = inline.text, {}, 1

  for _, statement in ipairs(inline.statements) do
    for _, template in ipairs(statement.templates) do
      parts[#parts + 1] = text:sub(from, template.first - 1):gsub("[^\n]", " ")
      parts[#parts + 1] = unescaped(text:sub(template.first, template.last))
      from = template.last + 1
    end
  end

  parts[#parts + 1] = text:sub(from):gsub("[^\n]", " ")
  ---@cast inline inline_assembly
  inline.code = vim.split(table.concat(parts), "\n", { plain = true })

  return inline
end

-- The asm statement whose template holds OFFSET.
---@param inline inline_assembly
---@param offset integer
---@return asm_statement?
function M.statement_around(inline, offset)
  for _, statement in ipairs(inline.statements) do
    for _, template in ipairs(statement.templates) do
      if offset >= template.first and offset <= template.last then
        return statement
      end
    end
  end
end

-- The asm statement and its operand whose [name] holds OFFSET.
---@param inline inline_assembly
---@param offset integer
---@return asm_statement? statement, { name: string?, offset: integer }? operand
function M.declared_operand(inline, offset)
  for _, statement in ipairs(inline.statements) do
    for _, operand in ipairs(statement.operands) do
      if operand.name and offset >= operand.offset and offset <= operand.offset + #operand.name + 1 then
        return statement, operand
      end
    end
  end
end

-- The operand that LINE names at COLUMN of a template: %[name], %3, %w[name], an asm goto's %l[label]. A macro may
-- write the modifier between two strings, "%" #w "[name]", which leaves blanks here.
---@param statement asm_statement
---@param line string
---@param column integer
---@return { name: string?, offset: integer }? operand, boolean is_reference
function M.operand(statement, line, column)
  for first, name, last in line:gmatch("()%%%a?%s*%[([%w_]+)%]()") do
    if column >= first and column < last then
      for _, operand in ipairs(statement.operands) do
        if operand.name == name then
          return operand, true
        end
      end

      return nil, true
    end
  end

  for first, number, last in line:gmatch("()%%%a?%s*(%d+)()") do
    if column >= first and column < last and line:sub(first - 1, first - 1) ~= "%" then
      return statement.operands[tonumber(number) + 1], true
    end
  end

  return nil, false
end

-- Where a statement's template refers to OPERAND, by name or by number: rows and columns, 1-based both.
---@param inline inline_assembly
---@param statement asm_statement
---@param operand { name: string?, offset: integer }
---@return integer[][]
function M.operand_uses(inline, statement, operand)
  local uses = {}
  local first = inline.position(statement.templates[1].first)
  local last = inline.position(statement.templates[#statement.templates].last)

  for row = first, last do
    local line = inline.code[row]
    local column, stop = line:find("%%%a?%s*[%[%d]")

    while column do
      if M.operand(statement, line, column) == operand then
        uses[#uses + 1] = { row, column }
      end

      column, stop = line:find("%%%a?%s*[%[%d]", stop + 1)
    end
  end

  return uses
end

return M
