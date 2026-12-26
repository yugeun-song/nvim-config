-- Windows only: one of this repository's native programs (native/<name>.c), built in the background into
-- stdpath("data")/nvim-config/<name>, once per version of the source, by Visual Studio's cl (MSVC); nothing is
-- downloaded. A build that warns, links oddly or cannot load its imports is discarded (it must answer `version`
-- exactly), and the program is re-checked before use. native_build.lua holds the compiler's command line; ime_helper.lua
-- and wsl_bridge.lua are the two programs.
local M = {}

local uv = vim.uv
local native_build = require("features.util.windows.native_build")

-- Every caller is behind has("win32") already; this keeps a stray one from ever compiling anything elsewhere.
local WIN = vim.fn.has("win32") == 1

local BUILD_TIMEOUT_MS = 120000
local COMPILER_WAIT_MS = 20000
local SELFTEST_TIMEOUT_MS = 5000
local RECHECK_MS = 2000

-- What a failed self-test's exit status means, for the log.
local LOAD_ERRORS = {
  [0xC0000135] = "a DLL it imports is missing",
  [0xC0000139] = "a function it imports is missing",
  [0xC000007B] = "it is built for another machine",
  [0xC0000005] = "it crashed",
}

-- A failed build is tried again once a day, or at once when something it depends on changed (retry_key).
local RETRY_AFTER_S = 24 * 3600

-- How a run ended, in words.
function M.describe(res)
  local code = type(res) == "table" and tonumber(res.code) or -1

  if code == 124 then
    return "timed out"
  end

  return ("exit %d (0x%08X)%s"):format(code, code % 0x100000000, LOAD_ERRORS[code] and ": " .. LOAD_ERRORS[code] or "")
end

---@class NativeProgramSpec
---@field name string the source's name in native/, without .c
---@field report fun(message: string, level?: integer)
---@field waits_for_compiler? boolean without a cl, ask once more when the MSVC environment has had the time to come
---@field reports_fallback? boolean report a failed build at once, also while an older one runs instead
---@field old_names? string a pattern of what earlier builds were named, removed after a build
---@field on_built? fun(exe: string, compiler: string)

---@param spec NativeProgramSpec
function M.new(spec)
  local NAME = spec.name
  local SRC = vim.fs.joinpath(native_build.REPOSITORY, "native", NAME .. ".c")
  local DIR = vim.fs.normalize(require("features.util.storage").path("data", NAME))
  local EXE_NAME = "^" .. NAME .. "%-%x+%-%x+%.exe$"
  local TEMPORARY_NAME = "^" .. NAME .. "%-%x+%-%x+%.(%d+)%.tmp%.%a+$"
  local COMPILERS = native_build.compilers(SRC)

  local program = {}
  local exe_path, failure
  local checked_at = 0
  local building = false
  local waiting = {}
  local stamped = {}

  -- A build's name: a hash of the source and of how each compiler is run, and the source's size, so a changed flag
  -- builds anew as a changed source does. Hashed again only when the source's time or size moves; nil in a libuv
  -- callback before the first hash.
  local function stamp()
    local st = uv.fs_stat(SRC)

    if not st or st.type ~= "file" then
      return nil
    end

    if stamped.sec == st.mtime.sec and stamped.nsec == st.mtime.nsec and stamped.size == st.size then
      return stamped.value
    end

    if vim.in_fast_event() then
      return stamped.value
    end

    local f = io.open(SRC, "rb")
    local text = f and f:read("*a")

    if f then
      f:close()
    end

    if not text then
      return nil
    end

    local how = {}

    for _, c in ipairs(COMPILERS) do
      how[#how + 1] = table.concat(c.args("OUT", c.name), " ")
    end

    local value = ("%s-%x"):format(vim.fn.sha256(text .. "\0" .. table.concat(how, "\n")):sub(1, 16), #text)

    stamped = { sec = st.mtime.sec, nsec = st.mtime.nsec, size = st.size, value = value }

    return value
  end

  -- What could make a failed build pass now: the compilers there are, and the headers and libraries they read. Not
  -- PATH: Mason puts its bin in front of it once it loads, so a failure recorded after that never matched the next start.
  local function retry_key()
    local parts = {}

    for _, c in ipairs(COMPILERS) do
      parts[#parts + 1] = c.locate() or ""
    end

    for _, name in ipairs({ "INCLUDE", "LIB", "VCToolsInstallDir" }) do
      parts[#parts + 1] = uv.os_getenv(name) or ""
    end

    return vim.fn.sha256(table.concat(parts, "\n")):sub(1, 16)
  end

  local function exe_for(s)
    return vim.fs.joinpath(DIR, NAME .. "-" .. s .. ".exe")
  end

  local function log_for(s)
    return vim.fs.joinpath(DIR, NAME .. "-" .. s .. ".log")
  end

  -- Ours: a non-empty regular file (never a symlink) named as a build, in DIR itself.
  local function valid_exe(path)
    if type(path) ~= "string" or vim.fs.dirname(vim.fs.normalize(path)):lower() ~= DIR:lower() then
      return false
    end

    local st = uv.fs_lstat(path)

    return st ~= nil and st.type == "file" and st.size > 0 and vim.fs.basename(path):match(EXE_NAME) ~= nil
  end

  -- The newest build in DIR but except: what ran before a newer source failed to build (prune() removes older
  -- builds only after one succeeds).
  local function newest_build(except)
    local best, best_time

    for name in vim.fs.dir(DIR) do
      local path = vim.fs.joinpath(DIR, name)

      if path ~= except and valid_exe(path) then
        local st = uv.fs_stat(path)

        if st and (not best_time or st.mtime.sec > best_time) then
          best, best_time = path, st.mtime.sec
        end
      end
    end

    return best
  end

  local function finish(exe, why)
    exe_path, failure, building = exe or false, why, false
    checked_at = uv.now()

    if not exe and why then
      spec.report(NAME .. ": " .. why, vim.log.levels.ERROR)
    end

    local callbacks = waiting

    waiting = {}
    for _, fn in ipairs(callbacks) do
      pcall(fn, exe, why)
    end
  end

  -- Builds of an older source, unless a running program still holds one open, and what a build left when its Neovim quit
  -- while the compiler ran: a temporary .exe or cl object whose process is gone.
  local function prune(keep)
    for name in vim.fs.dir(DIR) do
      local path = vim.fs.joinpath(DIR, name)
      local owner = tonumber(name:match(TEMPORARY_NAME))
      local is_old_name = spec.old_names ~= nil and name:match(spec.old_names) ~= nil

      if (name:match(EXE_NAME) and path ~= keep) or name == NAME .. ".obj" or is_old_name then
        os.remove(path)
      elseif owner and owner ~= vim.fn.getpid() and native_build.is_process_dead(owner) then
        os.remove(path)
      end
    end
  end

  local function compile(s, is_second_try)
    local found = {}

    for _, c in ipairs(COMPILERS) do
      local compiler_path = c.locate()

      if compiler_path then
        found[#found + 1] = { compiler = c, path = compiler_path }
      end
    end

    if #found == 0 then
      -- cl comes with the MSVC environment, which a first start, or one after a Visual Studio update, captures in
      -- the background a few seconds in: asked once more when it has had the time.
      if spec.waits_for_compiler and not is_second_try and (uv.os_getenv("VCToolsInstallDir") or "") == "" then
        return vim.defer_fn(function()
          compile(s, true)
        end, COMPILER_WAIT_MS)
      end

      return finish(nil, "no Visual Studio cl (its MSVC environment); the features that need it are off")
    end

    vim.fn.mkdir(DIR, "p")

    local exe, log = exe_for(s), log_for(s)
    local tmp = ("%s.%d.tmp.exe"):format(exe:sub(1, -5), vim.fn.getpid())
    local object = tmp:sub(1, -5) .. ".obj"
    local transcript = {}

    local function try(i)
      local c = found[i] and found[i].compiler

      if not c then
        os.remove(tmp)
        -- The first line: what to compare with later, and when.
        pcall(vim.fn.writefile, vim.list_extend({ ("retry %s %d"):format(retry_key(), os.time()) }, transcript), log)

        local why = "no compiler built it; " .. log .. " has their output"
        local older = newest_build(exe)

        if older and spec.reports_fallback then
          spec.report(NAME .. ": " .. why .. "; the previous build runs meanwhile", vim.log.levels.ERROR)
        end

        return finish(older, why)
      end

      local cmd = c.args(tmp, found[i].path)

      local function failed(why, res)
        vim.list_extend(transcript, { "$ " .. table.concat(cmd, " "), why })
        vim.list_extend(transcript, vim.split(((res and res.stdout) or "") .. ((res and res.stderr) or ""), "\n"))
        os.remove(tmp)
        os.remove(object)

        return try(i + 1)
      end

      local options = { cwd = DIR, text = true, timeout = BUILD_TIMEOUT_MS, env = native_build.build_env() }

      local ok = pcall(vim.system, cmd, options, function(res)
        vim.schedule(function()
          os.remove(object)

          if res.code ~= 0 or not uv.fs_lstat(tmp) then
            return failed("build failed: " .. M.describe(res), res)
          end

          -- The program must load and answer exactly: an import that fails, a wrong machine or a wrong compiler
          -- shows here, not later in front of the user.
          local want = ("%s %s x64\n"):format(NAME, c.version)
          local started = pcall(
            vim.system,
            { tmp, "version" },
            { cwd = DIR, text = true, timeout = SELFTEST_TIMEOUT_MS },
            function(t)
              vim.schedule(function()
                if t.code ~= 0 or t.stdout ~= want then
                  return failed(("self-test failed: %s, answered %q"):format(M.describe(t), t.stdout or ""), t)
                end

                -- Another Neovim may have built the same version meanwhile; either copy is the same program.
                if not uv.fs_rename(tmp, exe) then
                  os.remove(tmp)
                end

                if not valid_exe(exe) then
                  return finish(nil, "could not write " .. exe)
                end

                prune(exe)
                if spec.on_built then
                  pcall(spec.on_built, exe, c.name)
                end

                finish(exe)
              end)
            end
          )

          if not started then
            failed("self-test could not start", nil)
          end
        end)
      end)

      if not ok then
        failed("could not start " .. c.name, nil)
      end
    end

    try(1)
  end

  -- The program, or nil and why not. A missing build starts in the background unless opts.build is false, and on_ready
  -- runs once it ends. A build deleted while Neovim runs is noticed within RECHECK_MS and built again.
  ---@param opts? { build?: boolean }
  function program.path(opts)
    if not WIN then
      return nil, "Windows only"
    end

    if exe_path then
      if uv.now() - checked_at < RECHECK_MS then
        return exe_path
      end

      checked_at = uv.now()
      if valid_exe(exe_path) then
        return exe_path
      end

      exe_path = nil
    end

    if exe_path == false and not building then
      return nil, failure
    end

    if building then
      return nil, "building"
    end

    local s = stamp()

    if not s then
      if vim.in_fast_event() then
        return nil, "not looked for yet"
      end

      exe_path, failure = false, "native/" .. NAME .. ".c is missing"

      return nil, failure
    end

    local exe = exe_for(s)

    if valid_exe(exe) then
      exe_path, checked_at = exe, uv.now()

      return exe
    end

    local log = log_for(s)

    if uv.fs_stat(log) then
      if vim.in_fast_event() then
        return nil, "not looked for yet"
      end

      local f = io.open(log, "rb")
      local first = f and f:read("*l") or ""

      if f then
        f:close()
      end

      local key, when = first:match("^retry (%x+) (%d+)$")

      -- Something the build depends on changed, or a day passed: it is tried again below.
      if key ~= retry_key() or os.time() - (tonumber(when) or 0) > RETRY_AFTER_S then
        os.remove(log)
      else
        local older = newest_build(exe)

        failure = "the build of the current source failed; " .. log .. " has the compiler output"
        if spec.reports_fallback then
          spec.report(
            NAME .. ": " .. failure .. (older and "; the previous build runs meanwhile" or ""),
            vim.log.levels.ERROR
          )
        end

        if older then
          exe_path, checked_at = older, uv.now()

          return older
        end

        exe_path = false

        return nil, failure
      end
    end

    if opts and opts.build == false then
      return nil, "not built yet"
    end

    building = true
    vim.schedule(function()
      compile(s)
    end)

    return nil, "building"
  end

  -- Whether a build runs, or waits for its compiler: on_ready hears how it ends.
  function program.is_building()
    return building
  end

  -- fn(exe) now when the program is there, else fn(exe) or fn(nil, why) once the background build ends.
  function program.on_ready(fn)
    local exe, why = program.path()

    if exe then
      fn(exe)
    elseif building then
      waiting[#waiting + 1] = fn
    else
      fn(nil, why)
    end
  end

  -- The same, waiting for the build.
  function program.ensure_sync()
    local exe, why = program.path()

    if exe then
      return exe
    end

    if not building then
      return nil, why
    end

    vim.wait(BUILD_TIMEOUT_MS + SELFTEST_TIMEOUT_MS + 2000, function()
      return not building
    end, 50)

    return program.path({ build = false })
  end

  program._valid_exe = valid_exe

  return program
end

return M
