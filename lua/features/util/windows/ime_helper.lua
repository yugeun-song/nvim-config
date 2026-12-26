-- Windows only: native/windows_ime_helper.c, the native helper behind the IME switch, the 한/EN and CAPS indicators, the
-- window raise and the tool shims. native_program.lua builds it and input_state_watcher.lua reads the indicators from it.
-- It runs only as Neovim's child and ends with it (native/windows_ime_helper.c).
local M = {}

local failure_reports = require("features.util.failure_reports")
local native_program = require("features.util.windows.native_program")

local NAME = "windows_ime_helper"

local reports = failure_reports.new(NAME)

M.report = reports.add
M.reports = reports.list

local function announce(compiler)
  failure_reports.notify_after_start(
    ("Built the Windows helper with %s: the IME switch and the 한/EN and CAPS indicators are on."):format(compiler),
    vim.log.levels.INFO,
    NAME
  )
end

local program = native_program.new({
  name = NAME,
  report = M.report,
  waits_for_compiler = true,
  reports_fallback = true,
  -- What the helper's builds were named before it was windows_ime_helper.
  old_names = "^winctl[%-.]",
  on_built = function(exe, compiler)
    pcall(function()
      require("features.util.tool_paths").refresh_shims(exe)
    end)

    announce(compiler)
  end,
})

M.path = program.path
M.is_building = program.is_building

-- fn(exe) now when the helper is there, else after the background build succeeds.
function M.on_ready(fn)
  program.on_ready(function(exe)
    if exe then
      fn(exe)
    end
  end)
end

-- A run that did not end in 0, with what it said on stderr.
function M.report_exit(what, res)
  local said = type(res) == "table" and type(res.stderr) == "string" and vim.trim(res.stderr):match("[^\r\n]+") or nil

  M.report(("%s %s: %s%s"):format(NAME, tostring(what), native_program.describe(res), said and (": " .. said) or ""))
end

local watcher = require("features.util.windows.input_state_watcher").new({
  command = function()
    local exe = M.path()

    return exe and { exe, "watch-input-state", tostring(vim.fn.getpid()) } or nil
  end,
  report = M.report,
  describe = native_program.describe,
})

M.watch = watcher.watch
M.send = watcher.send
M.watch_failure = watcher.failure

M._valid_exe = program._valid_exe

return M
