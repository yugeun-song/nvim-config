-- Modified from https://github.com/LazyVim/starter (Apache-2.0). See THIRD-PARTY-NOTICES.
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"

if not (vim.uv or vim.loop).fs_stat(lazypath) then
  local lazyrepo = "https://github.com/folke/lazy.nvim.git"
  -- LF files, as lazy.nvim clones every other plugin: Git for Windows sets core.autocrlf=true for the whole system.
  local out = vim.fn.system({
    "git",
    "clone",
    "-c",
    "core.autocrlf=false",
    "--filter=blob:none",
    "--branch=stable",
    lazyrepo,
    lazypath,
  })

  if vim.v.shell_error ~= 0 then
    vim.api.nvim_echo({
      { "Failed to clone lazy.nvim:\n", "ErrorMsg" },
      { out, "WarningMsg" },
      { "\nPress any key to exit..." },
    }, true, {})

    vim.fn.getchar()
    os.exit(1)
  end
end

vim.opt.rtp:prepend(lazypath)

-- Windows only: matchit before the runtimepath fills, lazy's update checks when idle
-- (lua/features/util/windows/lazy_nvim.lua).
local on_windows = vim.fn.has("win32") == 1 and require("features.util.windows.lazy_nvim") or nil
local early_packs = on_windows and on_windows.load_early_packs() or {}

require("lazy").setup({
  spec = {
    { "LazyVim/LazyVim", import = "lazyvim.plugins" },
    -- lazy.nvim imports the files of a directory, not its subdirectories: lua/plugins/*.lua, then one directory per
    -- LazyVim category.
    { import = "plugins" },
    { import = "plugins.ui" },
    { import = "plugins.editor" },
    { import = "plugins.lang" },
    { import = "plugins.dap" },
    { import = "plugins.util" },
    -- Last: its Windows gate filters Mason's list after every other spec has added to it.
    { import = "plugins.lsp" },
  },
  defaults = {
    -- Every plugin of this configuration loads on its own trigger (event, ft, cmd, keys); one without a trigger
    -- would never load, so each states when it is needed. LazyVim's own plugins carry theirs.
    lazy = true,
    version = false,
  },
  install = { colorscheme = { "gruvbox-material", "tokyonight" } },
  checker = {
    enabled = true,
    notify = false,
  },
  performance = {
    rtp = {
      disabled_plugins = {
        "gzip",
        "netrwPlugin",
        "tarPlugin",
        "tohtml",
        "tutor",
        "zipPlugin",
      },
      paths = early_packs,
    },
  },
})

if on_windows then
  on_windows.defer_update_checks()
end
