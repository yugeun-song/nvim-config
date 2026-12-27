-- :checkhealth features.editor: editing, Korean input, code search, the key cheat sheet, formatters and linters (the
-- ones the merged configuration names, checked by what conform and nvim-lint would run).
local status = require("features.util.feature_status")

local M = {}

-- Names in a formatters_by_ft entry: strings, nested lists of strings; a function decides per buffer and is skipped.
local function names_in(entry, out)
  if type(entry) == "string" then
    out[entry] = true
  elseif type(entry) == "table" then
    for _, item in ipairs(entry) do
      names_in(item, out)
    end
  end

  return out
end

local function formatters()
  local by_ft = status.plugin_options("conform.nvim").formatters_by_ft or {}
  local used = {}

  for ft, entry in pairs(by_ft) do
    for name in pairs(names_in(entry, {})) do
      used[name] = used[name] or {}
      table.insert(used[name], ft)
    end
  end

  local ok, conform = pcall(require, "conform")

  if not ok then
    status.blocked("Formatting", "conform.nvim does not load: " .. tostring(conform))

    return
  end

  local names = vim.tbl_keys(used)

  table.sort(names)
  for _, name in ipairs(names) do
    local info = conform.get_formatter_info(name)
    local fts = table.concat(used[name], ", ")

    if info.available then
      status.available("Formatter " .. name, fts)
    else
      status.blocked("Formatter " .. name, ("%s (for %s)"):format(info.available_msg or "not available", fts))
    end
  end
end

local function linters()
  local options = status.plugin_options("nvim-lint")
  local ok, lint = pcall(require, "lint")

  if not ok then
    status.blocked("Linting", "nvim-lint does not load: " .. tostring(lint))

    return
  end

  local used = {}

  for ft, names in pairs(options.linters_by_ft or {}) do
    for _, name in ipairs(names) do
      used[name] = used[name] or {}
      table.insert(used[name], ft)
    end
  end

  local names = vim.tbl_keys(used)

  table.sort(names)
  for _, name in ipairs(names) do
    local linter = lint.linters[name]
    local fts = table.concat(used[name], ", ")

    if type(linter) == "function" then
      local made, value = pcall(linter)

      linter = made and value or {}
    end

    local cmd = type(linter) == "table" and linter.cmd or nil

    if type(cmd) == "function" then
      local made, value = pcall(cmd)

      cmd = made and value or nil
    end

    if type(cmd) ~= "string" then
      status.blocked("Linter " .. name, "nvim-lint has no command for it (for " .. fts .. ")")
    elseif vim.fn.executable(cmd) == 1 then
      status.available("Linter " .. name, fts)
    else
      status.blocked("Linter " .. name, ("%s is not on PATH (for %s)"):format(cmd, fts))
    end
  end
end

local function open_folder()
  local file_managers = require("features.editor.file_managers")
  local list = file_managers.list()
  local chosen, others, unusable = nil, {}, {}

  for _, adapter in ipairs(list) do
    local ok, why = file_managers.probe(adapter)

    if ok then
      if not chosen then
        chosen = adapter
      else
        others[#others + 1] = adapter.executable
      end
    elseif why and why ~= "not on PATH" then
      unusable[#unusable + 1] = ("%s (%s)"):format(adapter.executable, why)
    end
  end

  if chosen then
    status.available(
      "Open Folder",
      chosen.executable
        .. (#others > 0 and (" (also installed, ranked lower: " .. table.concat(others, ", ") .. ")") or "")
    )

    for _, detail in ipairs(unusable) do
      vim.health.warn("Open Folder skipped " .. detail)
    end
  else
    local names = vim.tbl_map(function(adapter)
      return adapter.executable
    end, list)

    local reason = #unusable > 0
        and ("disabled; installed file managers could not run: " .. table.concat(unusable, "; "))
      or ("disabled; none of " .. table.concat(names, ", ") .. " is on PATH")

    status.blocked(
      "Open Folder",
      reason .. " (<leader>fp, recent projects, still works)",
      vim.tbl_map(function(adapter)
        return adapter.url
      end, list)
    )
  end

  for _, line in ipairs(file_managers.reports()) do
    vim.health.info("Open Folder reported " .. line)
  end
end

local function editing()
  status.available("File explorer (mini.files), reload on external change, diagnostics on hold, indent stops")
  open_folder()

  local backend, why = require("features.editor.open_in_running_instance").raise_backend()

  if backend then
    status.available("Open in the running instance (scripts/open-at.lua)", "raises windows through " .. backend.name)
  elseif why and why:find("GNOME") then
    status.unsupported("Window raise for scripts/open-at.lua", why)
  else
    status.blocked("Window raise for scripts/open-at.lua", why or "no way to raise a window found")
  end
end

local function neovide_preedit()
  if vim.g.neovide then
    if status.plugin_installed("neov-ime.nvim") then
      status.available("IME preedit in Neovide (neov-ime)")
    else
      status.blocked("IME preedit in Neovide (neov-ime)", "the plugin is not installed", { ":Lazy install" })
    end
  end
end

local function korean_input()
  status.available("Korean langmap (Normal-mode keys typed in Hangul mode work)")

  local backends = require("features.editor.korean_input.backends")

  if backends.remote() then
    status.unsupported(
      "English on leaving Insert, IME and Caps Lock in the statusline over SSH",
      "they would read and switch the remote host's IME and keyboard"
    )

    neovide_preedit()

    return
  end

  local is_wsl_host = vim.fn.has("wsl") == 1 and not require("features.editor.korean_input.wsl_bridge").in_container()

  if is_wsl_host then
    local wsl_bridge = require("features.editor.korean_input.wsl_bridge")
    local cfg, why = wsl_bridge.resolve()

    if cfg then
      local detail = ("%s wsl-watch-input-state %s"):format(cfg.exe, cfg.target)

      status.available("English on leaving Insert", detail)
      if wsl_bridge.watch_failure() then
        status.blocked("IME and Caps Lock in the statusline", "the watcher stopped: " .. wsl_bridge.watch_failure())
      else
        status.available("IME and Caps Lock in the statusline", detail)
      end

      for _, line in ipairs(wsl_bridge.reports()) do
        vim.health.info("windows_ime_helper reported " .. line)
      end
    else
      if vim.uv.os_getenv("NVIM_WSL_UI_PID") then
        status.blocked("WSL host IME bridge", why or "invalid host IME bridge environment")
      end

      local fallback = backends.english_commands({ build = false })[1]
      local advice = {
        "start Neovim on Windows once with Visual Studio's cl installed so it builds windows_ime_helper",
      }

      if fallback then
        status.available("English on leaving Insert", vim.fs.basename(fallback.program))
      else
        status.blocked(
          "English on leaving Insert",
          "host windows_ime_helper is unavailable (" .. (why or "not found") .. ") and im-select.exe is not on PATH",
          { advice[1] .. ", or install im-select.exe" }
        )
      end

      status.blocked(
        "IME and Caps Lock in the statusline",
        "host windows_ime_helper is unavailable: " .. (why or "not found"),
        advice
      )
    end

    neovide_preedit()

    return
  end

  if status.MACOS and not backends.remote() then
    local sources, why = backends.macos_sources()

    if sources then
      status.available("English on leaving Insert", "osascript, to " .. sources.english)
      status.available("IME and Caps Lock in the statusline", "osascript, now " .. sources.current)
    else
      status.blocked("English on leaving Insert, IME and Caps Lock in the statusline", why)
    end

    neovide_preedit()

    return
  end

  -- The first tool whose input method answers, as the switch picks it.
  local working, silent = nil, {}

  for _, cmd in ipairs(backends.english_commands({ build = false })) do
    if backends.answers(cmd.program) == false then
      silent[#silent + 1] = cmd.program
    elseif not working then
      working = cmd
    end
  end

  if working then
    status.available("English on leaving Insert", vim.fs.basename(working.program))
  elseif #silent > 0 then
    status.blocked(
      "English on leaving Insert",
      table.concat(silent, ", ") .. " installed, but its input method does not answer",
      { "start fcitx5, fcitx or ibus" }
    )
  else
    local advice = status.WINDOWS and "Visual Studio's cl (builds native/windows_ime_helper.c), or im-select.exe"
      or "fcitx5, fcitx or ibus"

    status.blocked("English on leaving Insert", "no IME tool found", { "install " .. advice })
  end

  if status.WINDOWS then
    local ime_helper = require("features.util.windows.ime_helper")
    local path, why = ime_helper.path({ build = false })

    if path then
      status.available("IME and Caps Lock in the statusline", path .. " watch")
    else
      status.blocked("IME and Caps Lock in the statusline", "windows_ime_helper " .. why, {
        "Visual Studio's cl (its MSVC environment) builds native/windows_ime_helper.c in the background at startup",
      })
    end

    if ime_helper.watch_failure() then
      status.blocked("IME and Caps Lock in the statusline", "the watcher stopped: " .. ime_helper.watch_failure())
    end

    -- Everything windows_ime_helper reported this session, shims included (each was shown once as a notification).
    for _, line in ipairs(ime_helper.reports()) do
      vim.health.info("windows_ime_helper reported " .. line)
    end
  elseif status.LINUX then
    local sources = backends.indicators()

    if sources.ibus and backends.answers("ibus") == false then
      status.blocked("IME in the statusline", "ibus does not answer: the indicator stays hidden", { "start ibus" })
    elseif sources.ibus then
      status.available("IME in the statusline", "ibus, through dbus-monitor")
    elseif sources.im and backends.answers(sources.im.cmd[1]) == false then
      status.blocked("IME in the statusline", "fcitx5 does not answer fcitx5-remote: the indicator stays hidden", {
        "start fcitx5, or set XMODIFIERS=@im=ibus in an IBus session (fcitx has no indicator)",
      })
    elseif sources.im then
      status.available("IME in the statusline", table.concat(sources.im.cmd, " "))
    else
      status.blocked("IME in the statusline", "missing fcitx5-remote, or ibus with dbus-monitor")
    end

    if sources.caps then
      status.available("Caps Lock in the statusline", sources.caps)
    else
      status.blocked("Caps Lock in the statusline", "no *capslock* LED node under /sys/class/leds")
    end
  else
    status.unsupported("IME and Caps Lock in the statusline", "they read fcitx5 and a sysfs LED, or macOS tools")
  end

  neovide_preedit()
end

local function key_cheat_sheet()
  local index = vim.fs.joinpath(vim.env.VIMRUNTIME, "doc", "index.txt")

  if vim.uv.fs_stat(index) then
    status.available("Key cheat sheet (<leader>sK, :KeyCheatSheet)", "mappings and " .. index)
  else
    status.blocked("Key cheat sheet (<leader>sK)", index .. " is missing: only mappings are listed")
  end
end

function M.check()
  vim.health.start("Editing")
  editing()
  vim.health.start("Korean input")
  korean_input()
  vim.health.start("Code search")
  require("features.editor.code_search").health()
  vim.health.start("Key cheat sheet")
  key_cheat_sheet()
  vim.health.start("Formatting and linting")
  formatters()
  linters()
end

return M
