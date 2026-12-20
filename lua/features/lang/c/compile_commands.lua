-- Reading a project's compile_commands.json for the files clangd cannot read as the database compiles them: CUDA
-- compiled by nvcc (lua/features/lang/cuda.lua) and preprocessed assembler (lua/features/lang/asm/clangd_asm.lua).
local clangd_config = require("features.lang.c.clangd_config")
local steps = require("features.util.steps")

local M = {}

local uv = vim.uv
local WIN = vim.fn.has("win32") == 1

M.NAME = "compile_commands.json"

-- A list of flags is a few lines; a larger file of that name is something else.
local MAX_FLAGS_BYTES = 64 * 1024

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
  local fd = stat and stat.type == "file" and stat.size <= MAX_FLAGS_BYTES and io.open(path, "rb")

  if not fd then
    return nil
  end

  local text = fd:read("*a")

  fd:close()

  return text
end

-- The database of a directory: its own or its build/'s.
local function database_in(dir)
  for _, candidate in ipairs({ dir, vim.fs.joinpath(dir, "build") }) do
    local path = vim.fs.joinpath(candidate, M.NAME)
    local stat = uv.fs_stat(path)

    if stat and stat.type == "file" then
      return path
    end
  end

  return nil
end

-- The nearest database from a directory upward. KNOWN holds what was found for the directories asked for before.
---@param dir string
---@param known table<string, string|false>
---@return string|false
local function database_above(dir, known)
  if known[dir] == nil then
    local above = vim.fs.dirname(dir)

    known[dir] = database_in(dir) or (above ~= dir and database_above(above, known))
  end

  return known[dir]
end

-- The database clangd uses for FILE: that of the directory its configuration names, else the nearest above the file.
---@param file string
---@param known table? what was found for other files; give the same table to ask for many at once
---@return string?
function M.database_for(file, known)
  known = known or {}
  known.databases = known.databases or {}

  local configured = clangd_config.database_directory(file, known)

  if configured ~= nil then
    return configured and database_in(configured) or nil
  end

  return database_above(vim.fs.dirname(file), known.databases) or nil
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

-- The absolute paths of every entry's file, one on each line.
---@param path string
---@return string
local function names_in_thread(path)
  local ok, names = pcall(function()
    local fd = assert(vim.uv.fs_open(path, "r", 438))
    local stat = vim.uv.fs_fstat(fd)
    local text = stat and vim.uv.fs_read(fd, stat.size, 0) or ""

    vim.uv.fs_close(fd)

    local files = {}

    for _, entry in ipairs(vim.json.decode(text)) do
      local file = type(entry) == "table" and entry.file

      if type(file) == "string" then
        if not file:find("^/") and not file:find("^%a:[/\\]") and type(entry.directory) == "string" then
          file = entry.directory .. "/" .. file
        end

        files[#files + 1] = file
      end
    end

    return table.concat(files, "\n")
  end)

  return ok and names or ""
end

local loaded = {} -- database and what was read of it -> { stamp, value } once read; { stamp, waiting } while being read

-- done(value): what READ_IT gives for a database, kept until the database changes. Asked again meanwhile, it waits.
---@generic T
---@param database string
---@param what string
---@param read_it fun(done: fun(value: T))
---@param done fun(value: T)
local function once(database, what, read_it, done)
  local stat = uv.fs_stat(database)
  local stamp = stat and ("%d.%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size)
  local slot = database .. "\0" .. what
  local cached = loaded[slot]

  if cached and cached.stamp == stamp then
    if cached.value then
      return done(cached.value)
    end

    cached.waiting[#cached.waiting + 1] = done

    return
  end

  cached = { stamp = stamp, waiting = { done } }
  loaded[slot] = cached
  read_it(function(value)
    local waiting = cached.waiting

    cached.value, cached.waiting = value, nil
    for _, waiter in ipairs(waiting) do
      waiter(value)
    end
  end)
end

local function find(by_file, file)
  local found = by_file[key(file)]
  local real = not found and uv.fs_realpath(file)

  return found or (real and by_file[key(real)]) or nil
end

-- done(entry): FILE's entry in DATABASE, or nil. The entries of the extensions are kept until the database changes.
---@param database string
---@param file string
---@param opts { extensions: string[], needle?: string }
---@param done fun(entry: table?)
function M.entry_for(database, file, opts, done)
  once(database, table.concat(opts.extensions, " "), function(is_read)
    read(database, opts.extensions, opts.needle, nil, is_read)
  end, function(by_file)
    done(find(by_file, file))
  end)
end

-- done(program): the files that a database names, and the directories they are in.
local function program_of(database, done)
  once(database, "names", function(is_read)
    local work = uv.new_work(names_in_thread, function(names)
      vim.schedule(function()
        local program = { files = {}, directories = {} }

        for name in names:gmatch("[^\n]+") do
          local path = key(name)

          program.files[path] = true
          program.directories[path:match("^(.*)/") or ""] = true
        end

        is_read(program)
      end)
    end)

    work:queue(database)
  end, done)
end

-- Which of some source files their compile databases name, as a set: those are compiled into the program; and the
-- directories of all that these databases name. nil where no file has a database. Thousands of files may be asked for.
---@param files string[]
---@param await await
---@return table<string, true>? named
---@return table<string, true>? directories
function M.named(files, await)
  local groups, programs, known, real = {}, {}, {}, {}
  local named, directories = {}, nil
  local pace = steps.pacer(await)

  for _, file in ipairs(files) do
    local directory = vim.fs.dirname(file)
    -- A configuration tells files apart by their directory and extension.
    local group = directory .. "\0" .. (file:match("%.([^./\\]+)$") or "")

    pace()
    if groups[group] == nil then
      groups[group] = M.database_for(file, known) or false
      real[directory] = real[directory] or uv.fs_realpath(directory) or directory
    end

    local database = groups[group]

    if database and not programs[database] then
      programs[database] = await(function(done)
        program_of(database, done)
      end)

      directories = vim.tbl_extend("force", directories or {}, programs[database].directories)
    end

    if database then
      local names = programs[database].files

      named[file] = names[key(file)] or names[key(vim.fs.joinpath(real[directory], vim.fs.basename(file)))]
    end
  end

  return directories and named or nil, directories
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
