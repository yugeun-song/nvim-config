-- Parts adapted from https://github.com/LazyVim/LazyVim (Apache-2.0). See THIRD-PARTY-NOTICES.
-- LazyVim loads these before a file's first screen, which needs neither: they load right after it (rule 3 of
-- docs/structure.md#lazy-loading). A C file's first screen: 91 to 63 ms.
-- An empty dashboard start keeps LazyVim's file triggers instead of VeryLazy, so opening `nvim` does not load
-- nvim-lspconfig, Mason and gitsigns before a file is opened (on `nvim DIR` with a session, persistence.load()
-- fires BufRead and loads them normally).
local function defer_after_first_screen(_, event)
  if vim.fn.argc(-1) == 0 then
    return event
  end

  return { "VeryLazy" }
end

return {
  {
    -- vim.lsp.enable() attaches the buffers already open, so the file's server still starts.
    "neovim/nvim-lspconfig",
    event = defer_after_first_screen,
  },
  {
    -- Its signs wait for an asynchronous git diff anyway; setup attaches every open buffer.
    "lewis6991/gitsigns.nvim",
    event = defer_after_first_screen,
  },
  {
    -- LazyVim's config, with the install check (a registry read and a lookup per package) a few seconds later.
    "mason-org/mason.nvim",
    config = function(_, opts)
      require("mason").setup(opts)

      local registry = require("mason-registry")

      registry:on("package:install:success", function()
        vim.defer_fn(function()
          require("lazy.core.handler.event").trigger({ event = "FileType", buf = vim.api.nvim_get_current_buf() })
        end, 100)
      end)

      vim.defer_fn(function()
        registry.refresh(function()
          local tools = opts.ensure_installed or {}

          if vim.fn.has("win32") == 1 then
            tools = require("features.lsp.mason.windows_install_gate").filter(tools)
          end

          for _, tool in ipairs(tools) do
            local ok, package = pcall(registry.get_package, tool)

            if ok and package and not package:is_installed() then
              package:install()
            end
          end
        end)
      end, 3000)
    end,
  },
}
