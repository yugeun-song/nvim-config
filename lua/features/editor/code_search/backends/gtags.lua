-- GNU Global from the buffer's directory (global -x, -rx, -sx, -gx, -Px).
local outdated_index = require("features.editor.code_search.outdated_index")
local search_job = require("features.editor.code_search.search_job")
local source_file = require("features.util.source_file")

local PATIENCE_MS = 2000

local M = {
  name = "gtags",
  label = "gtags",
  kinds = {
    { name = "definition", label = "definitions" },
    { name = "reference", label = "references", flag = "-r" },
    { name = "symbol", label = "symbols without a definition", flag = "-s" },
    { name = "grep", label = "grep", flag = "-g" },
    { name = "path", label = "paths", flag = "-P" },
  },
}

-- The tree whose GTAGS global reads from DIR: the nearest one above it, else $GTAGSROOT's.
---@param dir string
---@return string?
function M.root(dir)
  local gtags = require("features.util.upward_file").nearest("GTAGS", dir)

  if gtags then
    return vim.fs.dirname(gtags)
  end

  local root = vim.env.GTAGSROOT

  return root and root ~= "" and vim.uv.fs_stat(vim.fs.joinpath(root, "GTAGS")) and root or nil
end

-- global's command line for a query: FLAG is -r, -s, -g, -P, or nil for definitions.
---@param flag string?
---@param pattern string
---@return string[]
local function argv(flag, pattern)
  local args = { "global", "--result=grep", "-a" }

  if flag then
    args[#args + 1] = flag
  end

  return vim.list_extend(args, { "--", pattern })
end

-- The hits in global's output lines.
---@param lines string[]
---@return { filename: string, lnum: integer, text: string }[]
local function hits_in(lines)
  local hits = {}

  for _, line in ipairs(lines) do
    local path, lnum, text = line:match("^(.-):(%d+):(.*)$")

    if path and not source_file.is_share(path) then
      hits[#hits + 1] = {
        filename = vim.fs.normalize(path, { expand_env = false }),
        lnum = tonumber(lnum),
        text = text,
      }
    end
  end

  return hits
end

-- The hits as the files are now, for a query's flag. global shows the text that is at a hit's old line today, or another
-- file's when the file is gone, so a line is known again only by the word it must hold. For -g it reads the files
-- themselves, and -P names no line.
---@param hits table[]
---@param dir string
---@param flag string?
---@param pattern string
---@return table[] current
---@return string[] gone the files the index names that are no more
---@return string index
local function held_to_files(hits, dir, flag, pattern)
  local index = vim.fs.joinpath(M.root(dir) or dir, "GTAGS")
  local word = flag ~= "-g" and flag ~= "-P" and pattern:match("^[%w_]+$")
  local evidence = word and { word = word, is_definition = flag == nil } or {}
  local current, gone = outdated_index.current(hits, index, evidence)

  return current, gone, index
end

-- global's answer for a file in DIR, waited for at most PATIENCE_MS.
---@param flag string?
---@param pattern string
---@param dir string
---@return table[] hits
---@return string[] gone the files the index names that are no more
function M.query(flag, pattern, dir)
  if pattern == "" or vim.fn.executable("global") == 0 or not M.root(dir) then
    return {}, {}
  end

  local ran, result = pcall(function()
    return vim.system(argv(flag, pattern), { cwd = dir, text = true }):wait(PATIENCE_MS)
  end)

  if not ran or result.code ~= 0 then
    return {}, {}
  end

  local hits = hits_in(vim.split(result.stdout or "", "\n", { trimempty = true }))
  local current, gone = held_to_files(hits, dir, flag, pattern)

  return current, gone
end

function M.offer(ctx)
  if vim.fn.executable("global") == 0 then
    return nil, "global is not on PATH"
  end

  local root = M.root(ctx.dir)

  if not root then
    return nil, ("no GTAGS for %s"):format(vim.fn.fnamemodify(ctx.dir, ":~"))
  end

  return vim.fn.fnamemodify(root, ":~")
end

function M.search(kind, pattern, ctx, done)
  return search_job.lines(argv(kind.flag, pattern), ctx.dir, function(lines, result, truncated)
    if result.code ~= 0 and not truncated then
      return done(nil, search_job.failure("gtags", result), vim.log.levels.ERROR)
    end

    local entries, gone, index = held_to_files(hits_in(lines), ctx.dir, kind.flag, pattern)

    outdated_index.report(index, gone)
    for _, entry in ipairs(entries) do
      entry.file_only, entry.text = kind.name == "path", vim.trim(entry.text)
    end

    if truncated then
      return done(entries, ("gtags: only the first %d hits; narrow the pattern"):format(#lines), vim.log.levels.WARN)
    end

    done(entries)
  end)
end

return M
