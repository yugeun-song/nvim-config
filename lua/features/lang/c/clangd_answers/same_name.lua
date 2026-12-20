-- One name that several programs of a project define. clangd tells names that other files can use apart by the name alone,
-- and static ones by the name of their file without its directory. So the references to main, or to a static helper() of
-- a/main.c, are those of every main and of every other main.c's helper(), and a definition is any program's. A program
-- defines a name once: a source file that defines it means its own.
local compare_paths = require("features.util.compare_paths")
local knowledge_of = require("features.lang.c.clangd_answers.knowledge")
local places = require("features.lang.c.clangd_answers.places")
local source_file = require("features.util.source_file")
local steps = require("features.util.steps")
local symbol_search = require("features.lang.c.symbol_search")
local uris = require("features.util.uri")

local M = {}

local REFERENCES = "textDocument/references"

-- What clangd answers another question about the same name, {} for an error.
local function asked(knowledge, question, method, context, await)
  local params = vim.tbl_extend("force", question.params, { context = context })

  return await(function(done)
    local is_sent = knowledge.request(knowledge.client, method, params, function(err, result)
      result = not err and result or {}
      done(places.of(result) and { result } or result)
    end, question.buf)

    if not is_sent then
      done({})
    end
  end)
end

local function place_of(entry)
  local uri, range = places.of(entry)

  return uri and range and uri .. " " .. knowledge_of.start_key(range.start)
end

-- The entries of one list whose places are not in the other.
local function without(entries, others)
  local known = {}

  for _, entry in ipairs(others) do
    known[place_of(entry) or ""] = true
  end

  return vim.tbl_filter(function(entry)
    return not known[place_of(entry) or ""]
  end, entries)
end

---@class name_owner a source file that defines the name
---@field path string
---@field entries table[] where
---@field is_static boolean

-- The source files that define the name, by their keys, as the declared places among its references show.
---@param knowledge clangd_knowledge
---@param question clangd_question
---@param declared table[]
---@return table<string, name_owner>
local function owners_in(knowledge, question, declared)
  local open = knowledge_of.open_buffers(knowledge)
  local pattern = "%f[%w_]" .. vim.pesc(question.name) .. "%f[^%w_]"
  local owners, read = {}, {}

  for _, entry in ipairs(declared) do
    local uri, range = places.of(entry)
    local file = uri and knowledge_of.file_of_uri(knowledge, uri, open)

    if file and range and not places.in_header(file.path) then
      read[file.key] = read[file.key]
        or (file.buf and vim.api.nvim_buf_get_lines(file.buf, 0, -1, false) or source_file.lines(file.path) or {})

      local lines, lnum = read[file.key], range.start.line + 1
      local role = symbol_search.role(lines, lnum, pattern, { static = true, member = true })

      if (role == "definition" or role == "made") and not symbol_search.is_weak(lines[lnum]) then
        local owner = owners[file.key] or { path = file.path, entries = {}, is_static = false }

        table.insert(owner.entries, entry)
        owner.is_static = owner.is_static or symbol_search.role(lines, lnum, pattern, { member = true }) == nil
        owners[file.key] = owner
      end
    end
  end

  return owners
end

local function source_files(entries)
  local files = {}

  for _, entry in ipairs(entries) do
    local uri = places.of(entry)

    if uri and not places.in_header(uri) then
      files[uri] = true
    end
  end

  return vim.tbl_count(files)
end

-- References without those in files that define the name themselves, where this file does or they do so for no other.
local function references(knowledge, question, entries, await)
  if source_files(entries) < 2 then
    return entries
  end

  local has_declared = vim.tbl_get(question.params, "context", "includeDeclaration") == true
  local others = asked(knowledge, question, REFERENCES, { includeDeclaration = not has_declared }, await)
  local declared = has_declared and without(entries, others) or without(others, entries)
  local owners = owners_in(knowledge, question, declared)
  local home = compare_paths.key(vim.api.nvim_buf_get_name(question.buf))
  local open = knowledge_of.open_buffers(knowledge)

  if vim.tbl_count(owners) < 2 then
    return entries
  end

  return vim.tbl_filter(function(entry)
    local uri = places.of(entry)
    local file = uri and knowledge_of.file_of_uri(knowledge, uri, open)
    local owner = file and file.key ~= home and owners[file.key]

    return not owner or not (owners[home] or owner.is_static)
  end, entries)
end

-- Whether a source file includes a header: false where it includes another one by the same name, nil where that does not
-- show in the file.
local function includes(path, header)
  for _, line in ipairs(source_file.lines(path) or {}) do
    local opening, name = line:match('^%s*#%s*include%a*%s*(["<])([^">]+)[">]')

    if name and vim.endswith(header, "/" .. (name:gsub("^[./]+", ""))) then
      local beside = opening == '"' and vim.fs.normalize(vim.fs.joinpath(vim.fs.dirname(path), name))

      return not (beside and source_file.stat(beside) and compare_paths.key(beside) ~= compare_paths.key(header))
    end
  end

  return nil
end

-- The definition of the program that this file belongs to: one in its own directory, else the one whose file includes the
-- header that declares the name here. Where neither tells, all of them, the nearest first.
local function definition(knowledge, question, entries, await)
  local uri = #entries == 1 and places.of(entries[1])
  local path = uri and vim.startswith(uri, "file:") and uris.to_fname(uri)
  local home = vim.api.nvim_buf_get_name(question.buf)

  if not path or places.in_header(path) or vim.fs.dirname(path) == vim.fs.dirname(home) then
    return entries
  end

  local declaration = asked(knowledge, question, "textDocument/declaration", nil, await)[1]
  local declared_in = declaration and places.of(declaration)
  local header = declared_in and uris.to_fname(declared_in) or path

  if places.in_header(header) and includes(path, header) then
    return entries
  end

  local all = asked(knowledge, question, REFERENCES, { includeDeclaration = true }, await)
  local used = asked(knowledge, question, REFERENCES, { includeDeclaration = false }, await)
  local owners = {}

  for _, owner in pairs(owners_in(knowledge, question, without(all, used))) do
    if not owner.is_static then
      owners[#owners + 1] = owner
    end
  end

  if #owners < 2 then
    return entries
  end

  local beside = vim.tbl_filter(function(owner)
    return vim.fs.dirname(owner.path) == vim.fs.dirname(home)
  end, owners)

  local same = #beside > 0 and beside
    or vim.tbl_filter(function(owner)
      return places.in_header(header) and includes(owner.path, header) == true
    end, owners)

  local found = {}

  owners = compare_paths.nearest_first(#same > 0 and same or owners, home, function(owner)
    return owner.path
  end)

  for _, owner in ipairs(owners) do
    vim.list_extend(found, owner.entries)
  end

  return found
end

local TELL_APART = { [REFERENCES] = references, ["textDocument/definition"] = definition }

-- done(entries): the entries of an answer that are the very thing the question is about.
---@param knowledge clangd_knowledge
---@param question clangd_question
---@param entries table[]
---@param done fun(entries: table[])
function M.tell_apart(knowledge, question, entries, done)
  local by_method = question.name and TELL_APART[question.method]

  if not by_method then
    return done(entries)
  end

  steps.run(function(await)
    done(by_method(knowledge, question, entries, await))
  end, function(message)
    vim.notify(message, vim.log.levels.ERROR)
  end)
end

return M
