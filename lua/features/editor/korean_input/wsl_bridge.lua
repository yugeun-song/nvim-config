-- WSL only: connects WSL Neovim to the host Windows UI's IME/Caps Lock state via
-- `windows_ime_helper.exe wsl-watch-input-state <ui_pid>` without requiring appendWindowsPath=true.
local M = {}

local uv = vim.uv
local WSL = vim.fn.has("wsl") == 1
local HELPER_EXE_NAME = "^windows_ime_helper%-%x+%-%x+%.exe$"
local HELPER_DIR_SUFFIX = "/nvim-config/windows_ime_helper"

local function has_control(text)
  return text:find("[%z\1-\31\127]") ~= nil
end

local function validate_env(ui_pid, helper_dir, helper_exe)
  if type(ui_pid) ~= "string" or not ui_pid:match("^%d+$") then
    return nil, "invalid NVIM_WSL_UI_PID"
  end

  local pid = tonumber(ui_pid)

  if not pid or pid < 1 or pid > 4294967295 then
    return nil, "NVIM_WSL_UI_PID out of range"
  end

  if type(helper_dir) ~= "string" or helper_dir == "" or has_control(helper_dir) or helper_dir:sub(1, 1) ~= "/" then
    return nil, "invalid NVIM_WSL_HOST_HELPER_DIR"
  end

  local clean_dir = helper_dir:gsub("/+$", "")

  if
    clean_dir:find("/../", 1, true)
    or clean_dir:match("/%.%.$")
    or clean_dir:sub(-#HELPER_DIR_SUFFIX) ~= HELPER_DIR_SUFFIX
  then
    return nil, "NVIM_WSL_HOST_HELPER_DIR must point to nvim-config/windows_ime_helper"
  end

  if type(helper_exe) ~= "string" or not helper_exe:match(HELPER_EXE_NAME) then
    return nil, "invalid NVIM_WSL_HOST_HELPER_EXE"
  end

  return {
    ui_pid = ui_pid,
    dir = clean_dir,
    exe = vim.fs.joinpath(clean_dir, helper_exe),
  }, nil
end

function M.resolve()
  if not WSL then
    return nil, "WSL only"
  end

  local cfg, err = validate_env(
    uv.os_getenv("NVIM_WSL_UI_PID"),
    uv.os_getenv("NVIM_WSL_HOST_HELPER_DIR"),
    uv.os_getenv("NVIM_WSL_HOST_HELPER_EXE")
  )

  if not cfg then
    return nil, err
  end

  local dir_st = uv.fs_stat(cfg.dir)

  if not dir_st or dir_st.type ~= "directory" then
    return nil, "host helper directory is missing"
  end

  local real_dir = uv.fs_realpath(cfg.dir)

  if not real_dir or real_dir:gsub("/+$", ""):sub(-#HELPER_DIR_SUFFIX) ~= HELPER_DIR_SUFFIX then
    return nil, "host helper directory resolved outside nvim-config/windows_ime_helper"
  end

  local exe = vim.fs.joinpath(real_dir, vim.fs.basename(cfg.exe))
  local exe_st = uv.fs_lstat(exe)

  if not exe_st or exe_st.type ~= "file" or exe_st.size < 2 then
    return nil, "host windows_ime_helper executable is missing"
  end

  local f = io.open(exe, "rb")
  local magic = f and f:read(2) or nil

  if f then
    f:close()
  end

  if magic ~= "MZ" then
    return nil, "host windows_ime_helper is not a Windows PE executable"
  end

  cfg.dir = real_dir
  cfg.exe = exe

  return cfg, nil
end

local reports = require("features.util.failure_reports").new("wsl_ime_bridge")

M.report = reports.add
M.reports = reports.list

local watcher = require("features.util.windows.input_state_watcher").new({
  command = function()
    local cfg = M.resolve()

    return cfg and { cfg.exe, "wsl-watch-input-state", cfg.ui_pid } or nil
  end,
  report = M.report,
  describe = function(res)
    return "exit " .. tostring(res.code)
  end,
})

M.watch = watcher.watch
M.send = watcher.send
M.watch_failure = watcher.failure

M._validate_env = validate_env

return M
