-- cscope for the C family: which database answers for a buffer, its output read line by line, and cscope_maps.nvim
-- held to both. <leader>i, :CodeSearch and the keys of assembler (lua/features/lang/asm/) ask through here.
local statement_reader = require("features.lang.asm.statement_reader")

local M = {}

local QUERY_PATIENCE_MS = 2000

-- cscope's -L query numbers for the queries made here.
local QUERIES = { symbol = "0", definition = "1" }

-- filename, function, line number, text. cscope also prints lines of another form: a message ("File does not have
-- expected format"), or the rest of a file that holds control characters.
local HIT = "^(%S+) (%S+) (%d+) (.*)$"

-- The cscope.out nearest DIR, so one tree never answers for another.
---@param dir string
---@return string?
function M.database(dir)
  local database = require("features.util.upward_file").nearest("cscope.out", dir)

  return database and vim.fs.normalize(database, { expand_env = false })
end

-- Where the current buffer's queries start: its file's directory, else the working directory.
local function current_dir()
  local file = vim.bo.buftype == "" and vim.api.nvim_buf_get_name(0) or ""

  return file ~= "" and vim.fs.dirname(file) or vim.fn.getcwd()
end

-- cscope_maps' text is <<function>> and the line.
local function line_of(hit)
  return (hit.text:gsub("^<<.->>%s*", ""))
end

-- cscope can miss the line that defines a word (a label, .set) and mark only its uses in that file.
local function may_define(path, pattern)
  local stat = vim.uv.fs_stat(path)
  local file = stat and stat.type == "file" and io.open(path, "rb")

  if not file then
    return true
  end

  local text = file:read("*a")
  local continued = false

  file:close()

  for line in (text .. "\n"):gmatch("(.-)\n") do
    if line:find(pattern) and (continued or not statement_reader.only_used(line, pattern)) then
      return true
    end

    continued = line:find("\\%s*$") ~= nil
  end

  return false
end

-- cscope lexes assembler as C, where a mnemonic or an operand can read as a definition. A hit goes
-- only when its line proves a use and its file leaves the word nowhere else to be defined.
function M.real_definitions(hits, symbol)
  local pattern = statement_reader.whole_word(symbol)
  local used, open_files, defining = {}, {}, {}

  for _, hit in ipairs(hits) do
    if statement_reader.in_assembler(hit.filename) and statement_reader.only_used(line_of(hit), pattern) then
      used[hit] = true
    else
      open_files[hit.filename] = true
    end
  end

  return vim.tbl_filter(function(hit)
    if not used[hit] then
      return true
    elseif open_files[hit.filename] then
      return false
    end

    if defining[hit.filename] == nil then
      defining[hit.filename] = may_define(hit.filename, pattern)
    end

    return defining[hit.filename]
  end, hits)
end

-- Whether cscope can answer for files in DIR.
function M.available(dir)
  return vim.fn.executable("cscope") == 1 and M.database(dir) ~= nil
end

-- cscope's answer for a file in DIR, at most QUERY_PATIENCE_MS long: every symbol hit, or the definitions as cscope
-- sees them.
---@param query "symbol"|"definition"
---@param word string
---@param dir string
---@return { filename: string, lnum: integer, text: string, context: string }[]
function M.query(query, word, dir)
  local database = M.database(dir)

  if not database or word == "" or word:sub(1, 1) == "-" or vim.fn.executable("cscope") == 0 then
    return {}
  end

  local base, name = vim.fs.dirname(database), vim.fs.basename(database)
  local ran, result = pcall(function()
    return vim
      .system({ "cscope", "-dL", "-" .. QUERIES[query], word, "-f", name }, { cwd = base, text = true })
      :wait(QUERY_PATIENCE_MS)
  end)

  if not ran or result.code ~= 0 then
    return {}
  end

  local hits = {}

  for line in (result.stdout or ""):gmatch("[^\n]+") do
    local path, context, lnum, text = line:match(HIT)

    if path then
      hits[#hits + 1] = {
        filename = vim.fn.isabsolutepath(path) == 1 and path or vim.fs.joinpath(base, path),
        lnum = tonumber(lnum),
        text = text,
        context = context,
      }
    end
  end

  return hits
end

-- The lines of a tag's file that match its address, as cscope_maps' :Cstag lists them. Its own version passes the tags
-- file's pattern and path to rg where an option is read (--pre=<command> would run), and on Windows opens a share.
local function tag_lines(tag)
  if type(tag) ~= "table" or type(tag.filename) ~= "string" or type(tag.cmd) ~= "string" then
    return {}
  end

  local is_share = vim.fn.has("win32") == 1 and tag.filename:match("^[/\\][/\\]") ~= nil

  if tag.filename == "" or tag.filename:sub(1, 1) == "-" or is_share then
    return {}
  end

  local argv = vim.fn.executable("rg") == 1 and { "rg", "--no-config" }
    or vim.fn.executable("grep") == 1 and { "grep" }
    or nil

  if not argv then
    return {}
  end

  local pattern = tag.cmd:gsub("^/", ""):gsub("/$", ""):gsub("[\\~?*|{\\[()%-%.%+]", "\\%0")
  local result = vim.system(vim.list_extend(argv, { "-n", "--", pattern, tag.filename }), { text = true }):wait()
  local found = {}

  for line in (result.stdout or ""):gmatch("[^\n]+") do
    local lnum, text = line:match("^(%d+):(.*)$")

    if lnum then
      found[#found + 1] = { lnum = lnum, text = text }
    end
  end

  return found
end

-- cscope_maps.nvim, set up with OPTS: each query reads the current buffer's database, one line of another form does not
-- lose the rest, and find g drops what only looks like a definition in assembler.
function M.setup(opts)
  require("cscope_maps").setup(opts)
  require("features.util.telescope_exact").guard_cscope()

  local cscope = require("cscope")
  local get_result, parse_output = cscope.get_result, cscope.parse_output

  ---@diagnostic disable-next-line: duplicate-set-field
  cscope.parse_output = function(output, base)
    local lines = {}

    for line in output:gmatch("[^\n]+") do
      if line:find(HIT) then
        lines[#lines + 1] = line
      end
    end

    return parse_output(table.concat(lines, "\n"), base)
  end

  ---@diagnostic disable-next-line: duplicate-set-field
  cscope.get_result = function(op_n, op_s, symbol, hide_log)
    local database = M.database(current_dir())

    vim.g.cscope_maps_db_file = database and database .. "::@" or nil

    local rc, hits = get_result(op_n, op_s, symbol, hide_log)

    if op_s ~= "g" or not hits then
      return rc, hits
    end

    local kept = M.real_definitions(hits, symbol)

    return rc, #kept > 0 and kept or hits
  end

  ---@diagnostic disable-next-line: duplicate-set-field
  cscope.tag_get_info = tag_lines
end

return M
