-- Where a project says what a name is: its tags, cscope's database, GNU GLOBAL's, and the files themselves through
-- ripgrep where no index knows the name. Every hit is { filename, lnum, text }, the file an absolute path.
local cscope = require("features.lang.c.cscope")
local gtags = require("features.editor.code_search.backends.gtags")
local search_job = require("features.editor.code_search.search_job")

local M = {}

local GTAGS_PATIENCE_MS = 2000
local RIPGREP_PATIENCE_MS = 2000
local RIPGREP_MAX_PER_FILE = 100
local RIPGREP_MAX_COLUMNS = 500

local TAG_PATTERN_SPECIALS = [[\.*$^~[]]

local ASSEMBLER_GLOBS = { "*.[sS]", "*.sx", "*.asm", "*.inc", "*.[hH]" }

-- Files that define or use what assembler names: assembler, C and C++, their headers, and linker scripts.
local SOURCE_GLOBS =
  vim.list_extend({ "*.{hh,hpp,hxx,inl}", "*.[cC]", "*.{cc,cpp,cxx,cu,cuh}", "*.{ld,lds}" }, ASSEMBLER_GLOBS)

-- A project's root, for a file no language server serves.
M.ROOT_MARKERS = {
  ".clangd",
  ".clang-tidy",
  ".clang-format",
  "compile_commands.json",
  "compile_flags.txt",
  "CMakeLists.txt",
  "Makefile",
  "Kbuild",
  "configure.ac",
  ".git",
}

-- Vim's own tags for a whole word, matched with its case, as the buffer's 'tags' finds them.
---@param buf integer
---@param word string
---@return table[]
function M.raw_tags(buf, word)
  local tagcase = vim.bo[buf].tagcase

  vim.bo[buf].tagcase = "match"
  local ok, tags =
    pcall(vim.fn.taglist, "^" .. vim.fn.escape(word, TAG_PATTERN_SPECIALS) .. "$", vim.api.nvim_buf_get_name(buf))

  vim.bo[buf].tagcase = tagcase

  return ok and tags or {}
end

-- A tag's address is a line number, a search pattern, or both; it is never run as a command.
local function tag_line(tag, path)
  local lnum = tonumber(tag.cmd:match("^%d+"))

  if lnum then
    return lnum, vim.fn.readfile(path, "", lnum)[lnum]
  end

  local pattern = tag.cmd:match("^/(.*)/$") or tag.cmd:match("^%?(.*)%?$")
  local compiled, regex = pcall(vim.regex, "\\C\\M" .. (pattern or ""))

  for i, line in ipairs(pattern and compiled and vim.fn.readfile(path) or {}) do
    if regex:match_str(line) then
      return i, line
    end
  end
end

-- The tags of a word that accepts(tag, path) takes, each with its kind.
---@param buf integer
---@param word string
---@param accepts fun(tag: table, path: string): boolean
function M.tags(buf, word, accepts)
  local hits = {}

  for _, tag in ipairs(M.raw_tags(buf, word)) do
    local path = vim.fn.fnamemodify(tag.filename, ":p")

    -- A tags file can name anything, and reading a device or a pipe would never end.
    local stat = accepts(tag, path) and vim.uv.fs_stat(path)

    if stat and stat.type == "file" then
      local readable, lnum, line = pcall(tag_line, tag, path)

      if readable and lnum then
        hits[#hits + 1] = { filename = path, lnum = lnum, text = line or "", kind = tag.kind }
      end
    end
  end

  return hits
end

local function global(flag, word, dir)
  if word == "" or vim.fn.executable("global") == 0 or not gtags.root(dir) then
    return {}
  end

  local ran, result = pcall(function()
    return vim.system(gtags.argv(flag, word), { cwd = dir, text = true }):wait(GTAGS_PATIENCE_MS)
  end)

  return ran and result.code == 0 and gtags.hits(vim.split(result.stdout or "", "\n", { trimempty = true })) or {}
end

-- The index that answers for a directory: cscope's, else GNU GLOBAL's, else none.
---@param dir string
---@return { definitions: (fun(word: string): table[]), uses: (fun(word: string): table[]) }?
function M.index(dir)
  if cscope.available(dir) then
    return {
      definitions = function(word)
        return cscope.real_definitions(cscope.query("definition", word, dir), word)
      end,
      uses = function(word)
        return cscope.query("symbol", word, dir)
      end,
    }
  elseif vim.fn.executable("global") == 1 and gtags.root(dir) then
    return {
      definitions = function(word)
        return global(nil, word, dir)
      end,
      uses = function(word)
        local hits = global(nil, word, dir)

        for _, flag in ipairs({ "-r", "-s" }) do
          vim.list_extend(hits, global(flag, word, dir))
        end

        return hits
      end,
    }
  end
end

-- The tree to search for a buffer: its language server's root or the nearest project's. A home directory, a temporary
-- one or a drive is no project: the file's own directory stands in for it, without what lies below.
local function search_tree(buf)
  local file = vim.api.nvim_buf_get_name(buf)
  local root

  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    root = root or client.root_dir
  end

  root = vim.fs.normalize(root or vim.fs.root(file, M.ROOT_MARKERS) or "", { expand_env = false })

  local too_wide = { [""] = true, ["."] = true, ["/"] = true }

  for _, dir in ipairs({ vim.uv.os_homedir(), vim.uv.os_tmpdir() }) do
    too_wide[vim.fs.normalize(dir, { expand_env = false })] = true
  end

  if too_wide[root] or root:find("^%a:/?$") or root:find("^//") then
    return vim.fs.dirname(file), 1
  end

  return root, nil
end

-- done(hits): the lines of the buffer's project that match, from the files that GLOBS name; what was found within
-- RIPGREP_PATIENCE_MS, or nothing without rg.
local function ripgrep(buf, globs, matching, done)
  local tree, depth = search_tree(buf)

  if vim.fn.executable("rg") == 0 or vim.fn.isdirectory(tree) == 0 then
    return done({})
  end

  local argv = {
    "rg",
    "--no-config",
    "--color=never",
    "--no-heading",
    "--with-filename",
    "--line-number",
    "--column",
    "--null",
    "--max-columns=" .. RIPGREP_MAX_COLUMNS,
    "--max-count=" .. RIPGREP_MAX_PER_FILE,
  }

  if depth then
    argv[#argv + 1] = "--max-depth=" .. depth
  end

  for _, glob in ipairs(globs) do
    argv[#argv + 1] = "--glob=" .. glob
  end

  vim.list_extend(argv, matching)
  argv[#argv + 1] = tree

  local timer
  local stop = search_job.lines(argv, tree, function(lines)
    if timer and not timer:is_closing() then
      timer:close()
    end

    local hits = {}

    for _, line in ipairs(lines) do
      local path, lnum, column, text = line:match("^(.-)%z(%d+):(%d+):(.*)$")

      if path then
        hits[#hits + 1] = {
          filename = vim.fs.normalize(path, { expand_env = false }),
          lnum = tonumber(lnum),
          col = tonumber(column) - 1,
          text = text,
        }
      end
    end

    done(hits)
  end)

  timer = vim.defer_fn(stop, RIPGREP_PATIENCE_MS)
end

-- done(hits): the lines that hold WORD.
---@param buf integer
---@param word string
---@param done fun(hits: table[])
function M.ripgrep(buf, word, done)
  ripgrep(buf, SOURCE_GLOBS, { "--fixed-strings", "--word-regexp", "--", word }, done)
end

-- done(names): which of the NAMES a .macro of the project's assembler defines, as a set.
---@param buf integer
---@param names string[]
---@param done fun(names: table<string, boolean>)
function M.assembler_macros(buf, names, done)
  if #names == 0 then
    return done({})
  end

  -- Names of letters, digits and _ only, so none is read as a pattern.
  local words = table.concat(names, "|")

  ripgrep(buf, ASSEMBLER_GLOBS, { "--", "^\\s*\\.macro\\s+(" .. words .. ")\\b" }, function(hits)
    local found = {}

    for _, hit in ipairs(hits) do
      found[hit.text:match("%.macro%s+([%w_]+)") or ""] = true
    end

    done(found)
  end)
end

return M
