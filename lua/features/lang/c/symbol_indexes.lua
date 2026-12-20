-- Where a project says what a name is, for C and for assembler: its tags, cscope's database, GNU GLOBAL's, and the files
-- themselves through ripgrep. Every hit is { filename, lnum, text }: an absolute path, and the line where it is now.
local cscope = require("features.lang.c.cscope")
local ctags = require("features.editor.code_search.backends.ctags")
local gtags = require("features.editor.code_search.backends.gtags")
local search_job = require("features.editor.code_search.search_job")
local steps = require("features.util.steps")

local M = {}

local RIPGREP_PATIENCE_MS = 2000
local RIPGREP_MAX_PER_FILE = 100
local RIPGREP_MAX_COLUMNS = 500

-- More than any name but the commonest has in a kernel (memcpy: 14,000). A search cut short finds other lines each time.
local RIPGREP_MAX_LINES = 50000

-- Files that define or use what C and assembler name: both, their headers, C++, and linker scripts. A glob would take in
-- hidden files too: a tool's copies, not the project's.
M.SOURCE_GLOBS = {
  "*.{hh,hpp,hxx,inl}",
  "*.[cC]",
  "*.{cc,cpp,cxx,cu,cuh}",
  "*.{ld,lds}",
  "*.[sS]",
  "*.sx",
  "*.asm",
  "*.inc",
  "*.[hH]",
  "!.*",
}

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

-- The tags of a word that accepts(tag, path) takes, each with its kind.
---@param buf integer
---@param word string
---@param accepts fun(tag: table, path: string): boolean
---@return table[]
function M.tags(buf, word, accepts)
  local hit_of, hits = ctags.reader(buf), {}

  for _, tag in ipairs(ctags.named(buf, word)) do
    if accepts(tag, vim.fn.fnamemodify(tag.filename, ":p")) then
      hits[#hits + 1] = hit_of(tag)
    end
  end

  return hits
end

-- What each index answers for a word in DIR, with the files it named that are gone; the files it knows by a name; and the
-- file it is in.
local CSCOPE = {
  path = cscope.database,
  files = cscope.files,
  definitions = function(word, dir)
    local hits, gone = cscope.query("definition", word, dir)

    return cscope.real_definitions(hits, word), gone
  end,
  uses = function(word, dir)
    return cscope.query("symbol", word, dir)
  end,
}

local GTAGS = {
  path = function(dir)
    return vim.fs.joinpath(gtags.root(dir) or dir, "GTAGS")
  end,
  files = function(name, dir)
    return vim.tbl_map(function(hit)
      return hit.filename
    end, (gtags.query("-P", "/" .. name:gsub("[^%w_-]", ".") .. "$", dir)))
  end,
  definitions = function(word, dir)
    return gtags.query(nil, word, dir)
  end,
  uses = function(word, dir)
    local hits, gone = gtags.query(nil, word, dir)

    for _, flag in ipairs({ "-r", "-s" }) do
      local more, more_gone = gtags.query(flag, word, dir)

      vim.list_extend(hits, more)
      vim.list_extend(gone, more_gone)
    end

    return hits, gone
  end,
}

local known_files = {}

-- Whether an index knows a file, asked once for an index as it stands.
local function knows(index, file, dir)
  local stat = vim.uv.fs_stat(index.path(dir) or "")
  local version = stat and ("%d.%d"):format(stat.mtime.sec, stat.mtime.nsec)
  local known = known_files[file]

  if not known or known.index ~= index or known.version ~= version then
    local real = vim.uv.fs_realpath(file) or file

    known = { index = index, version = version, is_known = false }
    for _, path in ipairs(index.files(vim.fs.basename(file), dir)) do
      known.is_known = known.is_known or vim.uv.fs_realpath(path) == real
    end

    known_files[file] = known
  end

  return known.is_known
end

---@class symbol_answers
---@field definitions fun(word: string): table[]
---@field uses fun(word: string): table[]

---@class symbol_index : symbol_answers
---@field lacks_files fun(): boolean whether the answers so far show that the project has files this index does not know

-- The index that answers for a file: cscope's, else GNU GLOBAL's, else none. Asked twice, it answers from memory.
---@param file string
---@return symbol_index?
function M.index(file)
  local dir = vim.fs.dirname(file)
  local index = cscope.available(dir) and CSCOPE
    or vim.fn.executable("global") == 1 and gtags.root(dir) and GTAGS
    or nil

  if not index then
    return nil
  end

  local answers, names_gone_files = {}, false

  local function answered(question)
    return function(word)
      local key = question .. " " .. word

      if not answers[key] then
        local hits, gone = index[question](word, dir)

        answers[key] = hits
        names_gone_files = names_gone_files or #gone > 0
      end

      return answers[key]
    end
  end

  return {
    definitions = answered("definitions"),
    uses = answered("uses"),
    -- Where a file it names is gone, something came in its place most often; and an index that does not know the file
    -- it is asked for does not know the files around it either.
    lacks_files = function()
      return names_gone_files or not knows(index, file, dir)
    end,
  }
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

-- done(hits): the lines of the buffer's project that match, from the files that GLOBS name, in no order; what was found
-- within RIPGREP_PATIENCE_MS, or nothing without rg.
---@param buf integer
---@param globs string[]
---@param matching string[] ripgrep's arguments for what to find
---@param done fun(hits: table[])
function M.matches(buf, globs, matching, done)
  local tree, depth = search_tree(buf)

  if vim.fn.executable("rg") == 0 or vim.fn.isdirectory(tree) == 0 then
    return done({})
  end

  local argv = {
    "rg",
    "--no-config",
    "--color=never",
    "--no-heading",
    -- What git ignores may be generated, and is part of the program then.
    "--no-ignore-vcs",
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

  local function read(lines)
    steps.run(function(await)
      local pace, hits = steps.pacer(await), {}
      local path, filename

      for _, line in ipairs(lines) do
        local named, lnum, column, text = line:match("^(.-)%z(%d+):(%d+):(.*)$")

        pace()
        if named then
          if named ~= path then
            path, filename = named, vim.fs.normalize(named, { expand_env = false })
          end

          hits[#hits + 1] = {
            filename = filename,
            lnum = tonumber(lnum),
            col = tonumber(column) - 1,
            text = text,
          }
        end
      end

      done(hits)
    end, function(message)
      vim.notify(message, vim.log.levels.ERROR)
    end)
  end

  local stop = search_job.lines(argv, tree, function(lines)
    if timer and not timer:is_closing() then
      timer:close()
    end

    read(lines)
  end, RIPGREP_MAX_LINES)

  timer = vim.defer_fn(stop, RIPGREP_PATIENCE_MS)
end

-- ripgrep searches files side by side, so its order differs from one time to the next: what is shown gets its order here.
---@param hits table[]
---@return table[] hits the same list
function M.in_order(hits)
  table.sort(hits, function(a, b)
    if a.filename ~= b.filename then
      return a.filename < b.filename
    end

    return a.lnum < b.lnum
  end)

  return hits
end

-- done(hits): the lines of the project's sources that hold WORD.
---@param buf integer
---@param word string
---@param done fun(hits: table[])
function M.lines_with(buf, word, done)
  M.matches(buf, M.SOURCE_GLOBS, { "--fixed-strings", "--word-regexp", "--", word }, done)
end

return M
