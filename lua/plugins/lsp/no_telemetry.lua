-- Language servers that send data off the machine or download external packages by default, told not to.
-- docker-language-server sends telemetry and looks up FROM images at Docker Scout; vtsls runs npm in the background
-- for Automatic Type Acquisition; julials defaults SYMBOL_CACHE_DOWNLOAD=1 (also guarded in fixed_commands.lua).
-- Through vim.lsp.config, so which servers start stays LazyVim's and mason-lspconfig's to decide.
return {
  "neovim/nvim-lspconfig",
  opts = function()
    vim.lsp.config("docker_language_server", {
      init_options = { telemetry = "off" },
      settings = {
        docker = { lsp = { telemetry = "off", experimental = { vulnerabilityScanning = false } } },
      },
    })

    vim.lsp.config("vtsls", {
      settings = {
        typescript = { disableAutomaticTypeAcquisition = true },
      },
    })
  end,
}
