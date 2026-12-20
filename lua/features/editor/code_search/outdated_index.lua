-- An index keeps what it read while the files it names are deleted, renamed and edited: cscope.out, GTAGS and tags say
-- where a name was when they were built. Here their hits are held to the files as they are now, as Vim holds a tag to
-- its search pattern: a hit in a file that is gone is dropped, and a line that moved is found again by what it says.
local source_file = require("features.util.source_file")

local M = {}

-- Finding where lines moved stops after this long; the hits left stay where the index has them.
local READING_BUDGET_NS = 300 * 1e6

-- The lines that hold a word. Those that may define it start in the first column, where Vim too looks for a tag whose
-- address no longer fits (:help tag-search).
---@param lines string[]
---@param word string
---@param is_definition boolean?
---@return integer[]
function M.lines_holding(lines, word, is_definition)
  local pattern = "%f[%w_]" .. vim.pesc(word) .. "%f[^%w_]"
  local found = {}

  for lnum, line in ipairs(lines) do
    if line:find(pattern) and (not is_definition or line:find("^[#%a_]")) then
      found[#found + 1] = lnum
    end
  end

  return found
end

-- The one of LNUMS nearest to LNUM that is not taken.
---@param lnums integer[]
---@param lnum integer
---@param taken table<integer, boolean>?
---@return integer?
function M.nearest(lnums, lnum, taken)
  local best

  for _, candidate in ipairs(lnums) do
    if not (taken and taken[candidate]) and (not best or math.abs(candidate - lnum) < math.abs(best - lnum)) then
      best = candidate
    end
  end

  return best
end

-- What a line says, without the comments and blanks that cscope does not keep.
local function said(line)
  line = line:gsub("/%*.-%*/", ""):gsub("//.*$", ""):gsub("/%*.*$", "")

  return (line:gsub("%s", ""))
end

local function lines_saying(file, text)
  if not file.saying then
    file.saying = {}
    for lnum, line in ipairs(file.lines) do
      local key = said(line)

      file.saying[key] = file.saying[key] or {}
      table.insert(file.saying[key], lnum)
    end
  end

  local key = said(text)

  return key ~= "" and file.saying[key] or {}
end

---@class hit_evidence what a hit's line is known again by; with none of it only the file counts
---@field text boolean? the index keeps what the line said
---@field word string? the line must hold this word
---@field is_definition boolean? and define it

-- The hit where its line is now, nil when no line stands for it any more. No two hits get the same line.
local function moved(hit, file, evidence)
  if file.lines == nil then
    file.lines = source_file.lines(hit.filename) or false
  end

  if not file.lines then
    return hit
  end

  local lnum = evidence.text and M.nearest(lines_saying(file, hit.text), hit.lnum, file.taken)

  if not lnum and evidence.word then
    file.holding = file.holding or M.lines_holding(file.lines, evidence.word, evidence.is_definition)
    lnum = M.nearest(file.holding, hit.lnum, file.taken)
  end

  if not lnum then
    return nil
  end

  file.taken[lnum] = true

  return vim.tbl_extend("force", hit, { lnum = lnum, text = vim.trim(file.lines[lnum]) })
end

---@param stat uv.fs_stat.result
---@param than uv.fs_stat.result
---@return boolean
function M.is_newer(stat, than)
  return stat.mtime.sec > than.mtime.sec or (stat.mtime.sec == than.mtime.sec and stat.mtime.nsec > than.mtime.nsec)
end

-- The hits of an index as the files are now. A file no newer than the index is as the index says.
---@param hits { filename: string, lnum: integer, text: string }[]
---@param index string the file the index is in
---@param evidence hit_evidence
---@return table[] current
---@return string[] gone the files the index names that are no more
function M.current(hits, index, evidence)
  local built = vim.uv.fs_stat(index)
  local deadline = vim.uv.hrtime() + READING_BUDGET_NS
  local files, current, gone = {}, {}, {}

  for _, hit in ipairs(hits) do
    local file = files[hit.filename]

    if not file then
      local stat = source_file.stat(hit.filename)
      local is_changed = stat and not vim.tbl_isempty(evidence) and (not built or M.is_newer(stat, built))

      file = { is_gone = not stat, is_changed = is_changed, taken = {} }
      files[hit.filename] = file
      if file.is_gone then
        gone[#gone + 1] = hit.filename
      end
    end

    if file.is_changed and vim.uv.hrtime() < deadline then
      current[#current + 1] = moved(hit, file, evidence)
    elseif not file.is_gone then
      current[#current + 1] = hit
    end
  end

  return current, gone
end

local reported = {}

-- Says once, for an index as it stands, that files it names are gone: what came in their place it does not know either.
---@param index string
---@param gone string[]
function M.report(index, gone)
  local stat = #gone > 0 and vim.uv.fs_stat(index)
  local version = stat and ("%s %d"):format(index, stat.mtime.sec)

  if not version or reported[version] then
    return
  end

  reported[version] = true

  local others = #gone > 1 and (" and %d more are"):format(#gone - 1) or " is"
  local message = "%s is outdated: %s%s gone. Build it again, since it does not know newer files either."

  vim.notify(
    message:format(vim.fn.fnamemodify(index, ":~:."), vim.fn.fnamemodify(gone[1], ":~:."), others),
    vim.log.levels.WARN
  )
end

return M
