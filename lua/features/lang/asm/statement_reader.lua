-- How a line of GNU assembler uses a word: whether it can only be a use, spells a definition, or may become one
-- through a macro; which word names no symbol at all; and what a numeric label or a macro's parameter refers to.
-- Lines are read as text, one at a time. CODE is a buffer's lines with everything that is not assembler blanked, so a
-- column means the same in both (source_text.lua).
local vocabulary = require("features.lang.asm.registers_and_keywords")

local M = {}

local NAMING_DIRECTIVES = { "set", "equ", "equiv", "eqv", "macro", "comm", "lcomm", "thumb_set", "weakref" }

function M.in_assembler(path)
  return path:find("%.[sS]x?$") ~= nil
end

function M.in_header(path)
  return path:find("%.h%a*$") ~= nil
end

-- Assigned symbols are a linker script's definitions: file.lds, file.ld, file.lds.S before the preprocessor, and the
-- headers they share, vmlinux.lds.h.
function M.in_linker_script(path)
  return path:find("%.lds?$") ~= nil or path:find("%.lds%.[hS]$") ~= nil
end

-- A pattern that finds SYMBOL as a whole word.
function M.whole_word(symbol)
  return "%f[%w_]" .. vim.pesc(symbol) .. "%f[^%w_]"
end

-- The statement around an occurrence, up to it and without its labels. A string may hold statements too:
-- ALTERNATIVE "jmp target", "", FEATURE.
local function statement_before(before)
  local _, quotes = before:gsub('"', "")
  local statement, labels = before:match(quotes % 2 == 1 and '[^;"]*$' or "[^;]*$"), 1

  while labels > 0 do
    statement, labels = statement:gsub("^%s*[%w_.$\\@()]+:", "", 1)
  end

  return statement
end

M.statement_before = statement_before

-- Whether what follows BEFORE is in a string that a directive takes: .ascii "text", .section name, "ax".
local function in_directive_string(before)
  local _, quotes = before:gsub('"', "")

  if quotes % 2 == 0 then
    return false
  end

  local statement = before:gsub('"[^"]*"', ""):match("[^;]*$"):gsub("^%s*[%w_.$]+:", "")

  return statement:find("^%s*%.%a") ~= nil
end

-- Whether this occurrence of a word in assembler can only be a use. Anything else may define it: a
-- label, an assignment, .req, a macro parameter, or the argument of a macro that emits a label.
function M.used_here(line, first, last)
  local before, after = line:sub(1, first - 1), line:sub(last + 1)

  if before:find("\\$") then
    return true
  elseif
    line:find("^%s*#")
    or after:find("^%s*:")
    or after:find("^%s*[+%-*/|&<>]*=")
    or after:find("^%s+%.%a")
    or after:find("^[.$\\]")
  then
    return false
  end

  local statement = statement_before(before)

  if statement:find("^%s*%.$") then
    return true
  elseif statement:find("^%s*$") then
    return after:find("^%s*[,;%)]") == nil and after:find("%S") ~= nil
  elseif statement:find("^%s*%.macro%f[%s]") then
    -- The default of a parameter (target = name) is a use.
    return statement:find("=%s*$") ~= nil
  elseif before:find("[*+%-/%%$#~!&|^%[]%s*$") then
    return true
  elseif statement:find("^%s*[%w_.$]+%s*%(") then
    return false
  end

  return before:find("%(%s*$") ~= nil
    or after:find("^%s*[%)%]*+%-/%%|&^]") ~= nil
    or (after:find("^%s*%(") ~= nil and (statement:find(",") ~= nil or after:find("^%s*%(%s*%%") ~= nil))
end

function M.only_used(line, pattern)
  local first, last = line:find(pattern)

  if not first then
    return false
  end

  while first do
    if not M.used_here(line, first, last) then
      return false
    end

    first, last = line:find(pattern, last + 1)
  end

  return true
end

-- The preprocessor's directive that a row belongs to, "if" or "define" say; a directive may go on over several rows.
---@param code string[]
---@param row integer
---@return string?
function M.directive_at(code, row)
  while row > 1 and code[row - 1]:find("\\%s*$") do
    row = row - 1
  end

  return code[row]:match("^%s*#%s*(%l+)")
end

-- Whether this occurrence spells a definition. It only adds answers, so a form it misses costs nothing.
function M.spelled_here(line, first, last)
  local before, after = line:sub(1, first - 1), line:sub(last + 1)

  if line:find("^%s*#") then
    return before:find("^%s*#%s*define%s+$") ~= nil
  end

  local statement = statement_before(before)

  -- In a macro a name goes on after the word: .Lskip\@:, \name\()_end:.
  after = after:gsub("^\\[%w_\\@()]*", "")
  if statement:find("^%s*%.?$") then
    return after:find("^%s*[:=]") ~= nil or vocabulary.ALIAS_DIRECTIVES[after:match("^%s+%.(%a+)%f[^%w_]")] ~= nil
  elseif statement:find("^%s*[%a_][%w_]*%s*%(%s*$") then
    -- A macro that only spells the symbol for the system: _C_LABEL(name): and C_SYMBOL_NAME(name:).
    return after:find("^%s*%)%s*:") ~= nil or after:find("^%s*:%s*%)") ~= nil
  end

  for _, directive in ipairs(NAMING_DIRECTIVES) do
    if statement:find("^%s*%." .. directive .. "%s+%.?$") then
      return true
    end
  end

  return false
end

function M.spelled(line, pattern)
  local first, last = line:find(pattern)

  while first do
    if M.spelled_here(line, first, last) then
      return true
    end

    first, last = line:find(pattern, last + 1)
  end

  return false
end

-- The names that LINE defines for the assembler, as spelled_here sees them.
---@return string[]
function M.names_spelled(line)
  local names = {}

  -- Most lines say at a glance that they define nothing: no label, assignment or directive.
  if line:find("^%s*#") or not line:find("[:=.]") then
    return names
  end

  for first, name, after in line:gmatch("%f[%w_]()([%a_][%w_]*)()") do
    if M.spelled_here(line, first, after - 1) then
      names[#names + 1] = name
    end
  end

  return names
end

-- Whether LINE gives the word a meaning of its own: #define, .macro, .req, .set or an assignment, not a label.
function M.redefines(line, pattern)
  local first, last = line:find(pattern)

  while first do
    if M.spelled_here(line, first, last) and not line:find("^%s*:", last + 1) then
      return true
    end

    first, last = line:find(pattern, last + 1)
  end

  return false
end

-- How assembler writes its registers: "percent" with a % before each, as AT&T's x86 does, so that a bare name is none;
-- "x86" without one, but x86's only; nil where these lines do not say.
---@param code string[]
---@param first integer
---@param last integer
---@return "percent"|"x86"|nil
function M.register_style(code, first, last)
  for row = first, last do
    if code[row]:find("%.intel_syntax%f[^%w_]") then
      return "x86"
    end

    for name in code[row]:gmatch("%%(%a%w*)") do
      if vocabulary.is_x86_register(name) then
        return "percent"
      end
    end
  end
end

-- Why the word at FIRST to LAST names no symbol: "register", "keyword", "directive", "number", "string", or
-- "instruction" for the word that heads a statement, which may still be a macro's. nil when it can name one.
---@param line string
---@param first integer
---@param last integer
---@param style "percent"|"x86"|nil
---@return "register"|"keyword"|"directive"|"number"|"string"|"instruction"|nil
function M.reserved_as(line, first, last, style)
  local before, word = line:sub(1, first - 1), line:sub(first, last)

  if M.spelled_here(line, first, last) or M.numeric_reference(line, first, last) then
    return nil
  elseif word:find("^%d") and (not before:find("%.$") or before:find("%f[%w_]%d+%.$")) then
    return "number"
  elseif line:find("^%s*#") then
    return (before:find("^%s*#%s*$") or word == "defined") and "directive" or nil
  elseif in_directive_string(before) then
    return "string"
  elseif before:find("[\\$]$") then
    return nil
  elseif before:find("%%$") then
    -- %rax, and RISC-V's %pcrel_hi(symbol).
    return vocabulary.is_att_register(word) and "register" or line:find("^%(", last + 1) and "keyword" or nil
  elseif before:find("@$") or (before:find(":$") and line:find("^:", last + 1)) then
    -- symbol@PLT, :lo12:symbol.
    return "keyword"
  end

  local statement = statement_before(before)

  if before:find("%.$") then
    local dotted = before:match("([%w_$\\)]*)%.[%w_.]*$")

    -- b.ne, fmv.s.x, v0.16b, p0.b: a part of the mnemonic, which is no macro's name, or of the register before it.
    if dotted ~= "" then
      local heads = statement:find("^%s*[%a_][%w_.]*%.$") ~= nil
      local is_register = vocabulary.is_register(dotted) or vocabulary.is_register(dotted .. "." .. word)

      return heads and "keyword" or is_register and "register" or nil
    end

    -- Among names that start with a dot only GAS's local labels, .L, are symbols by convention.
    return word:sub(1, 1) ~= "L" and "directive" or nil
  end

  local instruction = statement:match("^%s*([%a_.][%w_.]*)%s")

  if vocabulary.PREFIXES[(instruction or ""):lower()] then
    statement = statement:gsub("^%s*[%w_]+%s+", "", 1)
    instruction = statement:match("^%s*([%a_.][%w_.]*)%s")
  end

  local is_register = vocabulary.is_register(word) or vocabulary.is_register(line:match("^%w+%.%w+", first) or word)

  if style == "percent" then
    is_register = false
  elseif style == "x86" then
    is_register = vocabulary.is_x86_register(word)
  end

  local is_head = statement:find("^%s*$") ~= nil and not line:find("^%s*[,)]", last + 1)

  -- A register alone is the one of a C variable: register long number asm("x8").
  if is_head and not (is_register and line:find("^%s*$", last + 1)) then
    return "instruction"
  elseif is_register and not vocabulary.is_symbol_place(line, first, last, instruction) then
    return "register"
  end

  return instruction and vocabulary.is_operand_keyword(line, first, last, instruction) and "keyword" or nil
end

-- The columns where a statement of LINE starts with the numeric label NUMBER.
local function label_columns(line, number)
  local columns, pos = {}, 1

  while true do
    local first, last = line:find("%f[%w_.$]" .. number .. ":", pos)

    if not first then
      return columns
    end

    if statement_before(line:sub(1, first - 1)):find("^%s*$") then
      columns[#columns + 1] = first
    end

    pos = last + 1
  end
end

-- The numeric label reference at FIRST to LAST of LINE: its number, and "b" or "f". v0.16b and 0x1f are none.
---@return string? number, string? direction
function M.numeric_reference(line, first, last)
  local number, direction = line:sub(first, last):match("^(%d+)([bf])$")

  if not number or line:sub(1, first - 1):find("[%w_.$]$") then
    return nil
  end

  return number, direction
end

-- Where the label is that NUMBER with DIRECTION, read at row and column FIRST, refers to: the nearest of that number.
---@return integer? row, integer? column 1-based both
function M.numeric_label(code, row, first, number, direction)
  local step = direction == "b" and -1 or 1
  local last_row = direction == "b" and 1 or #code

  for at = row, last_row, step do
    local columns = label_columns(code[at], number)

    for i = step == 1 and 1 or #columns, step == 1 and #columns or 1, step do
      if at ~= row or (columns[i] - first) * step > 0 then
        return at, columns[i]
      end
    end
  end
end

-- The rows that refer to the numeric label at ROW, and that row itself.
---@return integer[]
function M.numeric_label_uses(code, row, number)
  local rows = {}

  for at, line in ipairs(code) do
    local used = at == row
    local first, last = line:find("%f[%w]" .. number .. "[bf]%f[^%w_]")

    while first and not used do
      local found, direction = M.numeric_reference(line, first, last)

      used = found ~= nil and M.numeric_label(code, at, first, number, direction) == row
      first, last = line:find("%f[%w]" .. number .. "[bf]%f[^%w_]", last + 1)
    end

    if used then
      rows[#rows + 1] = at
    end
  end

  return rows
end

-- Whether a list of parameters (a, b=5, c:req) names WORD. A default value is none of them.
local function lists(parameters, word)
  parameters = parameters:gsub("=%s*[^%s,]+", "")
  for name in parameters:gmatch("%f[^%s,%z][%w_$.]+") do
    if name == word then
      return true
    end
  end

  return false
end

-- The row that declares the parameter a line refers to: the .macro, .irp or .irpc around \WORD, or the #define whose
-- body names it.
---@return integer?
function M.parameter_row(code, row, word)
  local head = row

  while head > 1 and code[head - 1]:find("\\%s*$") do
    head = head - 1
  end

  local defined = code[head]:match("^%s*#%s*define%s+[%w_]+%(([^)]*)%)")

  if defined then
    return lists(defined, word) and head or nil
  end

  local closed = 0

  for at = row, 1, -1 do
    local line = code[at]

    if at < row and (line:find("^%s*%.endm%f[^%w_]") or line:find("^%s*%.endr%f[^%w_]")) then
      closed = closed + 1
    elseif line:find("^%s*%.macro%s") or line:find("^%s*%.irpc?%s") or line:find("^%s*%.rept%s") then
      local parameters = line:match("^%s*%.macro%s+[%w_.$]+[%s,]*(.*)$") or line:match("^%s*%.irpc?%s+([%w_$.]+)")

      if closed > 0 then
        closed = closed - 1
      elseif parameters and lists(parameters, word) then
        return at
      end
    end
  end
end

-- A macro that closes what another opened (SYM_FUNC_END, ENDPROC, endfunc) names the symbol without defining it.
function M.closes(macro)
  local name = macro:lower()

  return name:find("^end") ~= nil or name:find("_end$") ~= nil or name:find("_end_%a+$") ~= nil
end

-- The column of the C macro that is called with the word at FIRST to LAST as one of its arguments, NAME(..., word, ...).
-- nil for anything else, such as the address in leal (name - 1b)(%edi).
---@return integer?
function M.macro_around(line, first, last)
  local statement = statement_before(line:sub(1, first - 1))
  local blanks, arguments = statement:match("^(%s*)[%a_][%w_$]*%s*%((.*)$")

  -- The dot of a local label, .Lname, stands before the word.
  if not arguments or not arguments:find("^%s*%.?$") and not arguments:find(",%s*%.?$") then
    return nil
  end

  return line:find("^%s*[,)]", last + 1) and first - #statement + #blanks or nil
end

-- The macro that stands right around a word, as in _C_LABEL(name): or jmp L(name). It spells a symbol its own way: the
-- name with the system's underscore, or a local label that only shares it.
---@return string?
function M.wrapper(line, first, last)
  return line:find("^%s*:?%s*%)", last + 1) and line:sub(1, first - 1):match("([%a_][%w_]*)%s*%(%s*$") or nil
end

-- Whether that call is of a macro that closes something.
---@return boolean
function M.closes_around(line, first, last)
  local column = M.macro_around(line, first, last)

  return column ~= nil and M.closes(line:match("^[%w_$]+", column))
end

-- Whether that call may define the word, by the macro's name alone: one that opens something takes the name first, one
-- that closes something may name its end after that (SYM_DATA_END_LABEL(name, linkage, name_end)), and an alias is first
-- or last (SYM_FUNC_ALIAS(alias, name), weak_alias (name, alias)). A call in an expression, A(name) && B(other), makes
-- nothing.
---@return boolean
function M.may_make(line, first, last)
  local column = M.macro_around(line, first, last)

  if not column then
    return false
  end

  local after = ("(" .. line:sub(last + 1)):match("^%b()(.*)$") or ""
  local is_first = line:sub(column, first - 1):find("^[%w_$]+%s*%(%s*%.?$") ~= nil
  local is_statement = after:find("^%s*$") ~= nil or after:find("^%s*[;\\]") ~= nil
  local is_alias = line:match("^[%w_$]+", column):lower():find("alias", 1, true) ~= nil

  return is_statement and (is_alias or is_first ~= M.closes_around(line, first, last))
end

return M
