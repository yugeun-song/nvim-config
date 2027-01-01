-- Several Neovims that start at the same moment on an empty cache and state must all load the whole configuration:
--   nvim -l tests/concurrent_start/check.lua
-- They make the same directories and write the same cache files (the top of init.lua).
local script = vim.fs.normalize(vim.fn.fnamemodify(arg[0], ":p"))
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(script)))

local ROUNDS = 2
local STARTS = 4
local TIMEOUT_MS = 2 * 60 * 1000
local STARTUP_CHECK = "luafile tests/containers/startup_check.lua"

local root = vim.fn.tempname()
local failures = 0

local function start(directory)
  return vim.system({ vim.v.progpath, "--headless", "-i", "NONE", "-c", STARTUP_CHECK }, {
    cwd = repo,
    env = {
      XDG_CACHE_HOME = vim.fs.joinpath(directory, "cache"),
      XDG_STATE_HOME = vim.fs.joinpath(directory, "state"),
      STARTUP_FILES = "init.lua",
    },
    text = true,
    timeout = TIMEOUT_MS,
  })
end

-- The first FAIL line, or why there is no result; nil when the start went well.
local function problem_of(result)
  local output = (result.stdout or "") .. (result.stderr or "")
  local has_passed = false

  for line in vim.gsplit(output:gsub("\r", ""), "\n") do
    if vim.startswith(line, "FAIL") then
      return line
    end

    has_passed = has_passed or vim.startswith(line, "PASS")
  end

  if result.code ~= 0 or not has_passed then
    return ("exit code %d: %s"):format(result.code, vim.trim(output):sub(-300))
  end

  return nil
end

for round = 1, ROUNDS do
  local directory = vim.fs.joinpath(root, tostring(round))
  local running = {}

  vim.fn.mkdir(directory, "p")
  for i = 1, STARTS do
    running[i] = start(directory)
  end

  for i, process in ipairs(running) do
    local problem = problem_of(process:wait())

    if problem then
      failures = failures + 1
      print(("FAIL round %d, Neovim %d: %s"):format(round, i, problem))
    else
      print(("PASS round %d, Neovim %d"):format(round, i))
    end
  end
end

vim.fn.delete(root, "rf")
print(("== %d of %d starts failed"):format(failures, ROUNDS * STARTS))
os.exit(failures == 0 and 0 or 1)
