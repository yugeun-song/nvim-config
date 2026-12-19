-- Reading a project's compile_commands.json for the files clangd cannot read as the database compiles them: CUDA
-- compiled by nvcc (lua/features/lang/cuda.lua) and preprocessed assembler (lua/features/lang/asm/clangd_asm.lua).
local M = {}

local uv = vim.uv
local WIN = vim.fn.has("win32") == 1

M.NAME = "compile_commands.json"

-- A .clangd is a few lines; a larger file of that name is something else.
local MAX_CLANGD_CONFIG_BYTES = 64 * 1024

-- A command string as a shell splits it: blanks separate, quotes group; a backslash escapes outside Windows, where it
-- is the path separator.
---@param command string
---@return string[]
function M.split(command)
  local args, cur, quote = {}, nil, nil
  local i, n = 1, #command

  while i <= n do
    local c = command:sub(i, i)

    if quote then
      if c == quote then
        quote = nil
      elseif c == "\\" and not WIN and quote == '"' and i < n then
        i = i + 1
        cur = cur .. command:sub(i, i)
      else
        cur = cur .. c
      end
    elseif c:match("%s") then
      if cur then
        args[#args + 1], cur = cur, nil
      end
    elseif c == '"' or (c == "'" and not WIN) then
      quote, cur = c, cur or ""
    elseif c == "\\" and not WIN and i < n then
      i = i + 1
      cur = (cur or "") .. command:sub(i, i)
    else
      cur = (cur or "") .. c
    end

    i = i + 1
  end

  if cur then
    args[#args + 1] = cur
  end

  return args
end

-- An entry's command line, which the database holds either split or as one string.
---@param entry table
---@return string[]
function M.arguments(entry)
  if type(entry.arguments) == "table" then
    return entry.arguments
  end

  return type(entry.command) == "string" and M.split(entry.command) or {}
end

-- The text of a small regular file; nil for anything else.
---@param path string
---@return string?
function M.read_small(path)
  local stat = uv.fs_stat(path)
  local fd = stat and stat.type == "file" and stat.size <= MAX_CLANGD_CONFIG_BYTES and io.open(path, "rb")

  if not fd then
    return nil
  end

  local text = fd:read("*a")

  fd:close()

  return text
end

-- The directory a .clangd in DIR names as its CompilationDatabase; Ancestors and None name none.
local function configured_directory(dir)
  local text = M.read_small(vim.fs.joinpath(dir, ".clangd"))
  local value = text and ("\n" .. text):match("\n%s*CompilationDatabase:%s*([^\r\n#]+)")

  value = value and vim.trim(value):gsub("^([\"'])(.*)%1$", "%2")
  if not value or value == "" or value == "Ancestors" or value == "None" then
    return nil
  end

  return vim.fn.isabsolutepath(value) == 1 and value or vim.fs.joinpath(dir, value)
end

-- The database clangd uses for FILE: in each directory above it, the one .clangd names, its own, or its build/'s.
---@param file string
---@return string?
function M.database_for(file)
  for dir in vim.fs.parents(file) do
    local candidates = { dir, vim.fs.joinpath(dir, "build") }
    local configured = configured_directory(dir)

    if configured then
      table.insert(candidates, 1, configured)
    end

    for _, candidate in ipairs(candidates) do
      local path = vim.fs.joinpath(candidate, M.NAME)
      local stat = uv.fs_stat(path)

      if stat and stat.type == "file" then
        return path
      end
    end
  end

  return nil
end

-- One form for a path from a database and from a buffer: symbolic links are kept, "." and ".." are not.
local function key(path)
  path = vim.fs.normalize(path, { expand_env = false })

  return WIN and path:lower() or path
end

-- Read and decoded in a worker thread: a database of a few hundred MB would otherwise hold the editor for seconds.
-- The thread hands back the entries whose file has one of the extensions (in any case), and the entry of the file
-- nearest to NEAR in the tree. Decoding is skipped when the text does not hold NEEDLE. Only vim.uv, vim.json and a
-- few others exist there, and only strings cross over.
---@param path string
---@param extensions string
---@param needle string
---@param near string
---@return string
local function read_in_thread(path, extensions, needle, near)
  local ok, json = pcall(function()
    local fd = assert(vim.uv.fs_open(path, "r", 438))
    local stat = vim.uv.fs_fstat(fd)
    local text = stat and vim.uv.fs_read(fd, stat.size, 0) or ""

    vim.uv.fs_close(fd)
    if needle ~= "" and not text:find(needle, 1, true) then
      return "{}"
    end

    local found, nearest, most = {}, nil, -1

    for _, entry in ipairs(vim.json.decode(text)) do
      local file = type(entry) == "table" and entry.file

      if type(file) == "string" then
        local extension = file:match("%.([^./\\]+)$")

        if extension and extensions:find(" " .. extension:lower() .. " ", 1, true) then
          found[#found + 1] = entry
        end

        if near ~= "" then
          if not file:find("^/") and not file:find("^%a:[/\\]") and type(entry.directory) == "string" then
            file = entry.directory .. "/" .. file
          end

          local shared = 0

          for i = 1, math.min(#file, #near) do
            if file:byte(i) ~= near:byte(i) then
              break
            elseif file:byte(i) == 47 then
              shared = shared + 1
            end
          end

          if shared > most then
            nearest, most = entry, shared
          end
        end
      end
    end

    return vim.json.encode({ found = found, nearest = nearest })
  end)

  return ok and json or "{}"
end

local function read(database, extensions, needle, near, done)
  local work = uv.new_work(read_in_thread, function(json)
    vim.schedule(function()
      local ok, result = pcall(vim.json.decode, json)

      result = ok and type(result) == "table" and result or {}

      local by_file = {}

      for _, entry in ipairs(result.found or {}) do
        local file = entry.file

        if not (file:match("^/") or file:match("^%a:[/\\]")) then
          file = vim.fs.joinpath(type(entry.directory) == "string" and entry.directory or "", file)
        end

        by_file[key(file)] = entry
      end

      done(by_file, result.nearest)
    end)
  end)

  work:queue(database, " " .. table.concat(extensions, " ") .. " ", needle or "", near or "")
end

local loaded = {} -- database and extensions -> { stamp, by_file } once read; { stamp, waiting } while being read

-- done(entry): FILE's entry in DATABASE, or nil. The entries of the extensions are kept until the database changes.
---@param database string
---@param file string
---@param opts { extensions: string[], needle?: string }
---@param done fun(entry: table?)
function M.entry_for(database, file, opts, done)
  local stat = uv.fs_stat(database)
  local stamp = stat and ("%d.%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size)
  local slot = database .. "\0" .. table.concat(opts.extensions, " ")
  local cached = loaded[slot]

  local function answer()
    local real = uv.fs_realpath(file)

    done(cached.by_file[key(file)] or (real and cached.by_file[key(real)]))
  end

  if cached and cached.stamp == stamp then
    if cached.by_file then
      return answer()
    end

    cached.waiting[#cached.waiting + 1] = answer

    return
  end

  cached = { stamp = stamp, waiting = { answer } }
  loaded[slot] = cached
  read(database, opts.extensions, opts.needle, nil, function(by_file)
    local waiting = cached.waiting

    cached.by_file, cached.waiting = by_file, nil
    for _, waiter in ipairs(waiting) do
      waiter()
    end
  end)
end

-- done(entry): the entry of the file nearest to FILE in the tree, whatever its language. Its include directories and
-- definitions are the best guess for a file the database does not list, as clangd guesses for C.
---@param database string
---@param file string
---@param done fun(entry: table?)
function M.nearest_entry(database, file, done)
  read(database, {}, nil, key(file), function(_, nearest)
    done(nearest)
  end)
end

return M
