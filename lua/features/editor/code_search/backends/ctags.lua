-- Neovim's tag search over the buffer's 'tags' files (those <C-]> reads), listed as <<name>> and the tag's line.
local outdated_index = require("features.editor.code_search.outdated_index")
local search_job = require("features.editor.code_search.search_job")
local source_file = require("features.util.source_file")

local M = {
  name = "ctags",
  label = "ctags",
  kinds = { { name = "tag", label = "tag name" } },
}

local PATTERN_SPECIALS = [[\.*$^~[]]

function M.offer(ctx)
  local files = vim.api.nvim_buf_call(ctx.buf, vim.fn.tagfiles)

  if #files == 0 then
    return nil, ("no tags file from %s through 'tags'"):format(vim.fn.fnamemodify(ctx.dir, ":~"))
  end

  local first = vim.fn.fnamemodify(files[1], ":p:~:.")

  return #files > 1 and ("%s and %d more"):format(first, #files - 1) or first
end

-- Vim's tags for a regular expression, matched with its case, as the buffer's 'tags' finds them. With a language server
-- Neovim sets a 'tagfunc' that asks the server instead.
---@param buf integer
---@param regex string
---@return table[] tags
---@return string? err
function M.tags(buf, regex)
  local found, tags

  vim.api.nvim_buf_call(buf, function()
    local tagcase, tagfunc = vim.bo.tagcase, vim.bo.tagfunc

    vim.bo.tagcase, vim.bo.tagfunc = "match", ""
    found, tags = pcall(vim.fn.taglist, regex, vim.api.nvim_buf_get_name(buf))
    vim.bo.tagcase, vim.bo.tagfunc = tagcase, tagfunc
  end)

  if not found then
    return {}, tostring(tags)
  end

  return tags
end

-- The tags of this very name.
---@param buf integer
---@param name string
---@return table[]
function M.named(buf, name)
  return (M.tags(buf, "^" .. vim.fn.escape(name, PATTERN_SPECIALS) .. "$"))
end

-- The lines a tag's search pattern finds. ctags writes it in a form of its own: /^literal text$/, / and \ escaped.
local function lines_matching(pattern, lines)
  local head = pattern:sub(1, 1) == "^"
  local tail = pattern:sub(-1) == "$" and pattern:sub(-2, -2) ~= "\\"
  local literal = pattern:sub(head and 2 or 1, tail and -2 or -1):gsub("\\(.)", "%1")
  local found = {}

  for lnum, line in ipairs(lines) do
    local is_hit

    if head and tail then
      is_hit = line == literal
    elseif head then
      is_hit = line:sub(1, #literal) == literal
    elseif tail then
      is_hit = line:sub(-#literal) == literal
    else
      is_hit = line:find(literal, 1, true) ~= nil
    end

    if is_hit then
      found[#found + 1] = lnum
    end
  end

  return found
end

-- A tag's address: a line number, a search pattern in ctags' form, or both.
---@return integer? number
---@return string? pattern
local function address_of(tag)
  local address = tostring(tag.cmd)

  return tonumber(tag.line) or tonumber(address:match("^%d+")),
    address:match("^%d*;?/(.*)/$") or address:match("^%d*;?%?(.*)%?$")
end

-- Where a tag leads in its file as it is now, nil when nothing there is the tag's any more: the line its pattern finds,
-- wherever that moved, else the line of its number if the name is on it, else one that may define the name. A name that
-- is on no line (CONFIG_SMP for "config SMP", what a macro makes) keeps its number.
---@param tag table an entry of taglist()
---@param lines string[] its file's
---@return integer?
local function line_of(tag, lines)
  local number, pattern = address_of(tag)
  local found

  if pattern then
    found = outdated_index.nearest(lines_matching(pattern, lines), number or 1)
  elseif #outdated_index.lines_holding({ lines[number] }, tag.name) > 0 then
    found = number
  end

  return found
    or outdated_index.nearest(outdated_index.lines_holding(lines, tag.name, true), number or 1)
    or not pattern and lines[number] and number
    or nil
end

-- The newest of a buffer's tags files: a tag does not say which one it comes from.
local function newest_tags_file(buf)
  local newest

  for _, path in ipairs(vim.api.nvim_buf_call(buf, vim.fn.tagfiles)) do
    local stat = vim.uv.fs_stat(path)

    if stat and (not newest or outdated_index.is_newer(stat, newest)) then
      newest = stat
    end
  end

  return newest
end

-- A function that gives a buffer's tags as hits in their files as they are now, nil for one whose file or line is gone.
---@param buf integer
---@return fun(tag: table): { filename: string, lnum: integer, text: string, kind: string? }?
function M.reader(buf)
  local built, files = newest_tags_file(buf), {}

  return function(tag)
    if type(tag.filename) ~= "string" or tag.filename == "" or source_file.is_share(tag.filename) then
      return nil
    end

    -- taglist() names a file absolutely or from the working directory.
    local path = vim.fs.normalize(vim.fn.fnamemodify(tag.filename, ":p"), { expand_env = false })
    local stat = source_file.stat(path)

    if not stat then
      return nil
    end

    local number, pattern = address_of(tag)
    local lines, lnum = files[path], nil

    if tag.kind == "F" or tag.kind == "file" then
      lnum = 1
    elseif number and not pattern and built and not outdated_index.is_newer(stat, built) then
      lnum = number
    end

    if lnum then
      lines = lines or source_file.lines(path, lnum)
    else
      files[path] = lines or source_file.lines(path)
      lines = files[path]
      lnum = lines and line_of(tag, lines)
    end

    if not lines then
      -- A file too large to read: the address as it stands.
      return { filename = path, lnum = number or 1, text = tostring(tag.cmd), kind = tag.kind }
    end

    return lnum and { filename = path, lnum = lnum, text = lines[lnum] or "", kind = tag.kind } or nil
  end
end

function M.search(_, pattern, ctx, done)
  if not vim.api.nvim_buf_is_valid(ctx.buf) then
    return done(nil, "ctags: the buffer is gone", vim.log.levels.ERROR)
  end

  -- A plain name matches whole, by binary search on sorted tags; anything else is a Vim regex.
  local regex = pattern:match("^[%w_]+$") and ("^" .. pattern .. "$") or pattern
  local tags, err = M.tags(ctx.buf, regex)

  if err then
    return done(nil, "ctags: " .. err, vim.log.levels.ERROR)
  end

  local hit_of, entries = M.reader(ctx.buf), {}

  for i = 1, math.min(#tags, search_job.MAX_RESULTS) do
    local hit = hit_of(tags[i])

    if hit then
      hit.text = ("<<%s>> %s"):format(tags[i].name, vim.trim(hit.text))
      entries[#entries + 1] = hit
    end
  end

  if #tags > search_job.MAX_RESULTS then
    return done(
      entries,
      ("ctags: only the first %d of %d tags; narrow the pattern"):format(search_job.MAX_RESULTS, #tags),
      vim.log.levels.WARN
    )
  end

  done(entries)
end

return M
