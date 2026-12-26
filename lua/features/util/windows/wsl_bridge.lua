-- Windows only: native/windows_wsl_bridge.c, built on demand (native_program.lua). Nothing runs at startup or on
-- Linux/macOS.
local reports = require("features.util.failure_reports").new("windows_wsl_bridge", { now = true })

local M = require("features.util.windows.native_program").new({
  name = "windows_wsl_bridge",
  report = reports.add,
})

M.reports = reports.list

return M
