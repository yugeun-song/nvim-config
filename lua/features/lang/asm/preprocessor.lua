-- What the preprocessor does to an assembler file, as clangd_asm tells it: where a name is #defined and used, what a
-- macro's call expands to, and which lines #if leaves out.
local clangd_asm = require("features.lang.asm.clangd_asm")
local conditional_code = require("features.lang.asm.conditional_code")
local source_file = require("features.util.source_file")
local uris = require("features.util.uri")

local M = {}

local PATIENCE_MS = 2000

-- done(result, client): what clangd_asm answers about a place in a buffer, and nothing where it does not answer within
-- PATIENCE_MS or with an error.
---@param method string
---@param source asm_source
---@param row integer
---@param column integer
---@param context table?
---@param done fun(result: any, client: vim.lsp.Client?)
local function ask(method, source, row, column, context, done)
  local client = clangd_asm.client(source.buf)

  if not client or not client:supports_method(method) then
    return done(nil)
  end

  local params = {
    textDocument = vim.lsp.util.make_text_document_params(source.buf),
    position = {
      line = row - 1,
      character = vim.str_utfindex(source.lines[row], client.offset_encoding, column - 1, false),
    },
    context = context,
  }

  local timer
  local is_done = false

  local function finish(result, answerer)
    if is_done then
      return
    end

    is_done = true
    if timer and not timer:is_closing() then
      timer:close()
    end

    done(result, answerer)
  end

  local sent, id = client:request(method, params, function(err, result)
    if err then
      finish(nil)
    else
      finish(result, client)
    end
  end, source.buf)

  if not sent then
    return finish(nil)
  end

  timer = vim.defer_fn(function()
    pcall(client.cancel_request, client, id)
    finish(nil)
  end, PATIENCE_MS)
end

-- done(hits): the locations clangd_asm answers for a word, { filename, lnum, col, text } each; nil without an answer.
---@param method string
---@param at asm_word
---@param context table?
---@param done fun(hits: table[]?)
function M.locations(method, at, context, done)
  ask(method, at.source, at.row, at.first, context, function(result, client)
    local locations = result or {}

    locations = vim.islist(locations) and locations or { locations }
    if not client then
      return done(nil)
    elseif #locations == 0 then
      return done({})
    end

    done(vim.tbl_map(function(item)
      return { filename = item.filename, lnum = item.lnum, col = item.col - 1, text = item.text or "" }
    end, vim.lsp.util.locations_to_items(locations, client.offset_encoding)))
  end)
end

-- Whether the project says how the buffer is compiled, and clangd reads it that way: a name that clangd does not know
-- for a macro then is none.
---@param buf integer
---@return boolean
function M.knows(buf)
  return clangd_asm.client(buf) ~= nil and clangd_asm.command(buf) ~= nil
end

-- done(is_macro): whether the word is a macro here. One that the compiler or its command line defines has no place.
---@param at asm_word
---@param done fun(is_macro: boolean)
function M.is_macro(at, done)
  ask("textDocument/hover", at.source, at.row, at.first, nil, function(result)
    local contents = result and result.contents
    local text = type(contents) == "table" and contents.value or ""

    done(text:find("^[^\n]*macro") ~= nil)
  end)
end

-- done(text): what the macro called at ROW and COLUMN expands to; "" where no macro is called there, nil where clangd
-- does not say, as for more than 2 kB of text.
---@param source asm_source
---@param row integer
---@param column integer
---@param done fun(text: string?)
function M.expansion(source, row, column, done)
  ask("textDocument/hover", source, row, column, nil, function(result, client)
    local contents = result and result.contents
    local text = type(contents) == "table" and contents.value or ""

    if text:find("^[^\n]*macro") then
      -- The macro's definition, then this line and the expansion, all in one code block.
      return done(text:match("// Expands to\n(.-)\n```"))
    end

    done(client and M.knows(source.buf) and "" or nil)
  end)
end

-- The lines that the preprocessor leaves out of each document, the first and last of each range. clangd tells them
-- since version 17.
local left_out = {} ---@type table<string, integer[][]> by URI

-- The same for files that buffers include, false where clangd does not tell them; and who waits for one being read.
local left_out_of_files = {} ---@type table<string, integer[][]|false>
local waiting = {} ---@type table<string, fun()[]>

---@param params { textDocument: { uri: string }, regions: lsp.Range[] }
function M.remember_left_out(params)
  left_out[params.textDocument.uri] = vim.tbl_map(function(region)
    return { region.start.line + 1, region["end"].line + 1 }
  end, params.regions)
end

-- The lines of the buffer that the preprocessor leaves out, nil where that is not known.
---@param buf integer
---@return integer[][]?
function M.left_out(buf)
  return M.knows(buf) and left_out[uris.from_buf(buf)] or nil
end

-- The options that #define what the buffer does before its last #include: a file often sets what the ones it includes
-- ask for, as in #define VEC_SIZE 32.
---@param source asm_source
---@return string[]
local function own_definitions(source)
  local unseen, options, last_include = M.left_out(source.buf) or {}, {}, 0

  for lnum, line in ipairs(source.lines) do
    last_include = line:find("^%s*#%s*include") and lnum or last_include
  end

  for lnum = 1, last_include do
    local name, value = source.lines[lnum]:match("^%s*#%s*define%s+([%a_][%w_]*)%f[%s%z](.*)$")

    if name and not value:find("\\%s*$") and not conditional_code.is_hidden(unseen, lnum) then
      value = value:gsub("/%*.-%*/", ""):gsub("//.*$", ""):gsub("/%*.*$", "")
      vim.list_extend(options, { "-D", name .. "=" .. vim.trim(value) })
    end
  end

  return options
end

-- done(ranges): the lines that the preprocessor leaves out of a file that the buffer includes, nil where that is not
-- known. clangd reads the file by itself for that, with the buffer's command and what the buffer #defines.
---@param source asm_source
---@param path string
---@param done fun(ranges: integer[][]?)
function M.left_out_of(source, path, done)
  local client, command = clangd_asm.client(source.buf), clangd_asm.command(source.buf)
  local opened = require("features.util.buffer_by_name").find(path)
  local stat, text = source_file.stat(path), source_file.text(path)

  if not client or not command or not stat or not text then
    return done(nil)
  elseif opened and client.attached_buffers[opened] then
    return done(M.left_out(opened))
  elseif waiting[path] then
    return table.insert(waiting[path], function()
      M.left_out_of(source, path, done)
    end)
  end

  local arguments = vim.list_slice(command.compilationCommand, 1, #command.compilationCommand - 1)

  vim.list_extend(arguments, own_definitions(source))

  -- The same file may come out otherwise where another one includes it.
  local key = table.concat({ path, stat.mtime.sec, stat.mtime.nsec, unpack(arguments) }, "\0")

  if left_out_of_files[key] ~= nil then
    return done(left_out_of_files[key] or nil)
  end

  local document = { uri = uris.from_fname(path) }
  local timer

  waiting[path] = {}

  local function finish(is_read)
    if not timer then
      return
    end

    timer:close()
    timer = nil

    local ranges, next_ones = left_out[document.uri], waiting[path]

    client.rpc.notify("textDocument/didClose", { textDocument = document })
    left_out[document.uri], waiting[path] = nil, nil
    if is_read then
      left_out_of_files[key] = ranges or false
    end

    done(is_read and ranges or nil)
    for _, ask_again in ipairs(next_ones) do
      ask_again()
    end
  end

  timer = vim.defer_fn(finish, PATIENCE_MS)
  arguments[#arguments + 1] = path
  clangd_asm.give_command(client, path, {
    workingDirectory = command.workingDirectory,
    compilationCommand = arguments,
  })

  client.rpc.notify("textDocument/didOpen", {
    textDocument = { uri = document.uri, languageId = "c", version = 0, text = text },
  })

  -- Answered once the document is built, and the lines are told before that.
  client:request("textDocument/documentSymbol", { textDocument = document }, function()
    finish(true)
  end, source.buf)
end

return M
