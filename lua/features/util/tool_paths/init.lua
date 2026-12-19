-- Programs registered by path, for tools that are not on PATH (<leader>uX, :ToolPath).
-- stdpath("state")/nvim-config/registered_programs.json maps each name to its program;
-- stdpath("data")/nvim-config/registered_program_shims holds one shim per name and is the only directory this adds to
-- PATH, at its end, so a program's neighbours stay out of reach and anything already on PATH wins. A shim is a symbolic
-- link; on Windows, a copy of the Windows IME helper that runs the program NAME.shim names. With nothing registered
-- this costs one stat and leaves PATH alone.
local M = {}

local uv = vim.uv
local WIN = vim.fn.has("win32") == 1
local STATE = require("features.util.storage").path("state", "registered_programs.json")
local SHIMS = require("features.util.storage").path("data", "registered_program_shims")

-- Programs this config runs by name, listed first in the picker.
M.KNOWN = {
  { "cscope", "C/C++ and assembler navigation" },
  { "ctags", "the tags file behind <C-]>" },
  { "gdb", "C, C++ and assembly debugger" },
  { "lldb-dap", "LLDB debug adapter" },
  { "spf", "Open Folder (superfile, before yazi)" },
  { "yazi", "Open Folder" },
  { "rg", "grep in the picker" },
  { "fd", "files in the picker" },
  { "tree-sitter", "parser builds" },
  { "ruff", "Python lint and format" },
}

local function key(path)
  local p = vim.fs.normalize(path, { expand_env = false })

  return WIN and p:lower() or p
end

-- name -> program, {} when none; nil and why when unreadable (nothing writes over it then).
function M.read()
  local _, _, absent = uv.fs_stat(STATE)

  if absent == "ENOENT" then
    return {}
  end

  local ok, tools = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(STATE), "\n"))
  end)

  local valid = ok and type(tools) == "table"

  for name, target in pairs(valid and tools or {}) do
    valid = valid and type(name) == "string" and type(target) == "string"
  end

  if not valid then
    local why = ok and "not names and paths" or tostring(tools)

    return nil, ("%s cannot be read (%s); fix or remove it"):format(STATE, why)
  end

  return tools
end

local function write(tools)
  if next(tools) == nil then
    os.remove(STATE)

    return true
  end

  vim.fn.mkdir(vim.fs.dirname(STATE), "p")

  return pcall(vim.fn.writefile, { vim.json.encode(tools) }, STATE)
end

local function shim_of(name)
  return vim.fs.joinpath(SHIMS, WIN and name .. ".exe" or name)
end

local function add_to_path()
  local path = vim.env.PATH or ""
  local path_variable = require("features.util.path_variable")
  local want = key(SHIMS)

  for _, dir in ipairs(path_variable.directories(path)) do
    if key(dir) == want then
      return
    end
  end

  vim.env.PATH = path_variable.append(path, WIN and SHIMS:gsub("/", "\\") or SHIMS)
end

-- Windows reserves these device names in every directory, with or without an extension.
local WINDOWS_DEVICES = {
  con = true,
  prn = true,
  aux = true,
  nul = true,
}

-- A registered name: also a file name in the shims directory, so nothing that leaves it (no separator, no "..").
local function is_valid_name(name)
  if type(name) ~= "string" or name:match("^[%w][%w._+-]*$") == nil then
    return false
  end

  if WIN then
    local stem = name:match("^([^.]+)"):lower()

    if WINDOWS_DEVICES[stem] or stem:match("^com[1-9]$") or stem:match("^lpt[1-9]$") then
      return false
    end
  end

  return true
end

local function invalidate_lookup_cache()
  if WIN then
    pcall(function()
      require("features.util.windows.executable_lookup_cache").invalidate()
    end)
  end
end

local function copy_atomic(src, dst)
  local tmp = ("%s.%d.tmp"):format(dst, uv.os_getpid())
  local ok, err = uv.fs_copyfile(src, tmp)

  if not ok then
    os.remove(tmp)

    return nil, err
  end

  local renamed, rerr = uv.fs_rename(tmp, dst)

  if not renamed then
    os.remove(tmp)

    return nil, rerr
  end

  return true
end

-- A .shim's text, written only when it changes and then whole: written over in place, it could be read empty by a
-- shim starting meanwhile (in another Neovim, say).
local function write_shim_text(path, target)
  local f = io.open(path, "rb")
  local old = f and f:read("*a")

  if f then
    f:close()
  end

  if old == target then
    return true
  end

  local tmp = ("%s.%d.tmp"):format(path, uv.os_getpid())

  if pcall(vim.fn.writefile, { target }, tmp, "b") and uv.fs_rename(tmp, path) then
    return true
  end

  os.remove(tmp)

  return false
end

-- The .shim goes first: a launcher copy without one would run as the helper itself.
local function make_shim(name, target, launcher)
  vim.fn.mkdir(SHIMS, "p")
  local shim = shim_of(name)

  if not WIN then
    os.remove(shim)

    return uv.fs_symlink(target, shim)
  end

  if not write_shim_text(vim.fs.joinpath(SHIMS, name .. ".shim"), target) then
    return nil, "could not write " .. name .. ".shim"
  end

  launcher = launcher or require("features.util.windows.ime_helper").path()
  if not launcher then
    return nil, "the shim launcher (windows_ime_helper) is not built yet; it is created once the helper is"
  end

  -- A copy keeps the launcher's time: one of the same size and time is that launcher already.
  local have, want = uv.fs_stat(shim), uv.fs_stat(launcher)

  if have and want and have.size == want.size and have.mtime.sec == want.mtime.sec then
    return true
  end

  -- A running shim cannot be replaced; it is the same launcher and reads the new .shim on its next start.
  local ok, err = copy_atomic(launcher, shim)

  if not ok and not uv.fs_stat(shim) then
    return nil, err
  end

  return true
end

local check

-- Windows: a new windows_ime_helper build becomes every shim's launcher.
function M.refresh_shims(launcher)
  for name, target in pairs(M.read() or {}) do
    if check(name, target) then
      make_shim(name, target, launcher)
    end
  end

  invalidate_lookup_cache()
end

-- Windows, at startup: what an unregistration could not remove while it ran, and launchers no registration names.
-- A launcher older than the helper's current build (it was running when the helper was rebuilt) is copied again.
local function tidy_shims(tools)
  local launcher = require("features.util.windows.ime_helper").path({ build = false })
  local current = launcher and uv.fs_stat(launcher)
  local wanted = {}

  for name in pairs(tools) do
    wanted[name:lower()] = true
  end

  for file in vim.fs.dir(SHIMS) do
    local path = vim.fs.joinpath(SHIMS, file)
    local exe_name = file:match("^(.+)%.[eE][xX][eE]$")
    local shim_name = file:match("^(.+)%.[sS][hH][iI][mM]$")

    if file:match("%.removed$") or file:match("%.%d+%.tmp$") then
      os.remove(path)
    elseif exe_name and not wanted[exe_name:lower()] then
      os.remove(path)
    elseif shim_name and not wanted[shim_name:lower()] then
      local peer_exe = vim.fs.joinpath(SHIMS, shim_name .. ".exe")

      if not uv.fs_lstat(peer_exe) then
        os.remove(path)
      end
    elseif exe_name and launcher and current then
      local st = uv.fs_stat(path)

      if st and (st.size ~= current.size or st.mtime.sec < current.mtime.sec) then
        copy_atomic(launcher, path)
      end
    end
  end
end

-- On Windows also what the shim refuses (native/windows_ime_helper.c), so nothing usable here exits 127 there.
check = function(name, target)
  if not is_valid_name(name) then
    return nil, "a name is letters, digits and . _ + -"
  end

  if vim.fn.isabsolutepath(target) == 0 then
    return nil, target .. " is not an absolute path"
  end

  -- Before any stat: an unanswering share would hold the editor.
  if WIN and not target:match("^%a:[/\\]") then
    return nil, target .. ": drive-relative, rooted, device and network paths are refused"
  elseif WIN and target:find(":", 3, true) then
    return nil, target .. ": alternate data streams are refused"
  elseif WIN and vim.fs.dirname(target):find(";", 1, true) then
    return nil, target .. ": the program's directory holds a ';', which would split it on PATH"
  end

  local st = uv.fs_stat(target)

  if not st or st.type ~= "file" or vim.fn.executable(target) ~= 1 then
    return nil, target .. " is not an executable file"
  end

  -- CreateProcess hands a .cmd or .bat to cmd.exe, which would parse the forwarded arguments again.
  if WIN and not target:lower():match("%.exe$") and not target:lower():match("%.com$") then
    return nil, "on Windows a registered program is an .exe or .com"
  end

  if WIN then
    -- Network drives and links into shares resolve to \\server\share.
    local real = uv.fs_realpath(target)

    if real and not real:match("^%a:[/\\]") then
      return nil, target .. ": only programs on a local disk run"
    elseif uv.fs_stat(target:sub(1, -5) .. ".shim") then
      -- Scoop's shims\rg.exe beside rg.shim, say.
      return nil, target .. ": the program is another shim"
    end
  end

  -- A shim, or windows_ime_helper itself, as the program would start shims in a loop.
  for _, dir in ipairs({ SHIMS, require("features.util.storage").path("data", "windows_ime_helper") }) do
    if key(target):sub(1, #key(dir) + 1) == key(dir) .. "/" then
      return nil, target .. " is a shim or windows_ime_helper itself, not a program"
    end
  end

  return true
end

---@return boolean? ok, string? err
function M.register(name, target)
  name = WIN and name:gsub("%.[eE][xX][eE]$", "") or name
  if type(target) == "string" and target ~= "" then
    -- Expand a leading ~ without vim.fn.expand(), which runs `command` on Linux/macOS and expands $NAME.
    target = vim.fs.normalize(vim.fs.abspath(vim.fs.normalize(target, { expand_env = false })), { expand_env = false })
  end

  local ok, err = check(name, target)

  if not ok then
    return nil, err
  end

  local tools, unreadable = M.read()

  if not tools then
    return nil, unreadable
  end

  tools[name] = target
  if not write(tools) then
    return nil, "could not write " .. STATE
  end

  ok, err = make_shim(name, target)
  add_to_path()
  invalidate_lookup_cache()
  if WIN then
    M.watch_log()
  end

  return ok, err
end

function M.unregister(name)
  local tools, unreadable = M.read()

  if not tools then
    return nil, unreadable
  elseif not tools[name] then
    return nil, name .. " is not registered"
  end

  tools[name] = nil
  write(tools)

  local shim = shim_of(name)
  local exe_gone = os.remove(shim) or not uv.fs_lstat(shim)

  if not exe_gone and WIN then
    exe_gone = uv.fs_rename(shim, ("%s.%d.removed"):format(shim, os.time())) ~= nil
  end

  -- Only remove .shim once the .exe is gone or renamed: a stray .exe without .shim would run as windows_ime_helper.
  if WIN and exe_gone then
    os.remove(vim.fs.joinpath(SHIMS, name .. ".shim"))
  end

  invalidate_lookup_cache()

  return true
end

-- At startup: PATH gains the shims, and shims a wiped data directory lost are made again.
function M.setup()
  if not uv.fs_stat(STATE) then
    return
  end

  local tools, unreadable = M.read()

  if not tools then
    vim.schedule(function()
      vim.notify(unreadable .. "; no registered program is on PATH", vim.log.levels.ERROR, { title = "Tool paths" })
    end)

    return
  elseif next(tools) == nil then
    return
  end

  -- Removed by hand, or by a cleaner: made again, the .shim beside it too.
  for name, target in pairs(tools) do
    if
      check(name, target)
      and (not uv.fs_lstat(shim_of(name)) or (WIN and not uv.fs_stat(vim.fs.joinpath(SHIMS, name .. ".shim"))))
    then
      make_shim(name, target)
    end
  end

  if WIN then
    tidy_shims(tools)
  end

  add_to_path()
  invalidate_lookup_cache()

  if WIN then
    M.watch_log()
  end
end

local log_watcher

-- Windows: a shim writes its failures to windows_ime_helper_shims.log beside it (native/windows_ime_helper.c), since it
-- runs for other programs whose stderr Neovim may never see; each new line is shown here. The system reports the
-- directory's changes, so this costs nothing while nothing fails.
function M.watch_log()
  if log_watcher or not WIN then
    return
  end

  local log = vim.fs.joinpath(SHIMS, "windows_ime_helper_shims.log")
  local st = uv.fs_stat(log)
  local offset = st and st.size or 0
  local handle = uv.new_fs_event()

  if not handle then
    return
  end

  local is_started = handle:start(SHIMS, {}, function(err, filename)
    if err or (filename and filename:lower() ~= "windows_ime_helper_shims.log") then
      return
    end

    vim.schedule(function()
      local now = uv.fs_stat(log)

      -- Started over past its size limit, or removed: read from its start.
      if not now or now.size < offset then
        offset = 0
      end

      if not now or now.size == offset then
        return
      end

      local fd = uv.fs_open(log, "r", 0)
      local data = fd and uv.fs_read(fd, math.min(now.size - offset, 65536), offset)

      if fd then
        uv.fs_close(fd)
      end

      offset = now.size
      -- The report has its own time; the log's would repeat it.
      for line in (data or ""):gmatch("[^\r\n]+") do
        require("features.util.windows.ime_helper").report(
          "windows_ime_helper shim " .. line:gsub("^%d+%-%d+%-%d+ %d+:%d+:%d+ ", "")
        )
      end
    end)
  end)

  if is_started then
    log_watcher = handle
  else
    handle:close()
  end
end

local function describe(name, tools)
  local found = vim.fn.exepath(name)
  local registered = tools[name]

  if registered then
    local shadow = found ~= "" and not vim.startswith(key(found), key(SHIMS)) and found

    return registered
      .. (shadow and ("  (PATH has " .. vim.fs.normalize(shadow, { expand_env = false }) .. " first)") or "")
  end

  return found ~= "" and ("PATH: " .. vim.fs.normalize(found, { expand_env = false })) or "not found"
end

local function report(ok, err, done)
  if ok then
    vim.notify(done, vim.log.levels.INFO, { title = "Tool paths" })
  else
    vim.notify(err or "failed", vim.log.levels.ERROR, { title = "Tool paths" })
  end
end

-- Windows: what the last discovery (lua/features/util/tool_paths/windows_discovery.lua) found for name, off
-- this Neovim's PATH.
local function discovered(name)
  local data = WIN and require("features.util.tool_paths.windows_discovery").read()
  local hits = data and type(data.found) == "table" and data.found[name] or {}
  local registered = (M.read() or {})[name]
  local current = vim.fn.exepath(name)

  -- Only what neither the registration nor PATH already gives; PATH may have caught up since the discovery.
  return vim.tbl_filter(function(hit)
    local k = key(hit.path)

    return not (registered and k == key(registered)) and not (current ~= "" and k == key(current))
  end, hits)
end

local function prompt_path(name, tools)
  vim.ui.input({
    prompt = ("Path to %s (empty unregisters): "):format(name),
    default = tools[name] or "",
    completion = "file",
  }, function(input)
    if input == nil then
      return
    end

    input = vim.trim(input)
    if input == "" then
      if tools[name] then
        report(M.unregister(name), nil, name .. " unregistered")
      end

      return
    end

    local ok, err = M.register(name, input)

    report(ok, err, ("%s -> %s"):format(name, (M.read() or {})[name] or input))
  end)
end

function M.prompt(name)
  local tools = M.read() or {}
  local hits = discovered(name)

  if #hits == 0 then
    return prompt_path(name, tools)
  end

  local choices = vim.list_extend({}, hits)

  choices[#choices + 1] = { label = "Enter a path..." }
  if tools[name] then
    choices[#choices + 1] = { label = "Unregister", unregister = true }
  end

  vim.ui.select(choices, {
    prompt = "Register " .. name,
    format_item = function(c)
      return c.path and ("%s  [%s]"):format(c.path, c.via) or c.label
    end,
  }, function(c)
    if not c then
      return
    elseif c.path then
      local ok, err = M.register(name, c.path)

      report(ok, err, ("%s -> %s"):format(name, c.path))
    elseif c.unregister then
      report(M.unregister(name), nil, name .. " unregistered")
    else
      prompt_path(name, tools)
    end
  end)
end

-- Windows: read what the system records (lua/features/util/tool_paths/windows_discovery.lua), then show the
-- picker again with it.
function M.discover()
  vim.notify("Reading the registry, installed programs and package managers...", vim.log.levels.INFO, {
    title = "Tool paths",
  })

  require("features.util.tool_paths.windows_discovery").run(M.names(), function(result, err)
    if not result then
      return vim.notify(err, vim.log.levels.ERROR, { title = "Tool paths" })
    end

    M.pick()
  end)
end

function M.pick()
  local tools, unreadable = M.read()
  local items, seen = {}, {}

  if not tools then
    vim.notify(unreadable, vim.log.levels.ERROR, { title = "Tool paths" })
    tools = {}
  end

  local function add(name, why)
    if not seen[name] then
      seen[name] = true
      items[#items + 1] = { name = name, why = why, where = describe(name, tools) }
    end
  end

  for _, known in ipairs(M.KNOWN) do
    add(known[1], known[2])
  end

  for name in pairs(tools) do
    add(name, "registered")
  end

  items[#items + 1] = { why = "Register another program..." }

  if WIN then
    local data = require("features.util.tool_paths.windows_discovery").read()
    local missing = data and type(data.missing_path) == "table" and data.missing_path or {}

    for _, item in ipairs(items) do
      local n = item.name and #discovered(item.name) or 0

      if n > 0 then
        item.where = item.where .. ("  (found %d more)"):format(n)
      end
    end

    if #missing > 0 then
      items[#items + 1] = {
        why = ("Add %d PATH directories Windows has and this Neovim lacks (this session)"):format(#missing),
        missing = missing,
      }
    end

    items[#items + 1] = {
      why = "Discover on this system (registry PATH, installed programs, App Paths, Visual Studio, package managers)",
      discover = true,
    }

    local msvc = require("features.lang.c.msvc_toolchain.developer_environment").read() or {}
    local vs = msvc.vs and ("%s %s"):format(msvc.vs.name or "Visual Studio", msvc.vs.version or "") or nil

    items[#items + 1] = {
      why = msvc.off and ("MSVC environment: off%s - turn on"):format(vs and (" (" .. vs .. ")") or "")
        or vs and ("MSVC environment: %s (cl, link, INCLUDE/LIB) - turn off"):format(vs)
        or "MSVC environment: none recorded - look for Visual Studio again",
      msvc = msvc.off or not vs,
    }
  end

  vim.ui.select(items, {
    prompt = "Tool paths",
    format_item = function(item)
      return item.name and ("%-12s %s  [%s]"):format(item.name, item.where, item.why) or item.why
    end,
  }, function(item)
    if not item then
      return
    end

    if item.name then
      return M.prompt(item.name)
    elseif item.discover then
      return M.discover()
    elseif item.msvc ~= nil then
      return require("features.lang.c.msvc_toolchain.developer_environment").set_enabled(item.msvc, function(data, err)
        local msg = not data and err
          or data.off and "MSVC environment off from the next start"
          or ("%s %s: cl, link and INCLUDE/LIB set; servers started earlier pick them up after a restart"):format(
            data.vs.name,
            data.vs.version
          )

        vim.notify(msg, data and vim.log.levels.INFO or vim.log.levels.ERROR, { title = "MSVC" })
      end)
    elseif item.missing then
      require("features.util.tool_paths.windows_discovery").add_missing_path(item.missing)

      return vim.notify(table.concat(item.missing, "\n"), vim.log.levels.INFO, { title = "Added to PATH" })
    end

    vim.ui.input({ prompt = "Program name: " }, function(name)
      if name and vim.trim(name) ~= "" then
        M.prompt(vim.trim(name))
      end
    end)
  end)
end

function M.names()
  local names = vim.tbl_map(function(k)
    return k[1]
  end, M.KNOWN)

  for name in pairs(M.read() or {}) do
    if not vim.list_contains(names, name) then
      names[#names + 1] = name
    end
  end

  return names
end

M.STATE, M.SHIMS, M.check = STATE, SHIMS, check

return M
