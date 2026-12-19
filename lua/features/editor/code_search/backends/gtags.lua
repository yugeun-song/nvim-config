-- GNU Global from the buffer's directory (global -x, -rx, -sx, -gx, -Px).
local search_job = require("features.editor.code_search.search_job")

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

local WIN = vim.fn.has("win32") == 1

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
function M.argv(flag, pattern)
  local argv = { "global", "--result=grep", "-a" }

  if flag then
    argv[#argv + 1] = flag
  end

  return vim.list_extend(argv, { "--", pattern })
end

-- The hits in global's output lines.
---@param lines string[]
---@return { filename: string, lnum: integer, text: string, file_only: boolean? }[]
function M.hits(lines)
  local hits = {}

  for _, line in ipairs(lines) do
    local path, lnum, text = line:match("^(.-):(%d+):(.*)$")

    if path and not (WIN and path:match("^[/\\][/\\]")) then
      hits[#hits + 1] = {
        filename = vim.fs.normalize(path, { expand_env = false }),
        lnum = tonumber(lnum),
        text = vim.trim(text),
      }
    end
  end

  return hits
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
  return search_job.lines(M.argv(kind.flag, pattern), ctx.dir, function(lines, result, truncated)
    if result.code ~= 0 and not truncated then
      return done(nil, search_job.failure("gtags", result), vim.log.levels.ERROR)
    end

    local entries = M.hits(lines)

    for _, entry in ipairs(entries) do
      entry.file_only = kind.name == "path"
    end

    if truncated then
      return done(entries, ("gtags: only the first %d hits; narrow the pattern"):format(#entries), vim.log.levels.WARN)
    end

    done(entries)
  end)
end

return M
