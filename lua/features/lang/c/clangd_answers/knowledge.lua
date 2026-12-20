-- What one clangd knows of the files: those it read when it started, and what it was told since. Here it is told of a
-- file as it is now, by opening and closing it, and the symbols it finds there are kept.
local compare_paths = require("features.util.compare_paths")
local source_file = require("features.util.source_file")
local uris = require("features.util.uri")

local M = {}

-- As many files are read side by side as clangd builds at once (its -j, lua/plugins/lang/c.lua).
local AT_ONCE = vim.uv.available_parallelism()

local GONE = "gone"
local UNKNOWN = "unknown"

---@class clangd_file a file as it is now
---@field path string
---@field key string one form of the path, to compare by
---@field buf integer? where the client has it open
---@field version string|number
---@field is_gone boolean

---@class clangd_symbols where a file's names start, and the ranges of each name
---@field starts table<string, boolean>
---@field names table<string, lsp.Range[]>

---@class clangd_knowledge
---@field client vim.lsp.Client
---@field request fun(client: vim.lsp.Client, method: string, params: table?, handler: function, buf: integer): boolean, integer?
---@field since number when clangd started, in seconds
---@field files table<string, { version: string|number, symbols: clangd_symbols? }> what it was told since, by path
---@field paths table<string, { path: string, key: string }> the files behind the URIs it has given
---@field readers table<string, fun()[]> what waits for a file it is reading
---@field shown table<string, boolean> the files that are open to it only to be read

---@param client vim.lsp.Client
---@param request function the client's own request()
---@return clangd_knowledge
function M.start(client, request)
  local seconds, microseconds = vim.uv.gettimeofday()

  return {
    client = client,
    request = request,
    since = seconds + microseconds / 1e6,
    files = {},
    paths = {},
    readers = {},
    shown = {},
  }
end

-- The buffers the client has open, by the key of their file.
---@param knowledge clangd_knowledge
---@return table<string, integer>
function M.open_buffers(knowledge)
  local open = {}

  for buf in pairs(knowledge.client.attached_buffers) do
    if vim.api.nvim_buf_is_valid(buf) then
      open[compare_paths.key(vim.api.nvim_buf_get_name(buf))] = buf
    end
  end

  return open
end

-- The version of an open file is its count of changes, that of any other the time it changed. A buffer left over from a
-- file that is gone counts for nothing, as with Vim's tags, unless it has changes of its own.
---@param path string
---@param open table<string, integer>
---@param key string?
---@return clangd_file
function M.file(path, open, key)
  key = key or compare_paths.key(path)

  local buf, stat = open[key], source_file.stat(path)
  local version = stat and stat.mtime.sec + stat.mtime.nsec / 1e9 or GONE

  if buf and (stat or vim.bo[buf].modified) then
    version = "change " .. vim.api.nvim_buf_get_changedtick(buf)
  end

  return { path = path, key = key, buf = buf, version = version, is_gone = version == GONE }
end

-- The file behind a URI that clangd gave, nil for one that is no file's.
---@param knowledge clangd_knowledge
---@param uri string
---@param open table<string, integer>
---@return clangd_file?
function M.file_of_uri(knowledge, uri, open)
  if not uri:find("^file:") then
    return nil
  end

  local known = knowledge.paths[uri]

  if not known then
    local path = uris.to_fname(uri)

    known = { path = path, key = compare_paths.key(path) }
    knowledge.paths[uri] = known
  end

  return M.file(known.path, open, known.key)
end

-- Whether clangd has the file as it was before. Of what is open, Neovim keeps it told.
---@param knowledge clangd_knowledge
---@param file clangd_file
---@return boolean
function M.is_outdated(knowledge, file)
  if file.buf then
    return false
  end

  local told = knowledge.files[file.key]

  if told then
    return told.version ~= file.version
  end

  return file.is_gone or file.version > knowledge.since
end

-- Whether clangd was told of the file as it is now, and the symbols it found there, if it was asked for them.
---@param knowledge clangd_knowledge
---@param file clangd_file
---@return boolean was_told
---@return clangd_symbols? symbols
function M.symbols(knowledge, file)
  local told = knowledge.files[file.key]

  if not told or told.version ~= file.version then
    return false, nil
  end

  return true, told.symbols
end

---@param position lsp.Position
---@return string
function M.start_key(position)
  return position.line .. ":" .. position.character
end

local function collect(found, symbols)
  for _, symbol in ipairs(found) do
    local range = symbol.selectionRange or symbol.location and symbol.location.range
    -- A member defined outside its class is named with it, Class::member.
    local name = symbol.name:match("[%a_][%w_]*$")

    if range then
      symbols.starts[M.start_key(range.start)] = true
    end

    if range and name then
      symbols.names[name] = symbols.names[name] or {}
      table.insert(symbols.names[name], range)
    end

    collect(symbol.children or {}, symbols)
  end

  return symbols
end

-- Has clangd read a file as it is now. A file that is gone is read as an empty one.
local function read(knowledge, file, buf, done)
  local waiting = knowledge.readers[file.key]

  if waiting then
    waiting[#waiting + 1] = done

    return
  end

  knowledge.readers[file.key] = { done }

  local rpc = knowledge.client.rpc
  local document = { uri = uris.from_fname(file.path) }

  if not file.buf then
    knowledge.shown[file.key] = true
    rpc.notify("textDocument/didOpen", {
      textDocument = {
        uri = document.uri,
        languageId = vim.filetype.match({ filename = file.path }) or "c",
        version = 0,
        text = source_file.text(file.path) or "",
      },
    })

    -- clangd builds the open documents that include it anew.
    rpc.notify("textDocument/didSave", { textDocument = document })
  end

  local function finish(symbols)
    knowledge.files[file.key] = { version = file.version, symbols = symbols }

    -- One that was opened here meanwhile is Neovim's to close.
    if not file.buf and not M.open_buffers(knowledge)[file.key] then
      rpc.notify("textDocument/didClose", { textDocument = document })
    end

    waiting = knowledge.readers[file.key]
    knowledge.readers[file.key], knowledge.shown[file.key] = nil, nil
    for _, reader in ipairs(waiting) do
      reader()
    end
  end

  local params = { textDocument = document }
  local is_sent = knowledge.request(knowledge.client, "textDocument/documentSymbol", params, function(_, found)
    finish(collect(found or {}, { starts = {}, names = {} }))
  end, buf)

  if not is_sent then
    finish(nil)
  end
end

-- done(): once clangd has read all of FILES, or when PATIENCE_MS is over; none is begun after that.
---@param knowledge clangd_knowledge
---@param files clangd_file[]
---@param buf integer the buffer an answer is for
---@param patience_ms number
---@param done fun()
function M.read(knowledge, files, buf, patience_ms, done)
  local begun, running, is_over, timer = 0, 0, false, nil

  local function finish()
    if not is_over then
      is_over = true
      if timer and not timer:is_closing() then
        timer:close()
      end

      done()
    end
  end

  local function go_on()
    while not is_over and running < AT_ONCE and begun < #files do
      begun, running = begun + 1, running + 1
      read(knowledge, files[begun], buf, function()
        running = running - 1
        go_on()
      end)
    end

    if running == 0 and begun == #files then
      finish()
    end
  end

  timer = vim.defer_fn(finish, patience_ms)
  go_on()
end

-- Whether a file is open to clangd only to be read.
---@param knowledge clangd_knowledge
---@param uri string
---@return boolean
function M.is_only_read(knowledge, uri)
  return knowledge.shown[compare_paths.key(uris.to_fname(uri))] == true
end

-- What a buffer held when it closed is what clangd goes on believing of its file.
---@param knowledge clangd_knowledge
---@param buf integer
function M.remember_closed(knowledge, buf)
  local path = vim.api.nvim_buf_get_name(buf)

  if path ~= "" then
    local file = M.file(path, {})

    knowledge.files[file.key] = { version = vim.bo[buf].modified and UNKNOWN or file.version }
  end
end

return M
