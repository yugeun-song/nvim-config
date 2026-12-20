-- clangd's answers that name places, each held to the files as they are now before it is passed on. An entry in a file
-- that changed waits until clangd has read the file, and the question is asked again. An open document goes on seeing an
-- #included header as it was until clangd has built it anew: a place in a header is then taken from the symbols clangd
-- finds there now. What was in a file that is gone is in another one most often: the project's files that hold the name
-- are looked for (symbol_search.lua) and read too. Where no definition is left, clangd is asked for the declaration.
local compile_commands = require("features.lang.c.compile_commands")
local knowledge_of = require("features.lang.c.clangd_answers.knowledge")
local outdated_index = require("features.editor.code_search.outdated_index")
local places = require("features.lang.c.clangd_answers.places")
local same_name = require("features.lang.c.clangd_answers.same_name")
local source_file = require("features.util.source_file")
local symbol_search = require("features.lang.c.symbol_search")
local uris = require("features.util.uri")

local M = {}

-- How long an answer may wait for clangd to read what changed. It then comes as it is; the reading goes on.
local PATIENCE_MS = 2000

-- So many of the files that were looked for, the likeliest first.
local MAX_SEARCHED = 8

-- Asked on one of these words, clangd answers with the place of another name.
local KEYWORDS = {
  auto = true,
  decltype = true,
  delete = true,
  final = true,
  new = true,
  operator = true,
  override = true,
  this = true,
  using = true,
}

---@class clangd_question
---@field method string
---@field params table
---@field handler function
---@field buf integer
---@field name string? the one that was asked for
---@field word string? the same, where it must stand at the places of the answer
---@field deadline number
---@field lost_file boolean? whether an answer named a file that is gone
---@field searched clangd_file[]? the project's files that hold the name, once they were looked for

---@class clangd_answer
---@field entries table[] those that may be shown
---@field is_as_given boolean whether these are all of them, unchanged
---@field unread clangd_file[] the files clangd has to read before the rest can be told
---@field gone string? one that is no more

local function now_ms()
  return vim.uv.hrtime() / 1e6
end

-- An entry as it may be shown: itself, where its header has it now, or nil when it is wrong; and whether clangd has to
-- read the file before that can be told.
---@return table? entry
---@return boolean? is_unread
local function checked(knowledge, question, entry, file, range)
  if knowledge_of.is_outdated(knowledge, file) then
    return nil, true
  elseif file.is_gone then
    return nil
  elseif not question.word or not range or places.names_file(range) then
    return entry
  end

  local encoding = knowledge.client.offset_encoding
  local lines = file.buf and vim.api.nvim_buf_get_lines(file.buf, 0, -1, false) or source_file.lines(file.path) or {}

  if places.holds(lines, range.start, question.word, encoding) then
    return entry
  end

  local was_told, symbols = knowledge_of.symbols(knowledge, file)

  if not was_told and file.buf then
    return nil, true
  elseif not symbols or symbols.starts[knowledge_of.start_key(range.start)] then
    -- As clangd read it when it started, or a name that a macro makes and that stands nowhere.
    return entry
  elseif not places.in_header(file.path) then
    return nil
  end

  local now = places.nearest(symbols.names[question.word] or {}, range.start.line)
    or places.macro(lines, question.word, encoding)

  return now and places.moved(entry, now) or nil
end

---@return clangd_answer
local function examined(knowledge, question, entries)
  local answer = { entries = {}, is_as_given = true, unread = {}, gone = nil }
  local open, files, is_unread = knowledge_of.open_buffers(knowledge), {}, {}

  for _, entry in ipairs(entries) do
    local uri, range = places.of(entry)

    if uri and files[uri] == nil then
      files[uri] = knowledge_of.file_of_uri(knowledge, uri, open) or false
    end

    local file = uri and files[uri]

    if not file then
      answer.entries[#answer.entries + 1] = entry
    else
      local now, must_read = checked(knowledge, question, entry, file, range)

      if must_read and not is_unread[file.key] then
        is_unread[file.key] = true
        answer.unread[#answer.unread + 1] = file
      end

      -- Where there is no time to read it, the file is there at least, if not every line.
      answer.entries[#answer.entries + 1] = now or must_read and not file.is_gone and entry or nil
      answer.is_as_given = answer.is_as_given and now == entry
      answer.gone = answer.gone or file.is_gone and file.path or nil
    end
  end

  return answer
end

-- A compile database that names a file that is gone was written before the files that came since, and clangd does not
-- know those until they are opened.
local function report_database(path)
  local database = compile_commands.database_for(path)
  local extension = path:match("%.([^./\\]+)$")

  if database and extension then
    local wanted = { extensions = { extension:lower() }, needle = vim.fs.basename(path) }

    compile_commands.entry_for(database, path, wanted, function(entry)
      if entry then
        outdated_index.report(database, { path })
      end
    end)
  end
end

local ask

-- The project's files say where the name is now, and clangd, once it has read those, whether it is the one asked for.
local function search(knowledge, question)
  local find = question.word and symbol_search.defining_files or symbol_search.files_with

  find(question.buf, question.name, function(paths)
    local open, unread = knowledge_of.open_buffers(knowledge), {}

    question.searched = {}
    for _, path in ipairs(vim.list_slice(paths, 1, MAX_SEARCHED)) do
      local file = knowledge_of.file(path, open)
      local _, symbols = knowledge_of.symbols(knowledge, file)

      table.insert(question.searched, file)
      if not symbols then
        unread[#unread + 1] = file
      end
    end

    question.deadline = now_ms() + PATIENCE_MS
    if #unread == 0 then
      return ask(knowledge, question)
    end

    knowledge_of.read(knowledge, unread, question.buf, PATIENCE_MS, function()
      ask(knowledge, question)
    end)
  end)
end

-- The symbols of that name in the files that were looked for: what is left where clangd keeps to a buffer whose file is
-- gone.
local function found_in_search(knowledge, question)
  local found = {}

  for _, file in ipairs(question.searched) do
    local _, symbols = knowledge_of.symbols(knowledge, file)

    for _, range in ipairs(symbols and symbols.names[question.word] or {}) do
      found[#found + 1] = { uri = uris.from_fname(file.path), range = range }
    end
  end

  return found
end

-- No definition that clangd names is there.
local function look_elsewhere(knowledge, question, ctx)
  if not question.searched then
    return search(knowledge, question)
  end

  local found = found_in_search(knowledge, question)

  if #found > 0 then
    return question.handler(nil, found, ctx)
  end

  question.method = "textDocument/declaration"

  return ask(knowledge, question)
end

local function judge(knowledge, question, err, result, ctx)
  if err or type(result) ~= "table" or vim.tbl_isempty(result) then
    return question.handler(err, result, ctx)
  end

  local answer = examined(knowledge, question, places.of(result) and { result } or result)

  if answer.gone then
    question.lost_file = true
    report_database(answer.gone)
  end

  if #answer.unread > 0 and now_ms() < question.deadline then
    return knowledge_of.read(knowledge, answer.unread, question.buf, question.deadline - now_ms(), function()
      ask(knowledge, question)
    end)
  elseif #answer.unread > 0 then
    local message = "Lines may be off: clangd has yet to read changed files (%d left). Ask again, or :lsp restart %s."

    vim.notify(message:format(#answer.unread, knowledge.client.name), vim.log.levels.WARN)
  end

  if
    question.method == "textDocument/references"
    and question.name
    and question.lost_file
    and not question.searched
  then
    return search(knowledge, question)
  elseif question.method == "textDocument/definition" and question.word and #answer.entries == 0 then
    return look_elsewhere(knowledge, question, ctx)
  end

  same_name.tell_apart(knowledge, question, answer.entries, function(entries)
    question.handler(nil, entries == answer.entries and answer.is_as_given and result or entries, ctx)
  end)
end

-- Asks the client's own way, and passes the answer on once it is right.
ask = function(knowledge, question)
  return knowledge.request(knowledge.client, question.method, question.params, function(err, result, ctx)
    judge(knowledge, question, err, result, ctx)
  end, question.buf)
end

-- Asks clangd, as client:request() does, and hands the question's handler an answer whose places are there.
---@param knowledge clangd_knowledge
---@param question { method: string, params: table, handler: function, buf: integer }
---@param is_named boolean whether the name at the question's position must stand at them
---@return boolean is_sent
---@return integer? request_id
function M.ask(knowledge, question, is_named)
  local position = question.params.position
  local name = position and places.name_at(question.buf, position, knowledge.client.offset_encoding)

  return ask(
    knowledge,
    vim.tbl_extend("error", question, {
      name = name,
      word = is_named and not KEYWORDS[name] and name or nil,
      deadline = now_ms() + PATIENCE_MS,
    })
  )
end

return M
