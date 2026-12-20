-- The files that an assembler file includes, directly or through another one, where its compile command finds them, and
-- what they define for the assembler: .macro, .set and the like, labels. A .macro is only known to the files that include
-- its definition, so the same name in any other file is another macro. #defines are clangd_asm's to answer.
local c_mode_command = require("features.lang.asm.c_mode_command")
local conditional_code = require("features.lang.asm.conditional_code")
local source_file = require("features.util.source_file")
local source_text = require("features.lang.asm.source_text")
local statement_reader = require("features.lang.asm.statement_reader")
local steps = require("features.util.steps")

local M = {}

-- No build includes so many: a guessed include directory may lead into anything.
local MAX_FILES = 2000

---@class asm_part what one file gives to the assembler
---@field includes { name: string, is_quoted: boolean, is_conditional: boolean }[]
---@field defined table<string, integer[]> the lines that define each name

-- Whether a line may define a name for the assembler: a label, an assignment or a directive at its start, an alias, or
-- several statements.
local function may_define(line)
  return line:find("^%s*[%w_.$]+%s*[:=]") ~= nil
    or line:find("^%s*%.%l") ~= nil
    or line:find(".req", 1, true) ~= nil
    or line:find(";", 1, true) ~= nil
end

-- The same of a whole text, or whether it includes anything. Generated headers are often nothing but #defines.
local function may_matter(text)
  return text:find("include", 1, true) ~= nil
    or text:find("\n[ \t]*[%w_.$]+[ \t]*[:=]") ~= nil
    or text:find("\n[ \t]*%.%l") ~= nil
    or text:find(".req", 1, true) ~= nil
end

---@param lines string[]
---@param code string[]? the same without comments, where that is known already
---@return asm_part
local function read_lines(lines, code)
  local part = { includes = {}, defined = {} }
  local hidden = conditional_code.hidden(lines)
  local depth, in_directive, defining = 0, false, {}

  for lnum, line in ipairs(lines) do
    local is_continued = in_directive
    local directive = not is_continued and line:match("^%s*#%s*(%l*)")

    if directive and directive:find("^if") then
      depth = depth + 1
    elseif directive == "endif" then
      depth = depth - 1
    end

    local opening, name

    if line:find("include", 1, true) then
      opening, name = line:match('^%s*[#.]%s*include%a*%s*(["<])([^">]+)[">]')
    end

    if name and not conditional_code.is_hidden(hidden, lnum) then
      part.includes[#part.includes + 1] = { name = name, is_quoted = opening == '"', is_conditional = depth > 0 }
    elseif not directive and not is_continued and may_define(line) and not conditional_code.is_hidden(hidden, lnum) then
      defining[#defining + 1] = lnum
    end

    in_directive = (directive or is_continued) and line:find("\\%s*$") ~= nil or false
  end

  code = code or #defining > 0 and source_text.without_comments(lines) or {}
  for _, lnum in ipairs(defining) do
    for _, name in ipairs(statement_reader.names_spelled(code[lnum])) do
      part.defined[name] = part.defined[name] or {}
      table.insert(part.defined[name], lnum)
    end
  end

  return part
end

local read = {} ---@type table<string, { version: string, part: asm_part }>

-- A file's part, read again once the file changed.
---@param path string
---@return asm_part?
local function part_of(path)
  local stat = source_file.stat(path)

  if not stat then
    return nil
  end

  local version = ("%d.%d %d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size)

  if not read[path] or read[path].version ~= version then
    local text = "\n" .. (source_file.text(path) or "")
    local lines = may_matter(text) and vim.split(text:sub(2), "\r?\n") or {}

    read[path] = { version = version, part = read_lines(lines) }
  end

  return read[path].part
end

---@param include { name: string, is_quoted: boolean }
---@param from string the directory of the file that includes it
---@param search include_search
---@param found table<string, string|false> what was found for a name so far
---@return string?
local function resolve(include, from, search, found)
  if vim.fn.isabsolutepath(include.name) == 1 then
    return source_file.stat(include.name) and include.name or nil
  end

  local beside = include.is_quoted and vim.fs.joinpath(from, include.name)

  if beside and source_file.stat(beside) then
    return beside
  end

  local key = (include.is_quoted and '"' or "<") .. include.name

  if found[key] == nil then
    found[key] = false
    for _, directories in ipairs(include.is_quoted and { search.quoted, search.angled } or { search.angled }) do
      for _, directory in ipairs(directories) do
        local path = vim.fs.joinpath(directory, include.name)

        if not found[key] and source_file.stat(path) then
          found[key] = path
        end
      end
    end
  end

  return found[key] or nil
end

---@class asm_definition
---@field filename string
---@field lnum integer
---@field text string

---@class included_files
---@field paths string[] in the order they are read
---@field directories string[] where the compile command has headers looked for
---@field is_complete boolean whether the file's own #include lines led to files
---@field definitions fun(name: string): asm_definition[]

-- What the buffer of SOURCE includes.
---@param source asm_source
---@param root string?
---@param await await
---@return included_files
function M.of(source, root, await)
  local commands = await(function(done)
    c_mode_command.for_file(source.file, root, done)
  end)

  local search = c_mode_command.include_search(commands[1])
  local own = read_lines(source.lines, source.code)
  local included = { paths = {}, directories = {}, is_complete = true }
  local seen, found, parts = {}, {}, {}
  local pace = steps.pacer(await)

  local function visit(path)
    path = vim.fs.normalize(path, { expand_env = false })
    if seen[path] or #included.paths >= MAX_FILES then
      return
    end

    seen[path] = true
    pace()
    parts[path] = part_of(path)
    if not parts[path] then
      return
    end

    included.paths[#included.paths + 1] = path
    for _, include in ipairs(parts[path].includes) do
      local target = resolve(include, vim.fs.dirname(path), search, found)

      if target then
        visit(target)
      end
    end
  end

  for _, directory in ipairs(vim.list_extend(vim.list_slice(search.quoted), search.angled)) do
    included.directories[#included.directories + 1] = vim.fs.normalize(directory, { expand_env = false })
  end

  seen[vim.fs.normalize(source.file, { expand_env = false })] = true
  for _, path in ipairs(search.forced) do
    visit(path)
  end

  for _, include in ipairs(own.includes) do
    local target = resolve(include, vim.fs.dirname(source.file), search, found)

    if target then
      visit(target)
    elseif not include.is_conditional then
      included.is_complete = false
    end
  end

  function included.definitions(name)
    local hits = {}

    for _, path in ipairs(included.paths) do
      local lnums = parts[path].defined[name] or {}
      local lines = #lnums > 0 and source_file.lines(path, lnums[#lnums]) or {}

      for _, lnum in ipairs(lnums) do
        hits[#hits + 1] = { filename = path, lnum = lnum, text = lines[lnum] or "" }
      end
    end

    return hits
  end

  return included
end

return M
