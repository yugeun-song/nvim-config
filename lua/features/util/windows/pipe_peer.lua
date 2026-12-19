-- Windows: whether the server of a named pipe is a process of this user. \\.\pipe\ is one namespace for the whole
-- machine, so another account can create a name first (a Neovim's that has gone, Discord's while Discord is not
-- running); a client that connects then talks to it, and with libuv's default security quality of service the server
-- can act as that client. The pipe is opened here only to be identified (SECURITY_IDENTIFICATION), its server's
-- process id and user compared, and closed; a caller connects for real only to one that passes.
local M = {}

local ffi = require("ffi")

local GENERIC_READ_WRITE = 0xC0000000
local OPEN_EXISTING = 3
local SECURITY_SQOS_PRESENT = 0x00100000
local SECURITY_IDENTIFICATION = 0x00010000
local PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
local TOKEN_QUERY = 0x0008
local TOKEN_USER = 1
local TOKEN_INTEGRITY_LEVEL = 25
local TOKEN_IS_APP_CONTAINER = 29
local CP_UTF8 = 65001
local MAX_IMAGE_PATH = 1024

local declared = false
local advapi32

-- One declaration at a time: another plugin may have declared one of them already.
local function declare()
  if declared then
    return
  end

  declared = true

  for _, declaration in ipairs({
    "void *CreateFileW(const uint16_t *, uint32_t, uint32_t, void *, uint32_t, uint32_t, void *);",
    "int CloseHandle(void *);",
    "int GetNamedPipeServerProcessId(void *, uint32_t *);",
    "void *OpenProcess(uint32_t, int, uint32_t);",
    "void *GetCurrentProcess(void);",
    "int OpenProcessToken(void *, uint32_t, void **);",
    "int GetTokenInformation(void *, int, void *, uint32_t, uint32_t *);",
    "int IsValidSid(void *);",
    "uint32_t GetLengthSid(void *);",
    "uint8_t *GetSidSubAuthorityCount(void *);",
    "uint32_t *GetSidSubAuthority(void *, uint32_t);",
    "int QueryFullProcessImageNameW(void *, uint32_t, uint16_t *, uint32_t *);",
    "int MultiByteToWideChar(uint32_t, uint32_t, const char *, int, uint16_t *, int);",
    "int WideCharToMultiByte(uint32_t, uint32_t, const uint16_t *, int, char *, int, const char *, int *);",
  }) do
    pcall(ffi.cdef, declaration)
  end

  -- A KnownDLL: always System32's.
  advapi32 = ffi.load("advapi32")
end

local function wide(text)
  local n = ffi.C.MultiByteToWideChar(CP_UTF8, 0, text, #text, nil, 0)
  local buffer = ffi.new("uint16_t[?]", n + 1)

  ffi.C.MultiByteToWideChar(CP_UTF8, 0, text, #text, buffer, n)
  buffer[n] = 0

  return buffer
end

local function from_wide(wbuf, wchar_count)
  local n = ffi.C.WideCharToMultiByte(CP_UTF8, 0, wbuf, wchar_count, nil, 0, nil, nil)

  if n <= 0 then
    return nil
  end

  local out = ffi.new("char[?]", n)

  ffi.C.WideCharToMultiByte(CP_UTF8, 0, wbuf, wchar_count, out, n, nil, nil)

  return ffi.string(out, n)
end

-- Token identity (user SID bytes, integrity RID, AppContainer flag) of a process; nil when unreadable.
local function identity_of(process)
  local token = ffi.new("void *[1]")

  if advapi32.OpenProcessToken(process, TOKEN_QUERY, token) == 0 then
    return nil
  end

  local function read_info()
    local size = ffi.new("uint32_t[1]")

    advapi32.GetTokenInformation(token[0], TOKEN_USER, nil, 0, size)
    if size[0] == 0 then
      return nil
    end

    local user_buf = ffi.new("uint8_t[?]", size[0])

    if advapi32.GetTokenInformation(token[0], TOKEN_USER, user_buf, size[0], size) == 0 then
      return nil
    end

    local sid = ffi.cast("void **", user_buf)[0]

    if sid == nil or advapi32.IsValidSid(sid) == 0 then
      return nil
    end

    local user_sid = ffi.string(sid, advapi32.GetLengthSid(sid))
    local app_container = ffi.new("uint32_t[1]")

    size[0] = 4
    if advapi32.GetTokenInformation(token[0], TOKEN_IS_APP_CONTAINER, app_container, 4, size) == 0 then
      return nil
    end

    size[0] = 0
    advapi32.GetTokenInformation(token[0], TOKEN_INTEGRITY_LEVEL, nil, 0, size)
    if size[0] == 0 then
      return nil
    end

    local il_buf = ffi.new("uint8_t[?]", size[0])

    if advapi32.GetTokenInformation(token[0], TOKEN_INTEGRITY_LEVEL, il_buf, size[0], size) == 0 then
      return nil
    end

    local il_sid = ffi.cast("void **", il_buf)[0]

    if il_sid == nil or advapi32.IsValidSid(il_sid) == 0 then
      return nil
    end

    local count_ptr = advapi32.GetSidSubAuthorityCount(il_sid)

    if count_ptr == nil or count_ptr[0] == 0 then
      return nil
    end

    local rid_ptr = advapi32.GetSidSubAuthority(il_sid, count_ptr[0] - 1)

    if rid_ptr == nil then
      return nil
    end

    return {
      sid = user_sid,
      integrity = tonumber(rid_ptr[0]),
      app_container = app_container[0] ~= 0,
    }
  end

  local id = read_info()

  ffi.C.CloseHandle(token[0])

  return id
end

local function is_local_nvim_image(process)
  local len = ffi.new("uint32_t[1]", MAX_IMAGE_PATH)
  local buf = ffi.new("uint16_t[?]", MAX_IMAGE_PATH)

  if ffi.C.QueryFullProcessImageNameW(process, 0, buf, len) == 0 or len[0] == 0 or len[0] >= MAX_IMAGE_PATH then
    return false
  end

  local path = from_wide(buf, tonumber(len[0]) or 0)

  if not path or not path:match("^%a:\\") then
    return false
  end

  return vim.fs.basename((path:gsub("\\", "/"))):lower() == "nvim.exe"
end

local function is_invalid(handle)
  return handle == nil or ffi.cast("intptr_t", handle) == -1
end

-- Whether path's server runs as this user at the same integrity and AppContainer level, and is a local nvim.exe
-- with process id pid when pid is given.
---@param path string \\.\pipe\name or \\?\pipe\name
---@param pid? integer
function M.served_by_me(path, pid)
  -- jit.os, not has(): this may run in a libuv callback.
  if jit.os ~= "Windows" or type(path) ~= "string" then
    return false
  end

  if not path:match("^\\\\[%.%?]\\pipe\\[^%z\\/]+$") then
    return false
  end

  local ok, result = pcall(function()
    declare()

    local pipe = ffi.C.CreateFileW(
      wide(path),
      GENERIC_READ_WRITE,
      0,
      nil,
      OPEN_EXISTING,
      SECURITY_SQOS_PRESENT + SECURITY_IDENTIFICATION,
      nil
    )

    if is_invalid(pipe) then
      return false
    end

    local server = ffi.new("uint32_t[1]")
    local known = ffi.C.GetNamedPipeServerProcessId(pipe, server) ~= 0
    local process

    -- Open the server process while the pipe handle is still open so the PID cannot be recycled meanwhile.
    if known and (not pid or server[0] == pid) then
      process = ffi.C.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, server[0])
    end

    ffi.C.CloseHandle(pipe)

    if not process or is_invalid(process) then
      return false
    end

    local theirs = identity_of(process)
    local image_ok = not pid or is_local_nvim_image(process)

    ffi.C.CloseHandle(process)

    local mine = identity_of(ffi.C.GetCurrentProcess())

    return image_ok
      and theirs ~= nil
      and mine ~= nil
      and theirs.sid == mine.sid
      and theirs.integrity == mine.integrity
      and theirs.app_container == mine.app_container
  end)

  return ok and result == true
end

return M
