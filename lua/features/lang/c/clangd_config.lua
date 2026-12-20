-- What clangd's configuration files say of a file's compile database (https://clangd.llvm.org/config): the .clangd of each
-- directory above the file, the inner ones over the outer ones, and the user's config.yaml over all of them. Only what
-- that takes is read: the fragments of a file, the paths each is for, and CompileFlags: CompilationDatabase.
local source_file = require("features.util.source_file")

local M = {}

local IS_WINDOWS = vim.fn.has("win32") == 1
local FOLDS_CASE = IS_WINDOWS or vim.fn.has("mac") == 1

-- People and tools write these; a larger file is something else.
local MAX_BYTES = 4 * 1024 * 1024

---@class clangd_fragment
---@field matches string[]? regular expressions, of which a path must match one
---@field excludes string[]? and none of these
---@field database string? a directory, "Ancestors" or "None"

local function unquoted(text)
  return (vim.trim(text):gsub("^([\"'])(.*)%1$", "%2"))
end

-- A value, or the list [a, b].
local function values_in(text)
  local list = text:match("^%[(.*)%]$")

  return vim.tbl_map(unquoted, list and vim.split(list, ",", { trimempty = true }) or { text })
end

local function read_key(fragment, section, key, value)
  if section == "If" and (key == "PathMatch" or key == "PathExclude") then
    local field = key == "PathMatch" and "matches" or "excludes"

    fragment[field] = fragment[field] or {}
    vim.list_extend(fragment[field], value ~= "" and values_in(value) or {})

    return fragment[field]
  elseif section == "CompileFlags" and key == "CompilationDatabase" and value ~= "" then
    fragment.database = unquoted(value)
  end
end

---@param text string
---@return clangd_fragment[]
function M.fragments(text)
  local fragments, fragment = {}, {}
  local section, list

  for line in vim.gsplit(text, "\r?\n") do
    line = line:gsub("^%s*#.*$", ""):gsub("%s+#.*$", "")

    local indent, key, value = line:match("^(%s*)(%a+):%s*(.-)%s*$")
    local item = line:match("^%s+%-%s+(.-)%s*$")

    if line:find("^%-%-%-") then
      fragments[#fragments + 1] = fragment
      fragment, section, list = {}, nil, nil
    elseif key and indent == "" then
      section, list = key, nil

      -- If: { PathMatch: .*\.h }
      local inner_key, inner_value = value:match("^{%s*(%a+):%s*(.-)%s*}$")

      if inner_key then
        read_key(fragment, section, inner_key, inner_value)
      end
    elseif key then
      list = read_key(fragment, section, key, value)
    elseif item and list then
      list[#list + 1] = unquoted(item)
    end
  end

  fragments[#fragments + 1] = fragment

  return vim.tbl_filter(function(each)
    return each.database ~= nil
  end, fragments)
end

local read = {} ---@type table<string, { version: string, fragments: clangd_fragment[] }>

-- The fragments of a configuration file that name a database, read again once the file changed.
local function fragments_of(path)
  local stat = vim.uv.fs_stat(path)

  if not stat or stat.type ~= "file" or stat.size > MAX_BYTES then
    return {}
  end

  local version = ("%d.%d %d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size)

  if not read[path] or read[path].version ~= version then
    local file = io.open(path, "rb")

    read[path] = { version = version, fragments = M.fragments(file and file:read("*a") or "") }
    if file then
      file:close()
    end
  end

  return read[path].fragments
end

-- Where clangd looks for the user's configuration.
local function user_config()
  if IS_WINDOWS then
    return vim.fs.joinpath(vim.env.LOCALAPPDATA or "", "clangd", "config.yaml")
  elseif vim.fn.has("mac") == 1 then
    return vim.fs.joinpath(vim.uv.os_homedir() or "", "Library", "Preferences", "clangd", "config.yaml")
  end

  local base = vim.env.XDG_CONFIG_HOME

  if not base or base == "" then
    base = vim.fs.joinpath(vim.uv.os_homedir() or "", ".config")
  end

  return vim.fs.joinpath(base, "clangd", "config.yaml")
end

-- The text that every match of an expression starts with. Most name a project's directory, and most files are in another.
local function literal_start(expression)
  local start, at = {}, 1

  while at <= #expression do
    local escaped = expression:match("^\\(%p)", at)
    local character = escaped or expression:match("^[%w%s/_,:-]", at)
    local after = at + (escaped and 2 or 1)

    if not character or expression:find("^[*?{|]", after) then
      break
    end

    start[#start + 1] = character
    at = after
  end

  -- An alternative outside of parentheses need not start so.
  return expression:find("|", 1, true) and not expression:find("(", 1, true) and "" or table.concat(start)
end

local compiled = {} ---@type table<string, { start: string, regex: vim.regex? }>

-- Whether a whole path matches one of clangd's regular expressions, POSIX extended ones. Vim's "very magic" ones mean the
-- same but for a few characters that stand for themselves there. Its automaton engine (\\%#=2) takes no longer for an
-- expression that a project wrote to take long.
local function matches(path, expressions)
  for _, expression in ipairs(expressions) do
    local known = compiled[expression]

    if not known then
      local case = FOLDS_CASE and "\\c" or "\\C"
      local ok, regex = pcall(vim.regex, "\\%#=2\\v" .. case .. "^(" .. expression:gsub("[<>=@%%~&]", "\\%0") .. ")$")

      known = { start = FOLDS_CASE and "" or literal_start(expression), regex = ok and regex or nil }
      compiled[expression] = known
    end

    if known.regex and vim.startswith(path, known.start) and known.regex:match_str(path) then
      return true
    end
  end

  return false
end

-- The configurations for the files of a directory, the one that decides last.
---@param dir string
---@param known table<string, table[]> those of the directories asked for before
---@return { from: string?, fragments: clangd_fragment[] }[]
local function configurations(dir, known)
  if not known[dir] then
    local above = vim.fs.dirname(dir)
    local list = above ~= dir and vim.list_slice(configurations(above, known)) or {}
    local fragments = fragments_of(vim.fs.joinpath(dir, ".clangd"))

    if #fragments > 0 then
      list[#list + 1] = { from = dir, fragments = fragments }
    end

    known[dir] = list
  end

  return known[dir]
end

-- The directory whose compile database clangd is told to use for FILE, false where it is told to use none, nil where
-- nothing is said: it then looks in the directories above the file.
---@param file string
---@param known table? what was found for other files; give the same table to ask for many at once
---@return string|false|nil
function M.database_directory(file, known)
  known = known or {}
  known.configurations = known.configurations or {}
  known.user = known.user or fragments_of(user_config())

  local database, base

  local function apply(fragments, from)
    local named = from and vim.fs.relpath(from, file) or file

    for _, fragment in ipairs(fragments) do
      if
        (not fragment.matches or matches(named, fragment.matches))
        and not (fragment.excludes and matches(named, fragment.excludes))
      then
        database, base = fragment.database, from
      end
    end
  end

  for _, configuration in ipairs(configurations(vim.fs.dirname(file), known.configurations)) do
    apply(configuration.fragments, configuration.from)
  end

  apply(known.user, nil)

  if not database or database == "Ancestors" then
    return nil
  elseif database == "None" then
    return false
  end

  local directory = vim.fn.isabsolutepath(database) == 1 and database or vim.fs.joinpath(base or "", database)

  return not source_file.is_share(directory) and directory
end

return M
