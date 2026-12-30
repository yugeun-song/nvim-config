-- C-family buffers: indentation from the project, else the C coding style's; gf on #include; <C-]> through tags; clangd's
-- answers held to the files and the program as they are.
-- The macro painter starts with the assembly painters (lua/plugins/lang/asm.lua), whose scanner it shares.
local M = {}

-- clangd's languages, which the C coding style (its indentation, clang-format's style, 100 columns) serves too.
-- lua/config/options.lua and all_ifdef_branches/filetypes.lua read them.
M.C_FAMILY = { "c", "cpp", "cuda", "objc", "objcpp" }

-- <C-]> goes through tags in these.
M.TAGGED = { "c", "cpp", "cuda", "asm" }

-- gf on #include serves these.
M.FILETYPES = vim.list_extend(vim.list_slice(M.C_FAMILY), { "asm", "ld" })

function M.setup()
  local group = vim.api.nvim_create_augroup("c_and_cpp", { clear = true })

  require("features.lang.c.coding_style").setup()

  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = M.C_FAMILY,
    callback = function(args)
      require("features.lang.c.indentation").apply(args.buf)
      require("features.lang.c.coding_style").apply(args.buf)
    end,
    desc = "Indent C-family files per .clang-format; without one, the C coding style of styles/c_family",
  })

  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = M.FILETYPES,
    callback = function(args)
      require("features.lang.c.include_gf").map(args.buf)
    end,
    desc = "gf on #include opens the header the project's compile database, tags or cscope place in the project",
  })

  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(args)
      if vim.list_contains(M.TAGGED, vim.bo[args.buf].filetype) then
        vim.bo[args.buf].tagfunc = ""
      end
    end,
    desc = "Clear LSP tagfunc on C, C++, CUDA and assembler buffers so <C-]> falls back to tags file",
  })

  require("features.lang.c.clangd_answers").setup()
end

return M
