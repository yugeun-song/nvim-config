-- What a macro's call does to a name that it is given: whether it defines the name, as SYM_FUNC_START(name), ENTRY(name)
-- and a .macro that holds \name: do, and whether other files can use the name then. clangd_asm says what a C macro's
-- call expands to; a .macro's is followed here.
local preprocessor = require("features.lang.asm.preprocessor")
local reader = require("features.lang.asm.statement_reader")

local M = {}

-- How deep .macros that call each other are followed, and through how many lines in all: each may call the next often.
local MAX_DEPTH = 8
local MAX_LINES = 20000

local EXPORTING = { globl = true, global = true, weak = true, comm = true }

-- Whether a statement's directive lets other files use the names it lists.
---@param statement string
---@return boolean
function M.exports(statement)
  return EXPORTING[statement:match("^%s*%.(%a+)")] == true
end

---@class macro_effect
---@field defines boolean
---@field exports boolean
---@field is_guess boolean a macro's name spoke for it: nothing said what it expands to

---@class gas_macro
---@field parameters string what follows its name
---@field body string

-- The .macro that starts at line FIRST of LINES.
---@param lines string[] without comments
---@param first integer
---@return gas_macro
function M.read(lines, first)
  local depth, body = 0, {}

  for lnum = first, #lines do
    local line = lines[lnum]

    if line:find("^%s*%.macro%s") then
      depth = depth + 1
    elseif line:find("^%s*%.endm%f[^%w_]") then
      depth = depth - 1
      if depth == 0 then
        break
      end
    end

    if lnum > first then
      body[#body + 1] = line
    end
  end

  return {
    parameters = lines[first]:match("^%s*%.macro%s+[%w_.$]+[%s,]*(.*)$") or "",
    body = table.concat(body, "\n"),
  }
end

-- Arguments as gas separates them, by commas or blanks. A string and what is in parentheses stay whole.
local function split(text)
  local function whole(part)
    return (part:gsub("[%s,]", "\0"))
  end

  text = vim.trim(text:gsub('"[^"]*"', whole):gsub("%b()", whole))
  text = text:gsub("%s*=%s*", "="):gsub("%s*,%s*", ","):gsub("%s+", ",")

  return vim.split(text, ",", { plain = true })
end

-- The parameters that a call gives WORD to, by place or as name=WORD.
local function parameters_given(macro, arguments, word)
  local names, taking = split(macro.parameters), {}

  for i, argument in ipairs(split(arguments)) do
    local name, value = argument:match("^([%w_.$]+)=(.*)$")

    name = name or (names[i] or ""):match("^[%w_.$]+")
    if name and (value or argument) == word then
      taking[#taking + 1] = name
    end
  end

  return taking
end

-- What statements do to WORD. MACRO_OF finds a .macro by its name; WAY says how deep the statements are and how many lines
-- were read on the way.
---@param text string
---@param word string
---@param macro_of fun(name: string): gas_macro?
---@param way { depth: integer, lines: integer }?
---@return macro_effect
function M.follow(text, word, macro_of, way)
  local effect = { defines = false, exports = false, is_guess = false }
  local pattern = reader.whole_word(word)

  way = way or { depth = 0, lines = 0 }
  for statement in text:gmatch("[^;`\n]+") do
    way.lines = way.lines + 1
    -- clangd may set the dot of a directive apart.
    statement = statement:gsub("^%s*%.%s+", ".")

    local first, last = statement:find(pattern)
    local call = first and reader.statement_before(statement .. " ") or ""
    local name, arguments = call:match("^%s*([%a_][%w_.$]*)%s*(.*)$")
    local macro = name and way.depth < MAX_DEPTH and way.lines < MAX_LINES and macro_of(name) or nil

    effect.defines = effect.defines or (first ~= nil and reader.spelled(statement, pattern))
    if M.exports(call) then
      effect.exports = true
    elseif name and reader.macro_around(statement, first, last) then
      -- A C macro's call that clangd did not expand, in a .macro's body.
      effect.defines = effect.defines or reader.may_make(statement, first, last)
      effect.exports, effect.is_guess = true, true
    elseif macro then
      for _, parameter in ipairs(parameters_given(macro, arguments, word)) do
        local body = macro.body:gsub("\\" .. vim.pesc(parameter) .. "%f[^%w_.$]", word):gsub("\\%(%)", "")

        way.depth = way.depth + 1
        for key, value in pairs(M.follow(body, word, macro_of, way)) do
          effect[key] = effect[key] or value
        end

        way.depth = way.depth - 1
      end
    end
  end

  return effect
end

-- done(effect): what the call around an occurrence of WORD does to it, nil where no macro is called with it.
---@param source asm_source
---@param row integer
---@param first integer
---@param last integer
---@param macro_of fun(name: string): gas_macro?
---@param done fun(effect: macro_effect?)
function M.effect(source, row, first, last, macro_of, done)
  local line = source.code[row]
  local word = line:sub(first, last)
  local column = reader.macro_around(line, first, last)

  if not column then
    local statement = reader.statement_before(line:sub(1, first - 1))
    local name = statement:match("^%s*([%a_][%w_.$]*)%s")

    if not name or not macro_of(name) then
      return done(nil)
    end

    return done(M.follow(statement .. line:sub(first):match("^[^;]*"), word, macro_of))
  end

  preprocessor.expansion(source, row, column, function(text)
    if text then
      return done(text ~= "" and M.follow(text, word, macro_of) or nil)
    end

    done({ defines = reader.may_make(line, first, last), exports = true, is_guess = true })
  end)
end

return M
