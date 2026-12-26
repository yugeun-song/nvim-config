-- The one long-lived windows_ime_helper that reports Caps Lock and the IME's mode, on Windows (watch-input-state) and
-- from WSL (wsl-watch-input-state). Anything but its two digits a line means the two sides disagree, and the watcher is
-- stopped rather than believed.
local M = {}

local PROGRAM = "windows_ime_helper "
local MAX_SAID_BYTES = 4096
local MAX_SAID_LINE_BYTES = 1024
local SIGTERM = 15

-- Splits what the watcher wrote into its "<caps><ime>" lines: the lines, what is left of an unfinished one, and
-- why the output is refused, if it is (anything but two binary digits, or a line that never ends).
function M.accept_output(pending, data)
  local lines = {}
  local text = (pending or "") .. (data or "")
  local start = 1

  -- Every whole line first: Neovim may read a burst of them at once, after a while busy.
  while true do
    local stop = text:find("\n", start, true)

    if not stop then
      break
    end

    local line = text:sub(start, stop - 1)

    if not line:match("^[01][01]$") then
      return lines, "", "unexpected output"
    end

    lines[#lines + 1] = line
    start = stop + 1
  end

  local rest = text:sub(start)

  -- Only what follows the last line end is unfinished, and a line is three bytes.
  if #rest > 64 then
    return lines, "", "output without line ends"
  end

  return lines, rest, nil
end

---@class InputStateWatcherSpec
---@field command fun(): string[]? the helper's command line, or nil when it cannot run
---@field report fun(message: string)
---@field describe fun(res: table): string how a run ended

---@param spec InputStateWatcherSpec
function M.new(spec)
  local watcher = {}
  local running, failure

  -- on_data gets each "<caps><ime>" line. Reused while it runs.
  function watcher.watch(on_data)
    local command = spec.command()

    if not command then
      return nil
    end

    if running and not running:is_closing() then
      return running
    end

    local mode = command[2]
    local pending = ""
    local said, said_pending = "", ""
    local proc

    local function reject(why)
      failure = mode .. ": " .. why
      pending = ""
      spec.report(PROGRAM .. failure)

      if proc and not proc:is_closing() then
        pcall(proc.kill, proc, SIGTERM)
      end
    end

    -- Kept for the report when it ends; an IME that did not switch is said at once, and the watcher goes on.
    local function on_stderr(_, data)
      if not data then
        return
      end

      said = (said .. data):sub(-MAX_SAID_BYTES)
      said_pending = said_pending .. data

      while true do
        local line, rest = said_pending:match("^([^\n]*)\n(.*)$")

        if not line then
          break
        end

        said_pending = rest
        if line:find("did not take the mode", 1, true) then
          spec.report(PROGRAM .. vim.trim(line))
        end
      end

      said_pending = said_pending:sub(-MAX_SAID_LINE_BYTES)
    end

    local function on_stdout(_, data)
      if not data then
        return
      end

      local lines, rest, why = M.accept_output(pending, data)

      pending = rest
      for _, line in ipairs(lines) do
        on_data(line)
      end

      if why then
        reject(why)
      elseif #lines > 0 then
        -- A watcher that reports again: what stopped an earlier one is over (:checkhealth reads this).
        failure = nil
      end
    end

    local function on_exit(res)
      pending = ""
      running = nil

      -- 0 is Neovim closing it, SIGTERM this side stopping it; anything else is the watcher failing.
      if res.code ~= 0 and res.signal ~= SIGTERM and not failure then
        local first = vim.trim(said):match("[^\r\n]+")

        failure = mode .. ": " .. spec.describe(res) .. (first and (": " .. first) or "")
        spec.report(PROGRAM .. failure)
      end
    end

    local is_spawned, started =
      pcall(vim.system, command, { stdin = true, stderr = on_stderr, stdout = on_stdout, text = true }, on_exit)

    if not is_spawned then
      spec.report(PROGRAM .. mode .. ": could not start: " .. tostring(started))
    end

    proc = is_spawned and started or nil
    running = proc

    return running
  end

  -- A command to the running watcher: e (IME to English), p (pause), r (resume). False when none runs, or for anything
  -- else: the watcher would stop on it.
  function watcher.send(cmd)
    if (cmd ~= "e" and cmd ~= "p" and cmd ~= "r") or not running or running:is_closing() then
      return false
    end

    return (pcall(running.write, running, cmd))
  end

  -- For :checkhealth: why a watcher stopped, if one did.
  function watcher.failure()
    return failure
  end

  return watcher
end

return M
