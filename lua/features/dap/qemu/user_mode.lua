-- Foreign-arch userspace debugging over a QEMU user-mode gdbstub, either attaching to one
-- already running or launching the binary under a background QEMU on a private Unix socket.
local M = {}

-- Sysroots are queried from an installed cross-compiler (-print-sysroot) first, then fall back to common
-- host-toolchain layouts (Arch/Debian /usr/<triple>, Fedora .../sys-root); a static binary needs none.
local ARCH = {
  x86_64 = { qemu = { "qemu-x86_64", "qemu-x86_64-static" }, cc = {}, sysroot = {} },
  aarch64 = {
    qemu = { "qemu-aarch64", "qemu-aarch64-static" },
    cc = { "aarch64-linux-gnu-gcc", "aarch64-unknown-linux-gnu-gcc" },
    sysroot = { "/usr/aarch64-linux-gnu", "/usr/aarch64-linux-gnu/sys-root" },
  },
  riscv64 = {
    qemu = { "qemu-riscv64", "qemu-riscv64-static" },
    cc = { "riscv64-linux-gnu-gcc", "riscv64-unknown-linux-gnu-gcc" },
    sysroot = { "/usr/riscv64-linux-gnu", "/usr/riscv64-linux-gnu/sys-root" },
  },
  arm = {
    qemu = { "qemu-arm", "qemu-arm-static" },
    cc = { "arm-linux-gnueabihf-gcc", "arm-unknown-linux-gnueabihf-gcc" },
    sysroot = { "/usr/arm-linux-gnueabihf", "/usr/arm-linux-gnueabihf/sys-root" },
  },
}

local ALIAS = { arm64 = "aarch64", amd64 = "x86_64", riscv = "riscv64" }
local SYSROOT_PROBE_TIMEOUT_MS = 2000
local probed_sysroots = {}

function M.norm(arch)
  return ALIAS[arch] or arch
end

function M.meta(arch)
  return ARCH[M.norm(arch or "")]
end

function M._parse_printed_sysroot(stdout, is_dir)
  local raw = vim.trim(tostring(stdout or ""))

  if raw == "" then
    return nil
  end

  local norm = vim.fs.normalize(raw, { expand_env = false }):gsub("/+$", "")

  if norm == "" or norm == "/" then
    return nil
  end

  local check_dir = is_dir or function(path)
    return vim.fn.isdirectory(path) == 1
  end

  return check_dir(norm) and norm or nil
end

local function compiler_sysroot(key, m)
  if probed_sysroots[key] ~= nil then
    return probed_sysroots[key] or nil
  end

  local found = nil

  for _, cc in ipairs(m.cc or {}) do
    if vim.fn.executable(cc) == 1 then
      local ok, res = pcall(function()
        return vim.system({ cc, "-print-sysroot" }, { text = true, timeout = SYSROOT_PROBE_TIMEOUT_MS }):wait()
      end)

      local dir = ok and res and res.code == 0 and M._parse_printed_sysroot(res.stdout) or nil

      if dir then
        found = dir

        break
      end
    end
  end

  probed_sysroots[key] = found or false

  return found
end

function M.default_sysroot(arch)
  local key = M.norm(arch or "")
  local m = ARCH[key]

  if not m then
    return nil
  end

  local from_cc = compiler_sysroot(key, m)

  if from_cc then
    return from_cc
  end

  for _, dir in ipairs(m.sysroot or {}) do
    if vim.fn.isdirectory(dir) == 1 then
      return dir
    end
  end

  return nil
end

function M.arches()
  local out = vim.tbl_keys(ARCH)

  table.sort(out)

  return out
end

function M.binary(arch)
  local m = M.meta(arch)

  for _, name in ipairs(m and m.qemu or {}) do
    if vim.fn.executable(name) == 1 then
      return name
    end
  end

  return nil
end

local jobs = {}
local serial = 0
-- The sockets socket_path() made: the only paths spawn() listens on and spawn() and stop() remove. A configuration's
-- qemu_socket (a launch.json's) names any file, which the session's end would have deleted.
local owned = {}

-- The gdbstub takes any client: its socket directory is 0700.
function M.socket_path()
  local dir = require("features.util.storage").path("run", "qemu_user_gdbstubs")

  vim.uv.fs_mkdir(dir, 448)
  vim.uv.fs_chmod(dir, 448)
  serial = serial + 1

  local sock = vim.fs.joinpath(dir, ("%d-%d.sock"):format(vim.fn.getpid(), serial))

  owned[sock] = true

  return sock
end

-- Runs `qemu-<arch> -g <socket> [-L <sysroot>] <program> [args...]`; exactly one of
-- on_ready / on_fail(reason) fires.
function M.spawn(cfg, on_ready, on_fail)
  local settled = false

  local function settle(fn, ...)
    if not settled then
      settled = true
      fn(...)
    end
  end

  local m = M.meta(cfg.arch)

  if not m then
    return settle(on_fail, "no usermode QEMU known for arch " .. tostring(cfg.arch))
  end

  local qemu = M.binary(cfg.arch)

  if not qemu then
    return settle(on_fail, m.qemu[1] .. " is not installed")
  end

  local sock = cfg.qemu_socket

  if not owned[sock] then
    return settle(on_fail, "qemu_socket is made here, never taken from a configuration: set dbg_qemuser without target")
  end

  vim.uv.fs_unlink(sock)

  local cmd = { qemu, "-g", sock }

  if cfg.sysroot and cfg.sysroot ~= "" then
    vim.list_extend(cmd, { "-L", cfg.sysroot })
  end

  cmd[#cmd + 1] = cfg.program
  vim.list_extend(cmd, cfg.qemu_args or {})

  local last_err = ""

  -- Raw chunks, so partial lines join up.
  local function to_console(data)
    local text = table.concat(data or {}, "\n")

    if text ~= "" then
      pcall(function()
        require("dap.repl").append(text, "$", { newline = false })
      end)
    end
  end

  -- Like a host program under gdb: stdin at EOF, output in the debug console.
  local jid = vim.fn.jobstart(cmd, {
    stdin = "null",
    on_stdout = function(_, data)
      to_console(data)
    end,
    on_stderr = function(_, data)
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          last_err = line
        end
      end

      to_console(data)
    end,
    on_exit = function(_, code)
      jobs[sock] = nil
      vim.uv.fs_unlink(sock)
      local tail = last_err ~= "" and (": " .. last_err) or ""

      settle(on_fail, qemu .. " exited (" .. code .. ") before the gdbstub was ready" .. tail)
    end,
  })

  if jid <= 0 then
    return settle(on_fail, "could not start " .. qemu)
  end

  jobs[sock] = jid

  local deadline = vim.uv.now() + 8000
  local timer = assert(vim.uv.new_timer())

  timer:start(
    50,
    50,
    vim.schedule_wrap(function()
      if settled or vim.uv.fs_stat(sock) or vim.uv.now() > deadline then
        if not timer:is_closing() then
          timer:close()
        end

        if not settled and vim.uv.fs_stat(sock) then
          settle(on_ready)
        elseif not settled then
          M.stop(sock)
          settle(on_fail, qemu .. " gdbstub did not open in time")
        end
      end
    end)
  )
end

function M.stop(sock)
  if not owned[sock] then
    return
  end

  local jid = jobs[sock]

  if jid then
    jobs[sock] = nil
    pcall(vim.fn.jobstop, jid)
  end

  vim.uv.fs_unlink(sock)
  owned[sock] = nil
end

function M.stop_all()
  for _, jid in pairs(jobs) do
    pcall(vim.fn.jobstop, jid)
  end

  for sock in pairs(owned) do
    vim.uv.fs_unlink(sock)
  end

  jobs, owned = {}, {}
end

return M
