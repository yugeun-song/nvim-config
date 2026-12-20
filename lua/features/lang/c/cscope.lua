-- cscope for the C family: which database answers for a buffer, its output read line by line and held to the files as
-- they are now, and cscope_maps.nvim held to both. <leader>i, :CodeSearch and the keys of assembler
-- (lua/features/lang/asm/) ask through here.
local outdated_index = require("features.editor.code_search.outdated_index")
local source_file = require("features.util.source_file")
local statement_reader = require("features.lang.asm.statement_reader")

local M = {}

local QUERY_PATIENCE_MS = 2000

-- cscope's -L query numbers for the queries made here.
local QUERIES = { symbol = "0", definition = "1", file = "7" }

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
  local lines = source_file.lines(path)

  if not lines then
    return true
  end

  local is_continued = false

  for _, line in ipairs(lines) do
    if line:find(pattern) and (is_continued or not statement_reader.only_used(line, pattern)) then
      return true
    end

    is_continued = line:find("\\%s*$") ~= nil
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

-- What cscope prints for a file in DIR, waited for at most QUERY_PATIENCE_MS.
---@param query "symbol"|"definition"|"file"
---@param word string
---@param dir string
---@return { filename: string, lnum: integer, text: string, context: string }[] hits
---@return string? database
local function ask(query, word, dir)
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
      path = path:gsub("^%./", "")
      hits[#hits + 1] = {
        filename = vim.fn.isabsolutepath(path) == 1 and path or vim.fs.joinpath(base, path),
        lnum = tonumber(lnum),
        text = text,
        context = context,
      }
    end
  end

  return hits, database
end

-- Every symbol hit, or the definitions as cscope sees them, where they are now.
---@param query "symbol"|"definition"
---@param word string
---@param dir string
---@return { filename: string, lnum: integer, text: string, context: string }[] hits
---@return string[] gone the files the database names that are no more
function M.query(query, word, dir)
  local hits, database = ask(query, word, dir)

  if not database then
    return {}, {}
  end

  -- A use whose line was edited still holds the word; a definition's is known by its text alone.
  return outdated_index.current(hits, database, { text = true, word = query == "symbol" and word or nil })
end

-- The files a database in DIR or above it knows under this name, which may start with directories.
---@param name string
---@param dir string
---@return string[]
function M.files(name, dir)
  return vim.tbl_map(function(hit)
    return hit.filename
  end, (ask("file", (name:gsub("[^%w/_-]", ".")), dir)))
end

-- cscope_maps' hits, a line number a string in each, where they are now. A hit of find f names a file and no line.
local function held_to_files(found, database, op)
  local hits = vim.tbl_map(function(item)
    return { filename = item.filename, lnum = tonumber(item.lnum), text = line_of(item), item = item }
  end, found)

  local current, gone = outdated_index.current(hits, database, op == "f" and {} or { text = true })

  return vim.tbl_map(function(hit)
    return vim.tbl_extend("force", hit.item, { lnum = tostring(hit.lnum) })
  end, current),
    gone
end

-- cscope_maps.nvim, set up with OPTS: each query reads the current buffer's database, one line of another form does not
-- lose the rest, no hit leads to a file or a line that is gone, and find g drops what only looks like a definition in
-- assembler.
function M.setup(opts)
  require("cscope_maps").setup(opts)
  require("features.util.telescope_exact").guard_cscope()

  local cscope = require("cscope")
  local results = require("cscope_maps.utils.ret_codes")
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

    local rc, found = get_result(op_n, op_s, symbol, hide_log)

    if not database or not found then
      return rc, found
    end

    local hits, gone = held_to_files(found, database, op_s)

    if not hide_log then
      outdated_index.report(database, gone)
    end

    if #hits == 0 then
      require("cscope_maps.utils.log").warn(("no results for 'cscope find %s %s'"):format(op_s, symbol), hide_log)

      return results.NO_RESULTS, nil
    elseif op_s ~= "g" then
      return rc, hits
    end

    local kept = M.real_definitions(hits, symbol)

    return rc, #kept > 0 and kept or hits
  end

  -- The line of a tag for :Cstag. Its own version passes the tags file's pattern and path to rg where an option is read
  -- (--pre=<command> would run), and on Windows opens a share.
  ---@diagnostic disable-next-line: duplicate-set-field
  cscope.tag_get_info = function(tag)
    local hit = require("features.editor.code_search.backends.ctags").reader(0)(tag)

    return hit and { { lnum = tostring(hit.lnum), text = hit.text } } or {}
  end
end

return M
