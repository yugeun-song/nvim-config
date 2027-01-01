-- Blood: the installed toolchain's own server (`blood lsp`). Its parser and queries come from the sources of that same
-- release; the parser's mirror, tree-sitter-blood, lags behind them. The toolchain's directory joins PATH when
-- nvim-lspconfig loads (lua/features/lang/blood/toolchain.lua).

-- nvim-treesitter's tier of a parser that still changes.
local UNSTABLE = 2

return {
  {
    "nvim-treesitter/nvim-treesitter",
    opts = function(_, opts)
      local toolchain = require("features.lang.blood.toolchain")

      if not toolchain.release() then
        return
      end

      opts.ensure_installed = opts.ensure_installed or {}
      vim.list_extend(opts.ensure_installed, { "blood" })

      -- nvim-treesitter reads its list of parsers again, and fires this, before each installation and update.
      vim.api.nvim_create_autocmd("User", {
        pattern = "TSUpdate",
        group = vim.api.nvim_create_augroup("treesitter_blood_parser", { clear = true }),
        callback = function()
          local release = toolchain.release()

          if not release then
            return
          end

          require("nvim-treesitter.parsers").blood = {
            install_info = {
              url = "https://github.com/anomalyco/blood",
              revision = release,
              location = "editors/tree-sitter",
              generate = true,
              generate_from_json = false,
              queries = "editors/nvim/queries/blood",
            },
            tier = UNSTABLE,
          }
        end,
        desc = "Tell nvim-treesitter where the installed Blood release's parser is",
      })
    end,
  },
  {
    "neovim/nvim-lspconfig",
    opts = function(_, opts)
      require("features.lang.blood.toolchain").add_to_path()
      opts.servers = opts.servers or {}
      opts.servers.blood = { enabled = vim.fn.executable("blood") == 1, mason = false }
    end,
  },
}
