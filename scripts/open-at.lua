local script_dir = vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(arg[0], ":p")))
local is_windows = vim.fn.has("win32") == 1

for _, field in ipairs({ "path", "cpath" }) do
  local kept = {}

  for template in package[field]:gmatch("[^;]+") do
    if (is_windows and template:match("^%a:[/\\]")) or (not is_windows and template:match("^/")) then
      kept[#kept + 1] = template
    end
  end

  package[field] = table.concat(kept, ";")
end

package.path = vim.fs.joinpath(script_dir, "..", "lua", "?.lua") .. (package.path ~= "" and (";" .. package.path) or "")
local remote_open = require("features.editor.open_in_running_instance")

-- What init.lua does, which nvim -l skips: neovide (and on Windows powershell) is never run from the current directory.
require("features.util.path_variable").clean_environment()
if vim.fn.has("win32") == 1 and not vim.uv.os_getenv("NoDefaultCurrentDirectoryInExePath") then
  vim.uv.os_setenv("NoDefaultCurrentDirectoryInExePath", "1")
end

local file = arg[1]
local line = math.max(math.floor(tonumber(arg[2] or "") or 1), 1)
local col = math.max(math.floor(tonumber(arg[3] or "") or 1), 1)

if not file or file == "" then
  io.stderr:write("usage: nvim -l open-at.lua FILE [LINE [COLUMN]]\n")
  os.exit(2)
end

-- The name as it is: normalize() would expand a $NAME in it.
file = vim.fs.normalize(vim.fn.fnamemodify(file, ":p"), { expand_env = false })

local deadline = assert(vim.uv.new_timer())

deadline:start(5000, 0, function()
  os.exit(3)
end)

-- The instance picks the window (open_in_running_instance.open); an older instance gets :edit, by the exact name.
local OPEN = 'local m = require("features.editor.open_in_running_instance") '
  .. "if not m.open then return false end m.open(...) return true"

local function drop_in_current(ch)
  local opened = pcall(function()
    vim.rpcrequest(ch, "nvim_cmd", { cmd = "stopinsert" }, {})
    vim.rpcrequest(ch, "nvim_cmd", { cmd = "edit", args = { file }, magic = { file = false } }, {})
  end)

  if opened then
    pcall(function()
      local row = math.min(line, vim.rpcrequest(ch, "nvim_buf_line_count", 0))
      local text = vim.rpcrequest(ch, "nvim_buf_get_lines", 0, row - 1, row, false)[1] or ""

      vim.rpcrequest(ch, "nvim_win_set_cursor", 0, { row, math.min(col - 1, math.max(#text - 1, 0)) })
      vim.rpcrequest(ch, "nvim_cmd", { cmd = "normal", args = { "zz" }, bang = true }, {})
    end)
  end

  return opened
end

local function open_in(addr)
  local ok, ch = pcall(vim.fn.sockconnect, "pipe", addr, { rpc = true })

  if not ok or ch == 0 then
    return false
  end

  local done, opened = pcall(vim.rpcrequest, ch, "nvim_exec_lua", OPEN, { file, line, col })

  if done and opened == false then
    opened = drop_in_current(ch)
  end

  pcall(vim.fn.chanclose, ch)

  return done and opened
end

for _, target in ipairs(remote_open.targets()) do
  if target.sendable and open_in(target.addr) then
    remote_open.raise(target.pid)

    return
  end
end

if vim.fn.executable("neovide") == 1 then
  vim.fn.jobstart({ "neovide", "--", "+" .. line, file }, { detach = true })
else
  io.stderr:write("open-at: no running Neovim to send " .. file .. " to, and no neovide to start\n")
  os.exit(1)
end
