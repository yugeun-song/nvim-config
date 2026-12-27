-- WSL only: connects WSL Neovim to the Windows host's IME and Caps Lock state via
-- `windows_ime_helper.exe wsl-watch-input-state (<ui_pid> | self)`, both when launched from host Windows (:Wsl) and
-- when started directly inside a WSL terminal, without requiring appendWindowsPath=true.
local M = {}

local json_file = require("features.util.json_file")
local storage = require("features.util.storage")
local uv = vim.uv
local WSL = vim.fn.has("wsl") == 1
local HELPER_EXE_NAME = "^windows_ime_helper%-%x+%-%x+%.exe$"
local HELPER_DIR_SUFFIX = "/nvim-config/windows_ime_helper"
local CMD_QUERY = "(set LOCALAPPDATA) 2>nul & (set XDG_DATA_HOME) 2>nul & (set NVIM_APPNAME) 2>nul & ver >nul"
local PROBE_TIMEOUT_MS = 5000
local CONTAINER_CGROUP_PATTERNS = { "libpod%-", "/docker/", "docker%-", "containerd", "kubepods", "/lxc/" }

function M._is_container(opts)
  opts = opts or {}

  local env_val = opts.env_container

  if env_val == nil then
    env_val = uv.os_getenv("container") or ""
  end

  if type(env_val) == "string" and env_val ~= "" then
    return true
  end

  for _, path in ipairs(opts.marker_files or { "/.containerenv", "/.dockerenv" }) do
    if uv.fs_stat(path) ~= nil then
      return true
    end
  end

  local cgroup_text = opts.cgroup_text

  if cgroup_text == nil then
    local f = io.open(opts.cgroup_file or "/proc/1/cgroup", "rb")

    cgroup_text = f and f:read("*a") or ""
    if f then
      f:close()
    end
  end

  for _, pat in ipairs(CONTAINER_CGROUP_PATTERNS) do
    if cgroup_text:find(pat) ~= nil then
      return true
    end
  end

  return false
end

local container_cached = nil

-- Linux containers running on a WSL2 host share the WSL2 kernel (so has("wsl") is 1), but have no Windows desktop IME.
function M.in_container()
  if container_cached == nil then
    container_cached = M._is_container()
  end

  return container_cached
end

local function has_control(text)
  return text:find("[%z\1-\31\127]") ~= nil
end

local function has_pe_magic(path)
  local f = io.open(path, "rb")
  local magic = f and f:read(2) or nil

  if f then
    f:close()
  end

  return magic == "MZ"
end

local function unescape_mount_field(field)
  return (
    field:gsub("\\(%d%d%d)", function(oct)
      local n = tonumber(oct, 8)

      return n and n < 256 and string.char(n) or ("\\" .. oct)
    end)
  )
end

-- Local Windows drives mounted into WSL (/proc/mounts drvfs / 9p), keyed by lowercase drive letter ("c" -> "/mnt/c").
-- Network shares (\\server\share) have no single drive-letter path and are skipped.
function M._parse_drvfs_mounts(text)
  local mounts = {}

  if type(text) ~= "string" or text == "" then
    return mounts
  end

  for line in vim.gsplit(text, "\r?\n", { trimempty = true }) do
    local spec, mnt, fstype, opts = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")

    if spec and mnt and fstype and opts then
      local is_drvfs = fstype == "drvfs"
        or (fstype == "9p" and (opts:find("aname=drvfs", 1, true) ~= nil or opts:find("drvfs", 1, true) ~= nil))

      if is_drvfs then
        local raw_src = unescape_mount_field(opts:match("[;,]path=([^;,]+)") or opts:match("^path=([^;,]+)") or spec)
        local letter = raw_src:match("^([A-Za-z]):[\\/]*$")
        local target = unescape_mount_field(mnt)

        if letter and target:sub(1, 1) == "/" and not has_control(target) then
          local clean = target == "/" and "/" or target:gsub("/+$", "")

          mounts[letter:lower()] = clean
        end
      end
    end
  end

  return mounts
end

local function read_drvfs_mounts()
  local f = io.open("/proc/mounts", "rb")
  local text = f and f:read("*a") or ""

  if f then
    f:close()
  end

  return M._parse_drvfs_mounts(text)
end

-- Converts a local Windows drive path (X:\...) into its mounted WSL path using mounts from _parse_drvfs_mounts.
function M._windows_to_wsl_path(win_path, mounts)
  if type(win_path) ~= "string" or type(mounts) ~= "table" or has_control(win_path) then
    return nil
  end

  local letter, rest = win_path:match("^([A-Za-z]):[\\/](.*)$")

  if not letter or rest:find(":", 1, true) then
    return nil
  end

  local mount = mounts[letter:lower()]

  if type(mount) ~= "string" or mount == "" then
    return nil
  end

  local rel = rest:gsub("\\", "/"):gsub("//+", "/"):gsub("/+$", "")

  if
    rel == ".."
    or rel == "."
    or rel:find("^%.%./")
    or rel:find("^%./")
    or rel:find("/../", 1, true)
    or rel:find("/./", 1, true)
    or rel:match("/%.%.$")
    or rel:match("/%.$")
  then
    return nil
  end

  if rel == "" then
    return mount
  end

  return (mount == "/" and "" or mount) .. "/" .. rel
end

local function encode_utf8(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
  else
    return string.char(
      0xF0 + math.floor(cp / 262144),
      0x80 + (math.floor(cp / 4096) % 64),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  end
end

local function decode_utf16le(bytes)
  local out = {}
  local len = #bytes
  local i = 1

  if bytes:sub(1, 2) == "\255\254" then
    i = 3
  end

  while i <= len - 1 do
    local b1, b2 = bytes:byte(i, i + 1)
    local u = b1 + b2 * 256

    i = i + 2
    if u >= 0xD800 and u <= 0xDBFF then
      if i <= len - 1 then
        local c1, c2 = bytes:byte(i, i + 1)
        local u2 = c1 + c2 * 256

        if u2 >= 0xDC00 and u2 <= 0xDFFF then
          i = i + 2
          out[#out + 1] = encode_utf8(0x10000 + (u - 0xD800) * 1024 + (u2 - 0xDC00))
        else
          out[#out + 1] = "\239\191\189"
        end
      else
        out[#out + 1] = "\239\191\189"
      end
    elseif u >= 0xDC00 and u <= 0xDFFF then
      out[#out + 1] = "\239\191\189"
    elseif u ~= 0 then
      out[#out + 1] = encode_utf8(u)
    end
  end

  return table.concat(out)
end

-- Parses `cmd.exe /u /d /c set ...` UTF-16LE output into lowercase variable keys without codepage dependence.
function M._parse_cmd_set_utf16le(bytes)
  local vars = {}

  if type(bytes) ~= "string" or bytes == "" then
    return vars
  end

  local text = (bytes:sub(1, 2) == "\255\254" or bytes:find("\0", 1, true)) and decode_utf16le(bytes) or bytes

  for line in vim.gsplit(text, "\r?\n", { trimempty = true }) do
    local key, val = line:match("^([^=]+)=(.*)$")

    if val then
      val = val:gsub("\r$", "")
    end

    if key and val and val ~= "" and not has_control(val) then
      vars[vim.trim(key):lower()] = val
    end
  end

  return vars
end

function M._candidate_helper_dirs(vars, mounts)
  if type(vars) ~= "table" or type(mounts) ~= "table" then
    return {}
  end

  local base_win = vars.xdg_data_home or vars.localappdata
  local base_wsl = base_win and M._windows_to_wsl_path(base_win, mounts) or nil

  if not base_wsl then
    return {}
  end

  local app = vars.nvim_appname

  if type(app) ~= "string" or app == "" or app:find("[/\\:]") or app:find("%.%.", 1, true) or has_control(app) then
    app = "nvim"
  end

  local dirs = { vim.fs.joinpath(base_wsl, app .. "-data", "nvim-config", "windows_ime_helper") }

  if app ~= "nvim" then
    dirs[#dirs + 1] = vim.fs.joinpath(base_wsl, "nvim-data", "nvim-config", "windows_ime_helper")
  end

  return dirs
end

local interop_cached = nil

function M.interop_enabled()
  if not WSL or M.in_container() then
    return false
  end

  if interop_cached ~= nil then
    return interop_cached
  end

  for _, proc_file in ipairs({
    "/proc/sys/fs/binfmt_misc/WSLInterop",
    "/proc/sys/fs/binfmt_misc/WSLInterop-late",
  }) do
    local f = io.open(proc_file, "rb")
    local first = f and f:read("*l") or nil

    if f then
      f:close()
    end

    if first == "enabled" then
      interop_cached = true

      return true
    end
  end

  local sock = uv.os_getenv("WSL_INTEROP")
  local st = sock and sock ~= "" and uv.fs_stat(sock) or nil

  interop_cached = st ~= nil and st.type == "socket"

  return interop_cached
end

function M.can_discover()
  return WSL
    and not M.in_container()
    and (uv.os_getenv("NVIM_WSL_UI_PID") or "") == ""
    and M.interop_enabled()
    and next(read_drvfs_mounts()) ~= nil
end

local function is_under_drvfs(path, mounts)
  for _, mount in pairs(mounts) do
    if mount == "/" or path == mount or vim.startswith(path, mount .. "/") then
      return true
    end
  end

  return false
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
    target = ui_pid,
    dir = clean_dir,
    exe = vim.fs.joinpath(clean_dir, helper_exe),
  },
    nil
end

local function validate_helper_file(exe)
  local st = uv.fs_lstat(exe)

  if not st or st.type ~= "file" or st.size < 2 then
    return nil, "host windows_ime_helper executable is missing"
  end

  if not has_pe_magic(exe) then
    return nil, "host windows_ime_helper is not a Windows PE executable"
  end

  return st, nil
end

local function resolve_in_dir(dir, expected_exe, mounts)
  if type(dir) ~= "string" or dir == "" or has_control(dir) or dir:sub(1, 1) ~= "/" then
    return nil, nil, "invalid host helper directory"
  end

  local clean_dir = dir:gsub("/+$", "")

  if
    clean_dir:find("/../", 1, true)
    or clean_dir:match("/%.%.$")
    or clean_dir:sub(-#HELPER_DIR_SUFFIX) ~= HELPER_DIR_SUFFIX
  then
    return nil, nil, "host helper directory must end with nvim-config/windows_ime_helper"
  end

  local dir_st = uv.fs_stat(clean_dir)

  if not dir_st or dir_st.type ~= "directory" then
    return nil, nil, "host helper directory is missing"
  end

  local real_dir = uv.fs_realpath(clean_dir)

  if not real_dir or real_dir:gsub("/+$", ""):sub(-#HELPER_DIR_SUFFIX) ~= HELPER_DIR_SUFFIX then
    return nil, nil, "host helper directory resolved outside nvim-config/windows_ime_helper"
  end

  if mounts and not is_under_drvfs(real_dir, mounts) then
    return nil, nil, "host helper directory is not on a mounted Windows drive"
  end

  if expected_exe then
    local exe = vim.fs.joinpath(real_dir, vim.fs.basename(expected_exe))
    local ok_st, err = validate_helper_file(exe)

    if not ok_st then
      return nil, nil, err
    end

    return real_dir, exe, nil
  end

  local best_exe, best_sec, best_nsec = nil, -1, -1

  for name, kind in vim.fs.dir(real_dir) do
    if kind == "file" and name:match(HELPER_EXE_NAME) then
      local candidate = vim.fs.joinpath(real_dir, name)
      local st = validate_helper_file(candidate)

      if st then
        local sec = st.mtime and st.mtime.sec or 0
        local nsec = st.mtime and st.mtime.nsec or 0

        if
          sec > best_sec or (sec == best_sec and (nsec > best_nsec or (nsec == best_nsec and candidate > best_exe)))
        then
          best_exe, best_sec, best_nsec = candidate, sec, nsec
        end
      end
    end
  end

  if not best_exe then
    return nil, nil, "windows_ime_helper is not built on the Windows host yet"
  end

  return real_dir, best_exe, nil
end

local function valid_cmd_exe(path, mounts)
  local st = uv.fs_lstat(path)

  if not st or st.type ~= "file" or st.size < 2 then
    return false
  end

  local real = uv.fs_realpath(path)
  local norm_real = real and (real:gsub("\\", "/")) or nil

  if not norm_real or not is_under_drvfs(norm_real, mounts) then
    return false
  end

  return has_pe_magic(real)
end

local function find_cmd_under_sysroot(root_wsl, mounts)
  if type(root_wsl) ~= "string" or root_wsl == "" then
    return nil
  end

  local direct = vim.fs.joinpath(root_wsl, "System32", "cmd.exe")

  if valid_cmd_exe(direct, mounts) then
    return direct
  end

  local root_st = uv.fs_stat(root_wsl)

  if not root_st or root_st.type ~= "directory" then
    return nil
  end

  for sys_name, sys_kind in vim.fs.dir(root_wsl) do
    if sys_kind == "directory" and sys_name:lower() == "system32" then
      local sys_dir = vim.fs.joinpath(root_wsl, sys_name)

      for exe_name, exe_kind in vim.fs.dir(sys_dir) do
        if exe_kind == "file" and exe_name:lower() == "cmd.exe" then
          local cand = vim.fs.joinpath(sys_dir, exe_name)

          if valid_cmd_exe(cand, mounts) then
            return cand
          end
        end
      end
    end
  end

  return nil
end

-- Locates Windows' System32\cmd.exe dynamically across mounted drives without assuming C:\Windows.
function M._find_windows_cmd(mounts, env)
  if type(mounts) ~= "table" or next(mounts) == nil then
    return nil
  end

  local lookup_env = env
    or {
      SystemRoot = uv.os_getenv("SystemRoot"),
      SYSTEMROOT = uv.os_getenv("SYSTEMROOT"),
      windir = uv.os_getenv("windir"),
      WINDIR = uv.os_getenv("WINDIR"),
    }

  for _, key in ipairs({ "SystemRoot", "SYSTEMROOT", "windir", "WINDIR" }) do
    local raw = lookup_env[key]
    local root_wsl = type(raw) == "string" and M._windows_to_wsl_path(raw, mounts) or nil
    local hit = find_cmd_under_sysroot(root_wsl, mounts)

    if hit then
      return hit
    end
  end

  local letters = vim.tbl_keys(mounts)

  table.sort(letters, function(a, b)
    if a == "c" or b == "c" then
      return a == "c"
    end

    return a < b
  end)

  for _, letter in ipairs(letters) do
    local mount = mounts[letter]
    local base = mount == "/" and "" or mount
    local default_hit = find_cmd_under_sysroot(base .. "/Windows", mounts)

    if default_hit then
      return default_hit
    end

    local mnt_st = uv.fs_stat(mount)

    if mnt_st and mnt_st.type == "directory" then
      for entry, kind in vim.fs.dir(mount) do
        if kind == "directory" and entry:sub(1, 1) ~= "." and entry ~= "Windows" then
          local hit = find_cmd_under_sysroot(base .. "/" .. entry, mounts)

          if hit then
            return hit
          end
        end
      end
    end
  end

  return nil
end

local CACHE_FILE = WSL and storage.path("cache", "wsl_host_ime_helper.json") or nil
local discovered_dir = nil
local probe_error = nil
local probing = false
local probed = false
local waiting = {}

local function read_cached_dir()
  if discovered_dir then
    return discovered_dir
  end

  if not CACHE_FILE then
    return nil
  end

  local cached = json_file.read(CACHE_FILE)

  return type(cached) == "table" and type(cached.dir) == "string" and cached.dir or nil
end

local function store_cached_dir(dir)
  discovered_dir = dir
  if CACHE_FILE then
    json_file.write(CACHE_FILE, { dir = dir })
  end
end

local function resolve_from_cmd_output(res, mounts)
  if not res or res.code ~= 0 then
    return nil, nil, "cmd.exe query failed with exit " .. tostring(res and res.code or -1)
  end

  local vars = M._parse_cmd_set_utf16le(res.stdout or "")
  local candidates = M._candidate_helper_dirs(vars, mounts)

  if #candidates == 0 then
    return nil, nil, "could not resolve Windows LOCALAPPDATA on a mounted drive"
  end

  local last_err = nil

  for _, candidate in ipairs(candidates) do
    local real_dir, exe, err = resolve_in_dir(candidate, nil, mounts)

    if real_dir and exe then
      store_cached_dir(real_dir)

      return real_dir, exe, nil
    end

    last_err = err
  end

  return nil, nil, last_err or "windows_ime_helper is not built on the Windows host yet"
end

---@param opts? { probe?: boolean }
function M.resolve(opts)
  if not WSL then
    return nil, "WSL only"
  end

  if M.in_container() then
    return nil, "running inside a Linux container"
  end

  local raw_ui_pid = uv.os_getenv("NVIM_WSL_UI_PID")

  if raw_ui_pid and raw_ui_pid ~= "" then
    local cfg, err =
      validate_env(raw_ui_pid, uv.os_getenv("NVIM_WSL_HOST_HELPER_DIR"), uv.os_getenv("NVIM_WSL_HOST_HELPER_EXE"))

    if not cfg then
      return nil, err
    end

    local real_dir, exe, dir_err = resolve_in_dir(cfg.dir, vim.fs.basename(cfg.exe), nil)

    if not real_dir or not exe then
      return nil, dir_err
    end

    cfg.dir = real_dir
    cfg.exe = exe

    return cfg, nil
  end

  if not M.interop_enabled() then
    return nil, "WSL Windows interop is disabled"
  end

  local mounts = read_drvfs_mounts()

  if next(mounts) == nil then
    return nil, "no mounted Windows drive (drvfs) in /proc/mounts"
  end

  local cached_dir = read_cached_dir()

  if cached_dir then
    local real_dir, exe = resolve_in_dir(cached_dir, nil, mounts)

    if real_dir and exe then
      discovered_dir = real_dir

      return { target = "self", dir = real_dir, exe = exe }, nil
    end

    discovered_dir = nil
  end

  if opts and opts.probe == false then
    return nil, probe_error or "host windows_ime_helper not located yet"
  end

  local cmd_exe = M._find_windows_cmd(mounts)

  if not cmd_exe then
    probe_error = "Windows System32\\cmd.exe was not found on mounted drives"

    return nil, probe_error
  end

  local ok, res = pcall(function()
    return vim.system({ cmd_exe, "/u", "/d", "/c", CMD_QUERY }, { text = false, timeout = PROBE_TIMEOUT_MS }):wait()
  end)

  probed = true
  if not ok then
    probe_error = "could not query Windows LOCALAPPDATA: " .. tostring(res)

    return nil, probe_error
  end

  local real_dir, exe, err = resolve_from_cmd_output(res, mounts)

  if not real_dir or not exe then
    probe_error = err

    return nil, err
  end

  probe_error = nil

  return { target = "self", dir = real_dir, exe = exe }, nil
end

function M.on_ready(fn)
  local cfg = M.resolve({ probe = false })

  if cfg then
    fn(cfg.exe)

    return
  end

  if not M.can_discover() or probed then
    return
  end

  waiting[#waiting + 1] = fn
  if probing then
    return
  end

  local mounts = read_drvfs_mounts()
  local cmd_exe = next(mounts) ~= nil and M._find_windows_cmd(mounts) or nil

  if not cmd_exe then
    probed = true
    probe_error = next(mounts) == nil and "no mounted Windows drive (drvfs) in /proc/mounts"
      or "Windows System32\\cmd.exe was not found on mounted drives"

    waiting = {}

    return
  end

  probing = true
  local ok = pcall(vim.system, { cmd_exe, "/u", "/d", "/c", CMD_QUERY }, {
    text = false,
    timeout = PROBE_TIMEOUT_MS,
  }, function(res)
    vim.schedule(function()
      probing = false
      probed = true

      local real_dir, exe, err = resolve_from_cmd_output(res, mounts)
      local callbacks = waiting

      waiting = {}
      if not real_dir or not exe then
        probe_error = err

        return
      end

      probe_error = nil
      for _, cb in ipairs(callbacks) do
        pcall(cb, exe)
      end
    end)
  end)

  if not ok then
    probing = false
    probed = true
    probe_error = "could not start Windows cmd.exe via WSL interop"
    waiting = {}
  end
end

local reports = require("features.util.failure_reports").new("wsl_ime_bridge")

M.report = reports.add
M.reports = reports.list

local watcher = require("features.util.windows.input_state_watcher").new({
  command = function()
    local cfg = M.resolve({ probe = false })

    return cfg and { cfg.exe, "wsl-watch-input-state", cfg.target } or nil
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
