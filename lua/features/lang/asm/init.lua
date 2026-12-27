-- gd, gr and K for GNU assembler: in assembler files, and in C, C++ and CUDA while the cursor is in the template of an
-- asm statement, which clangd only knows as a string, or in a .macro, which a header holds for assembler files. They are
-- the language server's own keys; anywhere else they do in C what LazyVim gives them.
local M = {}

local C_FILETYPES = { "c", "cpp", "cuda", "objc", "objcpp" }

local KEYS = {
  {
    lhs = "gd",
    desc = "Goto Definition",
    run = function()
      require("features.lang.asm.definition_navigation").definition()
    end,
  },
  {
    lhs = "gr",
    desc = "References",
    nowait = true,
    run = function()
      require("features.lang.asm.reference_navigation").references()
    end,
  },
  {
    lhs = "K",
    desc = "Hover",
    run = function()
      require("features.lang.asm.definition_navigation").hover()
    end,
  },
}

-- What a key does in any other buffer: LazyVim's mapping for a buffer with a language server, else Neovim's command.
local function run_usual(lhs)
  local has_server = #vim.lsp.get_clients({ bufnr = 0, method = "textDocument/definition" }) > 0
  local rhs

  for _, key in ipairs(has_server and vim.tbl_get(LazyVim.opts("nvim-lspconfig"), "servers", "*", "keys") or {}) do
    if key[1] == lhs then
      rhs = key[2]
    end
  end

  if type(rhs) == "function" then
    rhs()
  else
    vim.api.nvim_feedkeys(vim.keycode(rhs or lhs), rhs and "m" or "n", false)
  end
end

local function in_assembler(key)
  return function()
    if require("features.lang.asm.source_text").word_at_cursor() then
      key.run()
    else
      run_usual(key.lhs)
    end
  end
end

for _, key in ipairs(KEYS) do
  key.in_c = in_assembler(key)
end

-- The same keys in LazyVim's form, for a server's keys: LazyVim sets its own when a server attaches, then the server's.
---@param is_c boolean whether they act in the file's assembler only
function M.server_keys(is_c)
  return vim.tbl_map(function(key)
    return { key.lhs, is_c and key.in_c or key.run, desc = key.desc, nowait = key.nowait }
  end, KEYS)
end

local function map(buf)
  local is_c = vim.bo[buf].filetype ~= "asm"

  for _, key in ipairs(KEYS) do
    vim.keymap.set("n", key.lhs, is_c and key.in_c or key.run, {
      buffer = buf,
      desc = key.desc,
      -- Neovim's own gr commands stay reachable in C without a server.
      nowait = not is_c and key.nowait,
    })
  end
end

-- Set up by the first buffer that needs it, which is already past its FileType: that one is mapped here.
function M.setup()
  local filetypes = vim.list_extend({ "asm" }, C_FILETYPES)

  vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup("assembly_navigation", { clear = true }),
    pattern = filetypes,
    callback = function(args)
      map(args.buf)
    end,
    desc = "gd, gr and K in assembler and in a C file's assembler",
  })

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.list_contains(filetypes, vim.bo[buf].filetype) then
      map(buf)
    end
  end
end

return M
