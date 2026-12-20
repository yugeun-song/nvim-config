-- clangd's answers that name places, held to the files as they are now and to the name that was asked about. Every such
-- request goes through here, whoever makes it.
-- clangd reads the files that are not open when it starts and does not look at them again: what another program edits,
-- moves or deletes later stays in its answers as it was (it ignores workspace/didChangeWatchedFiles). What it is told of
-- an open document it believes, also after that document closes. So a file that an answer names and that changed since is
-- opened to clangd with the text it has now and closed again (knowledge.lua), and the question is asked once more
-- (changed_files.lua): what is shown is clangd's own answer about the files as they are. And where several programs of a
-- project define one name, what belongs to another one is told apart (same_name.lua).
local M = {}

local NAME = "clangd"
local PUBLISH = "textDocument/publishDiagnostics"

-- The requests whose answers name places, and whether the name asked for must stand there.
local NAMING_PLACES = {
  ["textDocument/definition"] = true,
  ["textDocument/declaration"] = true,
  ["textDocument/typeDefinition"] = false,
  ["textDocument/implementation"] = false,
  ["textDocument/references"] = false,
  ["workspace/symbol"] = false,
  ["callHierarchy/incomingCalls"] = false,
  ["callHierarchy/outgoingCalls"] = false,
}

---@type table<integer, clangd_knowledge> by the client's id
local watched = {}

local function watch(client)
  local knowledge_of = require("features.lang.c.clangd_answers.knowledge")
  local request, publish = client.request, client.handlers[PUBLISH] or vim.lsp.handlers[PUBLISH]
  local knowledge = knowledge_of.start(client, request)

  watched[client.id] = knowledge

  ---@diagnostic disable-next-line: duplicate-set-field
  client.request = function(self, ...)
    -- client.request(method, ...) is the older form of client:request(method, ...).
    local method, params, handler, buf = ...

    if self ~= client then
      method, params, handler, buf = self, ...
    end

    local is_named = NAMING_PLACES[method]

    if not handler or is_named == nil then
      return request(client, method, params, handler, buf)
    end

    return require("features.lang.c.clangd_answers.changed_files").ask(knowledge, {
      method = method,
      params = params,
      handler = handler,
      buf = buf and buf ~= 0 and buf or vim.api.nvim_get_current_buf(),
    }, is_named)
  end

  -- A file that clangd only reads shows no diagnostics: Neovim would make a buffer for them.
  client.handlers = vim.tbl_extend("force", client.handlers, {
    [PUBLISH] = function(err, params, ctx)
      if not (params and knowledge_of.is_only_read(knowledge, params.uri)) then
        return publish(err, params, ctx)
      end
    end,
  })
end

-- Holds the answers of every clangd that starts from now on.
function M.setup()
  local group = vim.api.nvim_create_augroup("clangd_answers", { clear = true })

  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(args)
      local client = vim.lsp.get_client_by_id(args.data.client_id)

      if client and client.name == NAME and not watched[client.id] then
        watch(client)
      end
    end,
    desc = "Hold clangd's answers to the files as they are now and to the name asked about",
  })

  vim.api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function(args)
      local client = vim.lsp.get_client_by_id(args.data.client_id)

      if not client or not watched[client.id] then
        return
      elseif client:is_stopped() then
        watched[client.id] = nil
      else
        local knowledge_of = require("features.lang.c.clangd_answers.knowledge")

        knowledge_of.remember_closed(watched[client.id], args.buf)
      end
    end,
    desc = "Remember which text clangd has of a file that closes",
  })
end

return M
