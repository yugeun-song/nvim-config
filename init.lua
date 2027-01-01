-- BUG: mkdir() with "p" accepts a directory that exists, but fails (E739) when another Neovim makes it at the same
-- moment. Of several Neovims that start together for the first time, some then stop in vim.loader, lazy.nvim or a
-- plugin. After such a failure one more directory of the path exists, so the call is repeated.
local MAX_PATH_DEPTH = 32
local make_directory = vim.fn.mkdir

---@diagnostic disable-next-line: duplicate-set-field
vim.fn.mkdir = function(name, flags, ...)
  local is_made, result

  for _ = 1, MAX_PATH_DEPTH do
    is_made, result = pcall(make_directory, name, flags, ...)
    if is_made then
      return result
    end

    if not (tostring(flags):find("p", 1, true) and tostring(result):find("E739:.*file already exists")) then
      break
    end
  end

  error(result, 0)
end

-- Bytecode cache before startup modules load (lazy.nvim enables it later).
local load_source = loadfile

vim.loader.enable()

-- BUG: Neovim before 0.13.1 writes a file of that cache in two steps. Another Neovim that starts meanwhile, after an
-- update of the plugins for example, reads a part of it: require() then returns true instead of the module, or fails
-- with "malformed bytecode". The module's source is read instead.
-- TODO: remove this block once Neovim 0.13.1 is the oldest supported (https://github.com/neovim/neovim/pull/43421).
if vim.fn.has("nvim-0.13.1") == 0 then
  local load_cached = loadfile

  _G.loadfile = function(filename, mode, env)
    local chunk = load_cached(filename, mode, env)

    -- A file without its second part is an empty chunk, which ends in its first line. So does a module of one line,
    -- which is only read twice.
    if chunk and debug.getinfo(chunk, "S").lastlinedefined > 1 then
      return chunk
    end

    return load_source(filename, mode, env)
  end
end

-- Modified from https://github.com/LazyVim/starter (Apache-2.0). See THIRD-PARTY-NOTICES.
-- LazyVim refuses Neovim before 0.11.2; 0.11 starts with a notice.
if vim.fn.has("nvim-0.12") == 0 then
  vim.api.nvim_create_autocmd("User", {
    pattern = "VeryLazy",
    once = true,
    callback = function()
      vim.notify(
        ("Neovim %s: this configuration needs 0.12, and some features fail. :checkhealth config"):format(
          tostring(vim.version())
        ),
        vim.log.levels.WARN,
        { title = "nvim-config" }
      )
    end,
  })
end

-- require() never looks in the current directory: LuaJIT's package.path and cpath start with ./?.lua and ./?.dll
-- (./?.so), so requiring a module that is not installed (a plugin lazy.nvim could not fetch) would run a repository's
-- file or load its library. Neovim finds Lua modules on 'runtimepath' with a loader of its own, before these.
local is_windows = vim.fn.has("win32") == 1

for _, field in ipairs({ "path", "cpath" }) do
  local kept = {}

  for template in package[field]:gmatch("[^;]+") do
    if (is_windows and template:match("^%a:[/\\]")) or (not is_windows and template:match("^/")) then
      kept[#kept + 1] = template
    end
  end

  package[field] = table.concat(kept, ";")
end

-- PATH without empty or relative entries, which name the current directory (lua/features/util/path_variable.lua).
require("features.util.path_variable").clean_environment()

-- Windows: a program named without a directory is started from PATH only, executable() and exepath() remember
-- their answers (lua/features/util/windows/executable_lookup_cache.lua), and Visual Studio's MSVC environment is set
-- as a Developer Prompt would (lua/features/lang/c/msvc_toolchain/developer_environment.lua).
if vim.fn.has("win32") == 1 then
  -- Windows, libuv (every vim.system() and job) and cmd.exe look in the current directory before PATH: a repository
  -- holding a "clangd.exe" or "rg.exe" would be run for whichever tool this machine lacks. This variable, Windows'
  -- own switch, turns that off for Neovim and what it starts; in :terminal's cmd.exe a program of the current
  -- directory then takes .\name, as in PowerShell. One set outside Neovim is kept.
  if not vim.uv.os_getenv("NoDefaultCurrentDirectoryInExePath") then
    vim.uv.os_setenv("NoDefaultCurrentDirectoryInExePath", "1")
  end

  require("features.util.windows.executable_lookup_cache").install()
  -- vim.ui.open() without cmd.exe, which would read & in a URL as a command.
  require("features.util.windows.open_target").install()
  require("features.lang.c.msvc_toolchain.developer_environment").setup()
end

-- Programs registered by path (<leader>uX): one stat when none is, the module only when one is.
if vim.uv.fs_stat(require("features.util.storage").path("state", "registered_programs.json")) then
  require("features.util.tool_paths").setup()
end

require("features.editor.open_folder").startup()
require("features.editor.open_in_running_instance").setup()
require("features.ui.terminal_background").setup()

-- The first start after :ManagedPathsReset says what it did, or why it did nothing, once the UI is up. One stat
-- at every start; the module loads only when the reset left its flag.
if vim.uv.fs_stat(require("features.util.storage").path("state", "reset_report_unread")) then
  pcall(function()
    require("features.util.managed_paths").announce_report()
  end)
end

require("config.lazy")
