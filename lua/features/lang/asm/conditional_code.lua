-- Which lines of a file its own conditions keep from assembler: the C part of a header (#ifndef __ASSEMBLER__, the #else
-- of #ifdef __ASSEMBLER__) and #if 0. What depends on anything else counts as seen, since only the build knows it.
local M = {}

-- Macros whose state is the same in every assembler file: compilers define __ASSEMBLER__ for one, and projects older than
-- that a name of their own.
local STATES = {
  __ASSEMBLER__ = true,
  __ASSEMBLY__ = true,
  _ASMLANGUAGE = true,
  LOCORE = true,
  _LOCORE = true,
  __cplusplus = false,
}

local function tokens_of(expression)
  local tokens, at = {}, 1

  expression = expression:gsub("/%*.-%*/", " "):gsub("//.*$", ""):gsub("/%*.*$", "")
  while at <= #expression do
    local token = expression:match("^%s+", at)
      or expression:match("^[%a_][%w_]*", at)
      or expression:match("^%d[%w_]*", at)
      or expression:match("^&&", at)
      or expression:match("^||", at)
      or expression:sub(at, at)

    if not token:find("^%s") then
      tokens[#tokens + 1] = token
    end

    at = at + #token
  end

  return tokens
end

-- The values are true, false and nil for what only the build knows; each reader returns one and where it stopped.
local read_or

-- Past what belongs to an operand that is not understood: a comparison, a call's arguments.
local function skip_operand(tokens, at)
  local depth = 0

  while tokens[at] do
    local token = tokens[at]

    if depth == 0 and (token == "&&" or token == "||" or token == ")") then
      break
    end

    depth = depth + (token == "(" and 1 or token == ")" and -1 or 0)
    at = at + 1
  end

  return at
end

local function read_operand(tokens, at)
  local token, value = tokens[at], nil

  if token == "!" then
    value, at = read_operand(tokens, at + 1)
    if value ~= nil then
      value = not value
    end

    return value, at
  elseif token == "(" then
    value, at = read_or(tokens, at + 1)
    at = at + 1
  elseif token == "defined" then
    local is_in_parentheses = tokens[at + 1] == "("

    value = STATES[tokens[at + (is_in_parentheses and 2 or 1)] or ""]
    at = at + (is_in_parentheses and 4 or 2)
  elseif token then
    value = STATES[token]
    if token:find("^%d") then
      value = (tonumber(token:match("^0[xX]%x+") or token:match("^%d+")) or 1) ~= 0
    end

    at = at + 1
  end

  local after = skip_operand(tokens, at)

  if after > at then
    return nil, after
  end

  return value, at
end

local function read_and(tokens, at)
  local value

  value, at = read_operand(tokens, at)
  while tokens[at] == "&&" do
    local other

    other, at = read_operand(tokens, at + 1)
    if value == false or other == false then
      value = false
    else
      value = value and other
    end
  end

  return value, at
end

read_or = function(tokens, at)
  local value

  value, at = read_and(tokens, at)
  while tokens[at] == "||" do
    local other

    other, at = read_and(tokens, at + 1)
    if value or other then
      value = true
    elseif value == nil or other == nil then
      value = nil
    end
  end

  return value, at
end

-- Whether the condition of an #if line holds for assembler: true, false, or nil for what only the build knows.
---@param directive string
---@param expression string
---@return boolean?
function M.value(directive, expression)
  if directive == "ifdef" or directive == "elifdef" then
    expression = ("defined(%s)"):format(expression:match("[%w_]+") or "")
  elseif directive == "ifndef" or directive == "elifndef" then
    expression = ("!defined(%s)"):format(expression:match("[%w_]+") or "")
  end

  return (read_or(tokens_of(expression), 1))
end

---@class conditional_branch
---@field value boolean? whether the branch is seen, nil where only the build knows
---@field was_seen boolean? whether it or an earlier one of the same #if is

-- Follows a directive through the branches that are open.
---@param stack conditional_branch[]
---@param directive string
---@param expression string
---@return boolean whether the directive opens, changes or closes a branch
local function follow(stack, directive, expression)
  local branch = stack[#stack]

  if directive:find("^if") then
    local value = M.value(directive, expression)

    stack[#stack + 1] = { value = value, was_seen = value }
  elseif directive == "endif" then
    stack[#stack] = nil
  elseif directive:find("^el") and branch then
    local value = directive == "else" or M.value(directive, expression)

    -- A branch is left out once an earlier one was taken for sure.
    if branch.was_seen then
      value = false
    elseif branch.was_seen == nil and value then
      value = nil
    end

    branch.value = value
    if value or branch.was_seen then
      branch.was_seen = true
    elseif value == nil then
      branch.was_seen = nil
    end
  else
    return false
  end

  return true
end

-- The ranges of lines that assembler does not see, first and last line each.
---@param lines string[]
---@return integer[][]
function M.hidden(lines)
  local ranges, hidden_from = {}, nil
  local stack = {} ---@type conditional_branch[]

  local function is_left_out()
    for _, branch in ipairs(stack) do
      if branch.value == false then
        return true
      end
    end

    return false
  end

  for lnum, line in ipairs(lines) do
    local directive, expression

    if line:find("#", 1, true) then
      directive, expression = line:match("^%s*#%s*(%l+)(.*)$")
    end

    if directive and follow(stack, directive, expression) then
      local is_hidden = is_left_out()

      if is_hidden and not hidden_from then
        hidden_from = lnum + 1
      elseif not is_hidden and hidden_from then
        ranges[#ranges + 1] = { hidden_from, lnum - 1 }
        hidden_from = nil
      end
    end
  end

  if hidden_from then
    ranges[#ranges + 1] = { hidden_from, #lines }
  end

  return ranges
end

-- The names that are defined for every assembler file: a compiler is given them where the project does not say how it
-- assembles one.
---@return string[]
function M.defined_names()
  local names = {}

  for name, is_defined in pairs(STATES) do
    names[#names + 1] = is_defined and name or nil
  end

  table.sort(names)

  return names
end

-- Whether only the build knows if a line is seen: it is in a branch whose condition nothing here decides. The guard that
-- a header starts with (#ifndef NAME, #define NAME) is none; further down the same gives way to another definition.
---@param lines string[]
---@param lnum integer
---@return boolean
function M.is_conditional(lines, lnum)
  local stack, is_first = {}, true ---@type conditional_branch[], boolean

  for row = 1, lnum - 1 do
    local directive, expression = lines[row]:match("^%s*#%s*(%l+)(.*)$")

    if directive then
      follow(stack, directive, expression)
    end

    if directive and is_first then
      local name = directive == "ifndef" and expression:match("[%w_]+")

      is_first = false
      if name and (lines[row + 1] or ""):find("^%s*#%s*define%s+" .. name .. "%f[^%w_]") then
        stack[1].value = true
      end
    end
  end

  for _, branch in ipairs(stack) do
    if branch.value == nil then
      return true
    end
  end

  return false
end

---@param ranges integer[][]
---@param lnum integer
---@return boolean
function M.is_hidden(ranges, lnum)
  for _, range in ipairs(ranges) do
    if lnum >= range[1] and lnum <= range[2] then
      return true
    end
  end

  return false
end

return M
