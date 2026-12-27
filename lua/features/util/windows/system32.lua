-- Windows' own programs by their full path: neither PATH nor the current directory can put another powershell.exe,
-- cmd.exe or wsl.exe in their place.
local M = {}

local DEFAULT = "C:\\Windows\\System32"
local MAX_PATH = 260
local CP_UTF8 = 65001
local MAX_UTF8_BYTES = 3

local DECLARATIONS = {
  "uint32_t GetSystemDirectoryW(uint16_t *, uint32_t);",
  "int WideCharToMultiByte(uint32_t, uint32_t, const uint16_t *, int, char *, int, const char *, int *);",
}

local function named_by_windows()
  local ffi = require("ffi")

  for _, declaration in ipairs(DECLARATIONS) do
    pcall(ffi.cdef, declaration)
  end

  local wide = ffi.new("uint16_t[?]", MAX_PATH)
  local length = ffi.C.GetSystemDirectoryW(wide, MAX_PATH)

  if length == 0 or length >= MAX_PATH then
    return nil
  end

  local size = length * MAX_UTF8_BYTES
  local bytes = ffi.new("char[?]", size)
  local written = ffi.C.WideCharToMultiByte(CP_UTF8, 0, wide, length, bytes, size, nil, nil)

  return written > 0 and ffi.string(bytes, written) or nil
end

-- %SystemRoot% / %windir% / %SystemDrive%\Windows count only on a local drive: a share could serve any program.
local function named_by_environment()
  for _, var in ipairs({ "SystemRoot", "windir" }) do
    local root = vim.uv.os_getenv(var)

    if root and root:find("^%a:[/\\]") and not root:find(":", 3, true) then
      local candidate = vim.fs.joinpath(root, "System32")
      local st = vim.uv.fs_stat(candidate)

      if not st or st.type == "directory" then
        return candidate
      end
    end
  end

  local drive = vim.uv.os_getenv("SystemDrive")

  if drive and drive:match("^%a:$") then
    local candidate = vim.fs.joinpath(drive .. "\\", "Windows", "System32")
    local st = vim.uv.fs_stat(candidate)

    if st and st.type == "directory" then
      return candidate
    end
  end
end

local directory

---@param ... string a program's path below System32
---@return string
function M.path(...)
  if not directory then
    local ok, named = pcall(named_by_windows)

    directory = ok and named or named_by_environment() or DEFAULT
  end

  return vim.fs.joinpath(directory, ...)
end

---@return string
function M.powershell()
  return M.path("WindowsPowerShell", "v1.0", "powershell.exe")
end

return M
