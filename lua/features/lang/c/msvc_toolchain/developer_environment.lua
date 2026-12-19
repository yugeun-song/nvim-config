-- Windows only: Visual Studio's C and C++ toolchain in every Neovim, as a Linux system offers its compiler, libc and
-- kernel headers. vswhere finds the newest instance with the MSVC tools; its VsDevCmd runs once, in the background, and
-- what it changes is kept in stdpath("state")/nvim-config/msvc_developer_environment.json: INCLUDE, LIB, LIBPATH, the
-- VCTools and Windows SDK variables, and the directories it adds to PATH. Each start then sets those (none already set
-- is overwritten) and appends the directories, so a program already on PATH still wins; clangd reads INCLUDE for MSVC's
-- and the SDK's headers, and :terminal and :make get cl, link, nmake and msbuild. A start inside a Developer Prompt
-- changes nothing. Applying costs one file read and a few stats; after a Visual Studio or Windows SDK update, when the
-- record's toolset is gone or a version was installed or removed beside the ones it chose, it is captured again in
-- the background.
local M = {}

local uv = vim.uv
local FILE = require("features.util.storage").path("state", "msvc_developer_environment.json")
local RECHECK_NONE = 24 * 3600
-- Records of format 1 diffed VsDevCmd's environment against Neovim's own and so also kept NVIM, the server address
-- Neovim gives what it starts: every Neovim then took a gone instance's pipe and looked nested.
local FORMAT = 2
-- The line between the environment before VsDevCmd and the one after, in the capture's output.
local MARK = "::nvim-config-vsdevcmd::"

-- Strict allowlist of MSVC and Windows SDK variables that VsDevCmd sets: prevents a tampered state file from
-- injecting unrelated execution variables (RIPGREP_CONFIG_PATH, NODE_OPTIONS, PYTHONPATH, GIT_SSH_COMMAND, CL, ...).
local ALLOWED_EXACT = {
  commandprompttype = true,
  devenvdir = true,
  extensionsdkdir = true,
  external_include = true,
  fsharpinstalldir = true,
  htmlhelpdir = true,
  include = true,
  lib = true,
  libpath = true,
  netfxsdkdir = true,
  platform = true,
  preferredtoolarchitecture = true,
  ucrtversion = true,
  universalcrtsdkdir = true,
  vcpkg_root = true,
  visualstudioversion = true,
  use_x64_llvm = true,
  llvmx64 = true,
  llvmarm64 = true,
}

local ALLOWED_PREFIXES = {
  "vc",
  "vs",
  "windows",
  "framework",
  "ucrt",
  "universalcrt",
}

local PATH_LIST_VARS = {
  include = true,
  lib = true,
  libpath = true,
  external_include = true,
  windowslibrarypath = true,
  windowslibpath = true,
}

local SINGLE_DIR_VARS = {
  vctoolsinstalldir = true,
  vsinstalldir = true,
  vcinstalldir = true,
  devenvdir = true,
  windowssdkdir = true,
  universalcrtsdkdir = true,
}

local function is_local_drive_path(path)
  return type(path) == "string"
    and path:match("^%a:[/\\]") ~= nil
    and not path:find(":", 3, true)
    and not path:find("[%z\1-\31\127]")
end

local function allowed_var(name)
  if type(name) ~= "string" or name == "" then
    return false
  end

  local lower = name:lower()

  if ALLOWED_EXACT[lower] then
    return true
  end

  for _, prefix in ipairs(ALLOWED_PREFIXES) do
    if vim.startswith(lower, prefix) then
      return true
    end
  end

  return false
end

local function sanitize_var_value(name, value)
  if type(value) ~= "string" or value:find("[%z\1-\31\127]") then
    return nil
  end

  local lower = name:lower()

  if SINGLE_DIR_VARS[lower] then
    return is_local_drive_path(value) and value or nil
  end

  if PATH_LIST_VARS[lower] then
    local kept = {}

    for entry in vim.gsplit(value, ";", { plain = true, trimempty = true }) do
      if is_local_drive_path(entry) then
        kept[#kept + 1] = entry
      end
    end

    return #kept > 0 and table.concat(kept, ";") or nil
  end

  return value
end

local capturing = false

local function read()
  local f = io.open(FILE, "rb")

  if not f then
    return nil
  end

  local text = f:read("*a")

  f:close()

  local ok, data = pcall(vim.json.decode, text)

  return ok and type(data) == "table" and data or nil
end

local function write(data)
  local tmp = ("%s.%d.tmp"):format(FILE, vim.fn.getpid())

  vim.fn.mkdir(vim.fs.dirname(FILE), "p")
  if pcall(vim.fn.writefile, { vim.json.encode(data) }, tmp) then
    if not uv.fs_rename(tmp, FILE) then
      os.remove(tmp)
    end
  end
end

M.read = read

-- Cheap enough for every start: case, separators and a trailing separator only.
local function key(dir)
  return (dir:lower():gsub("\\", "/"):gsub("/+$", ""))
end

-- Where VsDevCmd chose its versions: the directory above the toolset, and the one above the Windows SDK version in
-- INCLUDE. A toolset or SDK that comes or goes changes their time.
local function version_listings(env)
  local listings, seen = {}, {}

  local function add(dir)
    local st = uv.fs_stat(dir)

    if st and not seen[key(dir)] then
      seen[key(dir)] = true
      listings[#listings + 1] = { path = dir, mtime = st.mtime.sec }
    end
  end

  if type(env.VCToolsInstallDir) == "string" then
    add(vim.fs.dirname((vim.fs.normalize(env.VCToolsInstallDir):gsub("/+$", ""))))
  end

  local sdk = type(env.WindowsSDKVersion) == "string" and env.WindowsSDKVersion:gsub("[\\/]+$", ""):lower() or ""

  for dir in vim.gsplit(sdk ~= "" and env.INCLUDE or "", ";", { plain = true, trimempty = true }) do
    local normalized = vim.fs.normalize(dir)
    local at = normalized:lower():find("/" .. sdk .. "/", 1, true)

    if at then
      add(normalized:sub(1, at - 1))

      break
    end
  end

  return listings
end

-- The record still describes this machine: its toolset is there, and nothing was installed or removed beside the
-- toolset and the SDK it chose. One from before the listings were kept is captured again, once.
local function valid(data)
  if data.format ~= FORMAT then
    return false
  end

  local dir = type(data.vars) == "table" and data.vars.VCToolsInstallDir or nil

  if type(dir) ~= "string" or not is_local_drive_path(dir) or not uv.fs_stat(dir) or type(data.listings) ~= "table" then
    return false
  end

  for _, listing in ipairs(data.listings) do
    local st = type(listing) == "table" and type(listing.path) == "string" and uv.fs_stat(listing.path)

    if not st or st.mtime.sec ~= listing.mtime then
      return false
    end
  end

  return true
end

-- libuv's environment calls, not vim.env: no Vimscript round trip for forty variables at every start.
local function apply(data)
  for name, value in pairs(data.vars or {}) do
    if allowed_var(name) and (uv.os_getenv(name) or "") == "" then
      local clean = sanitize_var_value(name, value)

      if clean then
        uv.os_setenv(name, clean)
      end
    end
  end

  local path = uv.os_getenv("PATH") or ""
  local have = {}

  for dir in vim.gsplit(path, ";", { plain = true, trimempty = true }) do
    have[key(dir)] = true
  end

  for _, dir in ipairs(data.path or {}) do
    if is_local_drive_path(dir) and not have[key(dir)] then
      have[key(dir)] = true
      path = require("features.util.path_variable").append(path, dir)
    end
  end

  uv.os_setenv("PATH", path)
end

local function vswhere()
  local dir = vim.env["ProgramFiles(x86)"]

  if not is_local_drive_path(dir) then
    return nil
  end

  return vim.fs.joinpath(dir, "Microsoft Visual Studio", "Installer", "vswhere.exe")
end

local function system_cmd_exe()
  local root = vim.env.SystemRoot

  if is_local_drive_path(root) then
    return vim.fs.joinpath(root, "System32", "cmd.exe")
  end

  return "C:\\Windows\\System32\\cmd.exe"
end

local function arch()
  local machine = (uv.os_uname().machine or ""):lower()

  return (machine:find("arm") or machine:find("aarch")) and "arm64" or "x64"
end

-- Parses `set` output into { NAME = value }, names folded to their spelling in Neovim's own environment.
local function parse_set(text)
  local vars = {}

  for line in vim.gsplit(text, "\r?\n", { trimempty = true }) do
    local name, value = line:match("^([^=]+)=(.*)$")

    if name then
      vars[name] = value
    end
  end

  return vars
end

---@param cb? fun(data: table?, err: string?)
function M.capture(cb)
  cb = cb or function() end
  if vim.fn.has("win32") == 0 or capturing then
    return cb(nil, capturing and "already capturing" or "Windows only")
  end

  local where = vswhere()

  if not where or not uv.fs_stat(where) then
    write({ none = true, when = os.time() })

    return cb(nil, "no Visual Studio Installer (vswhere.exe)")
  end

  capturing = true

  local function done(data, err)
    capturing = false
    cb(data, err)
  end

  vim.system({
    where,
    "-latest",
    "-products",
    "*",
    "-requires",
    "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
    "-format",
    "json",
    "-utf8",
  }, { text = true }, function(res)
    local ok, list = pcall(vim.json.decode, res.stdout or "")
    local vs = ok and type(list) == "table" and list[1]

    if not vs or not vs.installationPath then
      vim.schedule(function()
        write({ none = true, when = os.time() })
        done(nil, "no Visual Studio with the MSVC tools")
      end)

      return
    end

    local devcmd = vim.fs.joinpath(vs.installationPath, "Common7", "Tools", "VsDevCmd.bat")
    local a = arch()

    if not is_local_drive_path(devcmd) or devcmd:find('["\r\n]') then
      vim.schedule(function()
        done(nil, "Visual Studio installation path is invalid")
      end)

      return
    end

    -- The rest touches Vimscript functions, which a process callback may not call directly.
    vim.schedule(function()
      local script = vim.fn.tempname() .. ".cmd"

      -- cmd.exe reads its script's path as a command line: & or % in it (a user name, TEMP) would run something else.
      if require("features.util.windows.cmd_arguments").unsafe(script) then
        return done(nil, ("the temporary directory %s holds a character cmd.exe reads as a command"):format(script))
      end

      -- The environment before and after VsDevCmd, in the same cmd.exe: what VsDevCmd changed, and only that. % is
      -- doubled, or cmd.exe would expand it in the path.
      vim.fn.writefile({
        "@chcp 65001 >nul",
        "@set",
        "@echo " .. MARK,
        ('@call "%s" -arch=%s -host_arch=%s -no_logo >nul 2>&1'):format(
          devcmd:gsub("/", "\\"):gsub("%%", "%%%%"),
          a,
          a
        ),
        "@set",
      }, script)

      vim.system({ system_cmd_exe(), "/d", "/c", script }, { text = true }, function(dev)
        vim.schedule(function()
          os.remove(script)

          local out = dev.stdout or ""
          local at = out:find(MARK, 1, true)
          local after = parse_set(at and out:sub(at + #MARK) or "")

          if dev.code ~= 0 or not at or not is_local_drive_path(after.VCToolsInstallDir) then
            return done(nil, "VsDevCmd did not set up the MSVC tools")
          end

          local before, seen = parse_set(out:sub(1, at - 1)), {}

          for name, value in pairs(before) do
            seen[name:lower()] = value
          end

          local vars, path = {}, {}

          for name, value in pairs(after) do
            local lower = name:lower()

            if allowed_var(name) and seen[lower] ~= value then
              local clean = sanitize_var_value(name, value)

              if clean then
                vars[name] = clean
              end
            end
          end

          local have = {}

          for dir in vim.gsplit(seen.path or "", ";", { plain = true, trimempty = true }) do
            have[key(dir)] = true
          end

          for name, value in pairs(after) do
            if name:lower() == "path" then
              for dir in vim.gsplit(value, ";", { plain = true, trimempty = true }) do
                if is_local_drive_path(dir) and not have[key(dir)] then
                  have[key(dir)] = true
                  path[#path + 1] = dir
                end
              end
            end
          end

          local data = {
            format = FORMAT,
            vs = { name = vs.displayName, version = vs.installationVersion, path = vs.installationPath },
            vars = vars,
            path = path,
            listings = version_listings(after),
            when = os.time(),
          }

          write(data)
          apply(data)
          done(data)
        end)
      end)
    end)
  end)
end

-- At startup (init.lua): apply the record, or capture one in the background after the UI is up.
function M.setup()
  if (uv.os_getenv("VCToolsInstallDir") or "") ~= "" then
    return
  end

  local data = read()

  if data and data.off then
    return
  end

  if data and data.vars and valid(data) then
    return apply(data)
  end

  if data and data.none and os.time() - (data.when or 0) < RECHECK_NONE then
    return
  end

  vim.defer_fn(function()
    M.capture(function(captured)
      if captured then
        vim.notify(
          ("%s %s: cl, link and INCLUDE/LIB are set; clangd and other servers started before this pick them up after a restart."):format(
            captured.vs.name or "Visual Studio",
            captured.vs.version or ""
          ),
          vim.log.levels.INFO,
          { title = "MSVC" }
        )
      end
    end)
  end, 3000)
end

-- <leader>uX: off keeps it off across starts; on captures again now.
function M.set_enabled(on, cb)
  if on then
    os.remove(FILE)

    return M.capture(cb)
  end

  local data = read() or {}

  data.off = true
  write(data)
  cb(data)
end

return M
