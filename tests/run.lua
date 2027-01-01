-- Every test this system can run, with one command:
--   nvim -l tests/run.lua [--jobs N] [--containers] [--list] [TEST...]
--
-- Each test is a program of its own that also runs alone (docs/development.md, "Tests"). PASS, FAIL or SKIP is printed
-- as each one ends, a failure with its output; the exit code is 1 when any failed. Tests run side by side as far as
-- cores and free memory allow (--jobs sets the number). The configuration must be installed where Neovim loads it.
--   --containers   also tests/containers/run.sh: nine distributions, large downloads, long
--   --list         the names, and why one would be skipped
-- On Windows the ime-helper test switches the foreground IME to English and raises a window: it runs alone, at the end.
local script = vim.fs.normalize(vim.fn.fnamemodify(arg[0], ":p"))
local repo = vim.fs.dirname(vim.fs.dirname(script))

local IS_WINDOWS = vim.fn.has("win32") == 1
local IS_LINUX = vim.fn.has("linux") == 1
local MINUTE_MS = 60 * 1000
-- What the largest tests take: language servers, or a few containers at once.
local MEMORY_PER_JOB = 1.5 * 1024 ^ 3
local MAX_JOBS = 4
local TAIL_LINES = 40

local function lua_test(path, ...)
  return { vim.v.progpath, "-l", path, ... }
end

local function powershell_test(path)
  return { "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", path }
end

local function startup_command()
  return {
    vim.v.progpath,
    "--headless",
    "-i",
    "NONE",
    "-c",
    "luafile tests/containers/startup_check.lua",
  }
end

local function needs_windows()
  return not IS_WINDOWS and "Windows only" or nil
end

local function needs_podman()
  if not IS_LINUX then
    return "needs a Linux host"
  end

  return vim.fn.executable("podman") == 0 and "needs podman" or nil
end

-- A test: name, command, limit in minutes; skip() gives the reason it cannot run here; is_alone keeps others away.
-- output_decides: the program ends with 0 whatever it found, and its FAIL lines tell.
local tests = {
  { name = "repository", command = lua_test("scripts/check_repository.lua"), minutes = 5 },
  {
    name = "startup",
    command = startup_command(),
    -- No Markdown: Neovim's own ftplugin leaves a silenced E31 in v:errmsg, which this check reads.
    env = { STARTUP_FILES = "init.lua:native/windows_ime_helper.c" },
    minutes = 3,
    output_decides = true,
  },
  {
    name = "concurrent-start",
    command = lua_test("tests/concurrent_start/check.lua"),
    minutes = 5,
    is_alone = true,
  },
  { name = "config-fuzz", command = lua_test("tests/config_fuzz/run.lua"), minutes = 10 },
  { name = "code-navigation", command = lua_test("tests/code_navigation/check.lua"), minutes = 5 },
  { name = "coding-style", command = lua_test("tests/coding_style/check.lua"), minutes = 2 },
  { name = "focus-events", command = lua_test("tests/focus_events/check.lua"), minutes = 2 },
  { name = "msvc-database", command = lua_test("tests/msvc_compile_database/check.lua"), minutes = 20 },
  {
    name = "managed-paths",
    command = IS_WINDOWS and powershell_test("tests/managed_paths/run.ps1") or { "sh", "tests/managed_paths/run.sh" },
    minutes = 10,
  },
  { name = "ime-helper-lua", command = lua_test("tests/windows_ime_helper/bridge.lua"), minutes = 2 },
  { name = "wsl-bridge-lua", command = lua_test("tests/windows_wsl_bridge/lua_check.lua"), minutes = 2 },
  {
    name = "korean-input",
    command = { "sh", "tests/korean_input/run.sh" },
    minutes = 25,
    skip = function()
      return needs_podman() or (vim.uv.os_uname().machine ~= "x86_64" and "needs x86_64" or nil)
    end,
  },
  {
    name = "containers",
    command = { "sh", "tests/containers/run.sh" },
    minutes = 240,
    is_optional = true,
    skip = needs_podman,
  },
  {
    name = "wsl-bridge",
    command = powershell_test("tests/windows_wsl_bridge/run.ps1"),
    minutes = 20,
    is_alone = true,
    skip = needs_windows,
  },
  {
    name = "ime-helper",
    command = powershell_test("tests/windows_ime_helper/run.ps1"),
    minutes = 20,
    is_alone = true,
    skip = needs_windows,
  },
}

local function usage_error(message)
  io.stderr:write(message, "\n")
  vim.cmd.cquit(2)
end

local function default_jobs()
  local by_memory = math.floor(vim.uv.get_available_memory() / MEMORY_PER_JOB)

  return math.max(1, math.min(MAX_JOBS, vim.uv.available_parallelism(), by_memory))
end

local function parse_arguments()
  local options = { jobs = default_jobs(), names = {} }
  local known = {}

  for _, test in ipairs(tests) do
    known[test.name] = true
  end

  local i = 1

  while arg[i] do
    local argument = arg[i]

    if argument == "--jobs" then
      i = i + 1
      options.jobs = tonumber(arg[i])
      if not options.jobs or options.jobs < 1 or options.jobs % 1 ~= 0 then
        usage_error("--jobs takes a whole number from 1")
      end
    elseif argument == "--containers" then
      options.names.containers = true
    elseif argument == "--list" then
      options.is_list = true
    elseif known[argument] then
      options.names[argument] = true
      options.has_names = true
    else
      usage_error(("unknown test or option: %s (tests: %s)"):format(argument, table.concat(vim.tbl_keys(known), " ")))
    end

    i = i + 1
  end

  return options
end

local options = parse_arguments()

local function is_chosen(test)
  if options.has_names or test.is_optional then
    return options.names[test.name] == true
  end

  return true
end

local function skip_reason(test)
  return test.skip and test.skip() or nil
end

if options.is_list then
  for _, test in ipairs(tests) do
    local reason = skip_reason(test) or (test.is_optional and "only with --containers" or nil)

    print(("%-16s %s"):format(test.name, reason and "skip: " .. reason or "runs"))
  end

  return
end

local count = { PASS = 0, FAIL = 0, SKIP = 0 }

local function report(status, name, detail)
  count[status] = count[status] + 1
  io.stdout:write(("%s %-16s %s\n"):format(status, name, detail))
  io.stdout:flush()
end

local function lines_starting(output, word)
  return vim.tbl_filter(function(line)
    return vim.startswith(line, word)
  end, vim.split(output, "\n"))
end

local function print_failure(output)
  local lines = vim.split(vim.trim(output), "\n")
  local tail = vim.list_slice(lines, math.max(1, #lines - TAIL_LINES + 1))

  -- The lines that name a failure may be far above the end.
  for _, line in ipairs(lines_starting(table.concat(lines, "\n", 1, #lines - #tail), "FAIL")) do
    io.stdout:write("    ", line, "\n")
  end

  for _, line in ipairs(tail) do
    io.stdout:write("    ", line, "\n")
  end
end

-- Neovim's state (logs, plugin state) of the tests that load the whole configuration goes here, not to the user's own.
local state = vim.fn.tempname()

vim.fn.mkdir(state, "p")

-- Each test has a cache of its own. Neovim writes a compiled module (vim.loader) in two steps, and another Neovim that
-- reads the file between them gets an empty module.
local caches = vim.fn.tempname()

local function cache_of(test)
  local directory = vim.fs.joinpath(caches, test.name)

  vim.fn.mkdir(directory, "p")

  return directory
end

local running = 0

local function start(test)
  local started = vim.uv.hrtime()

  local function on_exit(result)
    running = running - 1
    local output = ((result.stdout or "") .. (result.stderr or "")):gsub("\r", "")
    local seconds = ("%.0f s"):format((vim.uv.hrtime() - started) / 1e9)
    local has_failed = result.code ~= 0 or result.signal ~= 0

    if test.output_decides then
      has_failed = has_failed or #lines_starting(output, "FAIL") > 0 or #lines_starting(output, "PASS") == 0
    end

    if has_failed then
      local how = result.code == 124 and "timed out" or "exit code " .. result.code

      report("FAIL", test.name, ("%s, %s"):format(how, seconds))
      print_failure(output)

      return
    end

    local skipped = #lines_starting(output, "SKIP")

    report("PASS", test.name, seconds .. (skipped > 0 and (", %d steps skipped"):format(skipped) or ""))
  end

  running = running + 1
  local ok, err = pcall(vim.system, test.command, {
    cwd = repo,
    env = vim.tbl_extend("force", { XDG_STATE_HOME = state, XDG_CACHE_HOME = cache_of(test) }, test.env or {}),
    text = true,
    timeout = test.minutes * MINUTE_MS,
  }, vim.schedule_wrap(on_exit))

  if not ok then
    running = running - 1
    report("FAIL", test.name, "did not start: " .. tostring(err))
  end
end

local function wait_for_room(jobs)
  vim.wait(math.huge, function()
    return running < jobs
  end, 50)
end

local together, alone = {}, {}

for _, test in ipairs(tests) do
  if is_chosen(test) then
    local reason = skip_reason(test)

    if reason then
      report("SKIP", test.name, reason)
    else
      table.insert(test.is_alone and alone or together, test)
    end
  end
end

print(("== %d tests, up to %d at a time"):format(#together + #alone, options.jobs))

for _, test in ipairs(together) do
  wait_for_room(options.jobs)
  start(test)
end

for _, test in ipairs(alone) do
  wait_for_room(1)
  start(test)
end

wait_for_room(1)
vim.fn.delete(state, "rf")
vim.fn.delete(caches, "rf")
print(("== %d passed, %d failed, %d skipped"):format(count.PASS, count.FAIL, count.SKIP))
vim.cmd.cquit((count.FAIL == 0 and count.PASS > 0) and 0 or 1)
