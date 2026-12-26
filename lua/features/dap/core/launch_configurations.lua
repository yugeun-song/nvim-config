-- What <leader>dc offers for C, C++ and assembly: gdb's configurations, QEMU user mode's on Linux, and LLDB's with its
-- adapter; and the prompts that ask for the program and its arguments.
local M = {}

local last_answer = {}

-- Keep asking until the answer is runnable; a typo would otherwise be remembered
-- and replayed by every later <leader>dc.
local function input_path(prompt, default)
  return function()
    local seed = last_answer[prompt] or default()

    while true do
      local answer = vim.fn.input(prompt, seed, "file")

      if vim.trim(answer) == "" then
        return require("dap").ABORT
      end

      -- ~ and $VAR, not expand()'s `command` or wildcards: the default offered may come from the project. Then the
      -- full path: normalize() turns ./a.out into a.out, which executable() looks for on PATH only.
      answer = vim.fn.fnamemodify(vim.fs.normalize(answer, { expand_env = true }), ":p")
      if vim.fn.filereadable(answer) == 1 and vim.fn.executable(answer) == 1 then
        last_answer[prompt] = answer

        return answer
      end

      local why = vim.fn.isdirectory(answer) == 1 and "is a directory"
        or vim.fn.filereadable(answer) == 0 and "no such file"
        or "not executable"

      vim.api.nvim_echo({ { ("%s %s"):format(answer, why), "WarningMsg" } }, false, {})
      seed = answer
    end
  end
end

local function split_args(line)
  local out, cur, started = {}, {}, false
  local i, n = 1, #line
  local win = vim.fn.has("win32") == 1

  local function escape_at(at)
    return line:sub(at, at) == "\\" and at < n and (not win or line:sub(at + 1, at + 1) == '"')
  end

  while i <= n do
    local c = line:sub(i, i)

    if c == " " or c == "\t" then
      if started then
        out[#out + 1] = table.concat(cur)
        cur, started = {}, false
      end
    elseif c == "'" then
      started = true
      local close = line:find("'", i + 1, true) or (n + 1)

      cur[#cur + 1] = line:sub(i + 1, close - 1)
      i = close
    elseif c == '"' then
      started = true
      i = i + 1
      while i <= n and line:sub(i, i) ~= '"' do
        if escape_at(i) then
          i = i + 1
        end

        cur[#cur + 1] = line:sub(i, i)
        i = i + 1
      end
    elseif escape_at(i) then
      started = true
      i = i + 1
      cur[#cur + 1] = line:sub(i, i)
    else
      started = true
      cur[#cur + 1] = c
    end

    i = i + 1
  end

  if started then
    out[#out + 1] = table.concat(cur)
  end

  return out
end

local function input_args(prompt)
  return function()
    local line = vim.fn.input(prompt, last_answer[prompt] or "", "file")

    last_answer[prompt] = line
    local list = split_args(line)

    if #list == 0 then
      return nil
    end

    return list
  end
end

local function cwd_exe()
  return vim.fn.getcwd() .. "/"
end

function M.setup(dap)
  local discover = require("features.dap.core.sessions.discovery")

  local c_configs = {
    {
      name = "Launch executable (gdb)",
      type = "gdb",
      request = "launch",
      program = input_path("Executable: ", cwd_exe),
      args = input_args("Arguments: "),
      cwd = "${workspaceFolder}",
      stopAtBeginningOfMainSubprogram = false,
    },
    {
      name = "Launch executable, stop at main (gdb)",
      type = "gdb",
      request = "launch",
      program = input_path("Executable: ", cwd_exe),
      args = input_args("Arguments: "),
      cwd = "${workspaceFolder}",
      stopAtBeginningOfMainSubprogram = true,
    },
    {
      name = "Attach to a running process (gdb)",
      type = "gdb",
      request = "attach",
      program = input_path("Executable: ", cwd_exe),
      pid = function()
        return tonumber(vim.fn.input("PID: ")) or require("dap").ABORT
      end,
    },
    {
      -- QEMU freezes the guest at its entry until gdb connects, so the
      -- session opens stopped at _start.
      name = "Run on QEMU user (cross-arch)",
      type = "gdb",
      request = "attach",
      dbg_qemuser = true,
      program = input_path("Guest executable: ", cwd_exe),
      qemu_args = input_args("Guest arguments: "),
    },
    {
      -- e.g. qemu-aarch64 -g 1234 -L /usr/aarch64-linux-gnu ./a.out
      name = "Attach to a QEMU user gdbstub (cross-arch)",
      type = "gdb",
      request = "attach",
      program = input_path("Guest executable (for symbols): ", cwd_exe),
      qemu_user = true,
      target = function()
        local t = vim.trim(vim.fn.input("gdbstub (socket path, host:port or :port): ", ":1234"))

        if t == "" then
          return require("dap").ABORT
        end

        if t:match("^%d+$") then
          t = ":" .. t
        end

        return t
      end,
    },
  }

  if vim.fn.has("linux") == 0 then
    c_configs = vim.tbl_filter(function(c)
      return not (c.dbg_qemuser or c.qemu_user)
    end, c_configs)
  end

  -- macOS debugs C and C++ through LLDB (gdb cannot on Apple silicon); Windows offers it beside gdb, for MSVC
  -- builds whose PDB gdb cannot read; vim.g.dbg_lldb offers it elsewhere.
  if vim.fn.has("mac") == 1 or vim.fn.has("win32") == 1 or vim.g.dbg_lldb then
    dap.adapters.lldb = function(callback)
      local cmd, why = discover.lldb()

      if not cmd then
        require("features.dap.core.sessions.notifications").error(why)

        return
      end

      callback({ type = "executable", command = cmd })
    end

    -- codelldb evaluates C expressions only with expressions = "native"; lldb-dap always does and ignores it.
    local lldb_configs = {
      {
        name = "Launch executable (lldb)",
        type = "lldb",
        request = "launch",
        program = input_path("Executable: ", cwd_exe),
        args = input_args("Arguments: "),
        cwd = "${workspaceFolder}",
        expressions = "native",
      },
      {
        name = "Launch executable, stop at main (lldb)",
        type = "lldb",
        request = "launch",
        program = input_path("Executable: ", cwd_exe),
        args = input_args("Arguments: "),
        cwd = "${workspaceFolder}",
        preRunCommands = { "breakpoint set --one-shot true --name main" },
        expressions = "native",
      },
      {
        name = "Attach to a running process (lldb)",
        type = "lldb",
        request = "attach",
        expressions = "native",
        program = input_path("Executable: ", cwd_exe),
        pid = function()
          return tonumber(vim.fn.input("PID: ")) or require("dap").ABORT
        end,
      },
    }

    c_configs = vim.list_extend(discover.apple_silicon and {} or c_configs, lldb_configs)
  end

  dap.configurations.c = c_configs
  dap.configurations.cpp = c_configs
  dap.configurations.asm = c_configs
end

return M
