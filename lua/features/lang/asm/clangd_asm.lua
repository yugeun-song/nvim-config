-- clangd_asm: a second clangd, for assembler files, that reads them as C. Of its answers only what the preprocessor did
-- is true: the file an #include names, a word's #define, a macro's uses. gd, gr and K ask it for that
-- (definition_navigation.lua), gf for headers (lua/features/lang/c/include_gf.lua), and nothing else is offered.
local c_mode_command = require("features.lang.asm.c_mode_command")

local M = { NAME = "clangd_asm" }

local PATIENCE_MS = 2000

local KEPT_CAPABILITIES =
  { "positionEncoding", "textDocumentSync", "definitionProvider", "hoverProvider", "referencesProvider" }

---@param buf integer
---@return vim.lsp.Client?
function M.client(buf)
  return vim.lsp.get_clients({ bufnr = buf, name = M.NAME })[1]
end

-- done(hits): the locations clangd_asm answers for a word, none after PATIENCE_MS: { filename, lnum, col, text } each.
---@param client vim.lsp.Client
---@param method string
---@param at asm_word
---@param context table?
---@param done fun(hits: table[])
function M.request(client, method, at, context, done)
  local buf, encoding = at.source.buf, client.offset_encoding
  local character = vim.str_utfindex(at.source.lines[at.row], encoding, at.first - 1, false)

  local params = {
    textDocument = vim.lsp.util.make_text_document_params(buf),
    position = { line = at.row - 1, character = character },
    context = context,
  }

  local timer
  local is_answered = false

  local function finish(hits)
    if is_answered then
      return
    end

    is_answered = true
    if timer and not timer:is_closing() then
      timer:close()
    end

    done(hits)
  end

  local sent, id = client:request(method, params, function(err, result)
    local locations = not err and result or {}

    locations = vim.islist(locations) and locations or { locations }
    finish(vim.tbl_map(function(item)
      return { filename = item.filename, lnum = item.lnum, col = item.col - 1, text = item.text or "" }
    end, vim.lsp.util.locations_to_items(locations, encoding)))
  end, buf)

  if not sent then
    return finish({})
  end

  timer = vim.defer_fn(function()
    pcall(client.cancel_request, client, id)
    finish({})
  end, PATIENCE_MS)
end

-- In C a $ belongs to the identifier after it, so AT&T's $SIZE is no use of the macro SIZE; the assembler's
-- preprocessor takes it for a token of its own. A blank in its place keeps every column. Macro definitions stay as
-- they are, since K shows them.
local function with_dollars_blanked(text)
  if not text:find("$", 1, true) then
    return text
  end

  local is_directive = false

  return (
    text:gsub("[^\n]+", function(line)
      is_directive = is_directive or line:find("^%s*#") ~= nil

      local kept = is_directive

      is_directive = is_directive and line:find("\\%s*$") ~= nil

      return not kept and line:gsub("%$", " ") or nil
    end)
  )
end

local function send_as_c(client)
  local notify = client.rpc.notify

  -- Copies: Neovim gives the same changes to every client of the buffer.
  local function as_c(part)
    return vim.tbl_extend("force", part, { text = with_dollars_blanked(part.text) })
  end

  client.rpc.notify = function(method, params)
    if method == "textDocument/didOpen" then
      params = vim.tbl_extend("force", params, { textDocument = as_c(params.textDocument) })
    elseif method == "textDocument/didChange" then
      params = vim.tbl_extend("force", params, { contentChanges = vim.tbl_map(as_c, params.contentChanges) })
    end

    return notify(method, params)
  end
end

-- clangd reads assembler as C through its fallback flags, or where the project's .clangd says so. Where a compile
-- database says how the file is assembled, it refuses every request: the file then gets that command in C mode, and
-- clangd leaves the buffer when it reads none of them.
local function make_readable(client, buf)
  local codes = vim.lsp.protocol.ErrorCodes
  local file = vim.uv.fs_realpath(vim.api.nvim_buf_get_name(buf)) or vim.api.nvim_buf_get_name(buf)
  local params = {
    textDocument = vim.lsp.util.make_text_document_params(buf),
    position = { line = 0, character = 0 },
  }

  local function probe(unreadable)
    if client:is_stopped() or not client.attached_buffers[buf] then
      return
    end

    client:request("textDocument/definition", params, function(err)
      if err and err.code ~= codes.RequestCancelled and err.code ~= codes.ContentModified then
        unreadable()
      end
    end, buf)
  end

  local function try(commands, i)
    local command = commands[i]

    if not command then
      vim.lsp.buf_detach_client(buf, client.id)
      if vim.tbl_isempty(client.attached_buffers) then
        client:stop()
      end

      return
    end

    -- On Windows clangd keys these by the native spelling of the path.
    if vim.fn.has("win32") == 1 then
      file = file:gsub("/", "\\")
      command.workingDirectory = command.workingDirectory:gsub("/", "\\")
    end

    client:notify("workspace/didChangeConfiguration", {
      settings = { compilationDatabaseChanges = { [file] = command } },
    })

    probe(function()
      try(commands, i + 1)
    end)
  end

  probe(function()
    c_mode_command.for_file(file, client.root_dir, function(commands)
      if not client:is_stopped() and client.attached_buffers[buf] then
        try(commands, 1)
      end
    end)
  end)
end

-- The server's configuration for nvim-lspconfig (lua/plugins/lang/asm.lua).
function M.server()
  local tmp = require("features.lang.c.clangd").private_tmp()

  return {
    cmd = {
      "clangd",
      "--background-index=0",
      "--clang-tidy=0",
      "--header-insertion=never",
      "--pch-storage=memory",
      "--log=error",
      "-j=" .. vim.uv.available_parallelism(),
    },
    cmd_env = { TMPDIR = tmp, TMP = tmp, TEMP = tmp },
    filetypes = { "asm" },
    root_markers = require("features.lang.asm.symbol_indexes").ROOT_MARKERS,
    -- Whole texts, so that a $ is never sent apart from what follows it.
    flags = { allow_incremental_sync = false },
    handlers = { ["textDocument/publishDiagnostics"] = function() end },
    before_init = function(params, config)
      local given = type(params.initializationOptions) == "table" and params.initializationOptions or {}
      local flags = vim.list_extend(vim.list_slice(c_mode_command.BASE), given.fallbackFlags or {})

      vim.list_extend(flags, c_mode_command.guessed_includes(config.root_dir))
      params.initializationOptions = vim.tbl_extend("force", given, { fallbackFlags = flags })
      config.init_options = params.initializationOptions
    end,
    on_init = function(client)
      local kept = {}

      for _, name in ipairs(KEPT_CAPABILITIES) do
        kept[name] = client.server_capabilities[name]
      end

      client.server_capabilities = kept
      send_as_c(client)
    end,
    on_attach = make_readable,
  }
end

return M
