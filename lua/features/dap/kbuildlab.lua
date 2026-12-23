local D = require("features.dap.core.sessions.discovery")
local notify = require("features.dap.core.sessions.notifications")
local ui = require("features.dap.core.panels.highlight_groups")

local M = {}

local function short(path)
  return path and vim.fn.fnamemodify(path, ":~") or "-"
end

-- The guests of a `kbuildlab attach --list --json` answer; anything that is no row of it is not a guest.
local function read_guests(rows)
  local guests = {}

  for _, c in ipairs(type(rows) == "table" and rows or {}) do
    if type(c) == "table" then
      local pid = tonumber(c.pid)

      c.pid = pid and math.floor(pid) or 0
      c.busy = type(c.dbg) == "string" and c.dbg:match("^attached") ~= nil
      guests[#guests + 1] = c
    end
  end

  return guests
end

-- A guest names its tree by ID only: the name and architecture come from the list of trees.
local function add_tree_names(guests, trees)
  local by_id = {}

  for _, tree in ipairs(type(trees) == "table" and trees or {}) do
    by_id[tree.id] = tree
  end

  for _, guest in ipairs(guests) do
    local tree = by_id[guest.id] or {}

    guest.name = tree.name
    guest.arch = tree.arch
  end
end

-- Live guests, as kbuildlab sees them: kbuildlab started them, records their
-- tree and boot, and owns every rule about them.  cb(list) or cb(nil, why).
-- Both lists are asked for at once, so the names cost no extra wait.
function M.candidates(cb)
  local waiting = 2
  local guests, why, trees

  local function finish()
    waiting = waiting - 1
    if waiting > 0 then
      return
    end

    if not guests then
      return cb(nil, why)
    end

    add_tree_names(guests, trees)
    cb(guests)
  end

  D.kbuildlab_json({ "attach", "--list", "--json" }, nil, function(rows, problem)
    guests = rows and read_guests(rows)
    why = problem
    finish()
  end)

  D.kbuildlab_json({ "trees", "--json" }, nil, function(list)
    trees = list
    finish()
  end)
end

function M.describe(c)
  return ("%s  %s  %s  pid %d  %s  %s  KASLR %s%s"):format(
    ui.pad(c.name or c.label or "?", 18),
    ui.pad(c.arch or "?", 8),
    ui.pad(c.target or "?", 18),
    c.pid or 0,
    c.frozen and "frozen (-S)" or "running",
    ui.pad(c.boot or "boot?", 6),
    c.kaslr == true and "on" or (c.kaslr == false and "off" or "unknown"),
    c.busy and "  [attached]"
      or (c.dbg == "unknown" and "  [attach state unknown]")
      or (c.dbg == "waiting" and "  [a client is queued]")
      or (not c.tree and "  [no tree recorded]")
      or ""
  )
end

function M.report(cb)
  M.candidates(function(cands, why)
    local lines = {}

    if not cands then
      -- One buffer line per line of kbuildlab's error.
      vim.list_extend(lines, vim.split(tostring(why), "\n", { plain = true }))
    elseif #cands == 0 then
      lines[#lines + 1] = "No guest is running.  Start one: kbuildlab run TREE"
    end

    for i, c in ipairs(cands or {}) do
      lines[#lines + 1] = ("[%d] %s  %s  pid %d"):format(i, c.label or "?", c.qbin or "qemu", c.pid or 0)
      local rows = {
        { "name", c.name },
        { "arch", c.arch },
        { "target", c.target },
        { "tree", short(c.tree) },
        { "state", c.frozen and "frozen at the reset vector (-S)" or "already running" },
        { "boot", c.boot },
        { "kaslr", c.kaslr == true and "on" or (c.kaslr == false and "off" or "unknown") },
        { "ssh", c.ssh and ("localhost:" .. c.ssh) or "-" },
        { "debugger", c.dbg or "-" },
      }

      for _, r in ipairs(rows) do
        lines[#lines + 1] = ("    %s%s"):format(ui.pad(r[1], 12), tostring(r[2] or "-"))
      end

      lines[#lines + 1] = ""
    end

    cb(lines)
  end)
end

function M.show_report()
  M.report(function(lines)
    ui.report(lines, "kbuildlab guests", 110, 3)
  end)
end

-- A configuration names only a tree and a port; the adapter asks kbuildlab at each start, so a replayed one
-- follows a guest restarted in another boot mode.
local function build(c)
  return {
    name = ("kbuildlab %s @ %s"):format(c.name or c.label or "?", c.target or tostring(c.port)),
    type = "gdb_kbuildlab",
    request = "attach",
    target = c.target,
    kbl = { tree = (c.id ~= nil and c.id ~= "") and c.id or c.tree, port = c.port },
    kaslr_state = c.kaslr == true and "on" or (c.kaslr == false and "off" or "unknown"),
  }
end

-- A guest kbuildlab did not start: name the registered tree it runs and the
-- port its gdbstub listens on, and kbuildlab describes it from the tree.
function M.manual(cb, port)
  D.kbuildlab_json({ "trees", "--json" }, nil, function(trees, why)
    if not trees then
      return notify.error(why)
    end

    if #trees == 0 then
      return notify.error("No tree is registered: kbuildlab add DIR, or kbuildlab init DIR --arch ARCH")
    end

    vim.ui.select(trees, {
      prompt = "Which tree does the guest run?",
      format_item = function(t)
        return ("%s  %s  %s  %s"):format(
          ui.pad(t.name or t.label or "?", 18),
          ui.pad(t.arch or "?", 8),
          ui.pad(t.release or t.version or "", 16),
          short(t.src)
        )
      end,
    }, function(t)
      if not t then
        return
      end

      vim.ui.input({ prompt = "gdbstub port: ", default = tostring(port or t.gdb_port or "") }, function(p)
        p = tonumber(p)
        if not p then
          return
        end

        cb(build({ name = t.name, label = t.label, id = t.id, tree = t.id, port = p, target = "localhost:" .. p }))
      end)
    end)
  end)
end

-- The u-boot ELF names the firmware stages without overlapping vmlinux. gdb's DAP loads the program only once
-- attach lands, so this runs from the session, not as a -ex argument.
function M.load_firmware_symbols(session, done)
  done = done or function() end
  local cfg = session and session.config or {}

  if not (cfg.boot == "uboot" and cfg.fwsym and vim.uv.fs_stat(cfg.fwsym)) then
    return done()
  end

  -- Quoted for gdb's argument parser: a path may hold spaces.
  local quoted = '"' .. cfg.fwsym:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'

  require("features.dap.core.sessions.gdb_query").run("add-symbol-file " .. quoted .. " -o 0", function(text)
    -- Only what gdb loaded is removed later (remove-symbol-file at the next boot stage).
    if text then
      session.dbg_firmware_symbols = cfg.fwsym
    end

    done()
  end, { session = session })
end

-- run-gdb.sh's connect sequence, one step short: park on the first head.S instruction, MMU off; `kearly kaslr
-- auto` in the console runs on. A breakpoint set before the slide is known arms its own catcher on the crossing.
function M.arm_kaslr(session)
  local cfg = session and session.config or {}

  if not cfg.kgdb_auto then
    return
  end

  local gdbq = require("features.dap.core.sessions.gdb_query")
  local caps = require("features.dap.core.sessions.target_capabilities")

  caps.detect(session, function(c)
    if not (c and c.commands and c.commands.kearly) then
      notify.warn("This target has no `kearly`; early-boot symbols are not available")

      return
    end

    local on = { session = session }

    local function status()
      gdbq.run("kearly status", function(out)
        local text = vim.trim(tostring(out or ""))
        local offset = text:match("offset%(PA%-VA%)=(%S+)")
        local enabled = text:match("enabled=(%S+)")

        notify.info(("kearly: enabled=%s offset=%s"):format(tostring(enabled), tostring(offset)))
      end, on)
    end

    -- `arm` only plants the entry breakpoint (a bare bootbreak resumes inside the evaluate and blocks gdb);
    -- with the MMU already on it plants none, which the temporary-breakpoint count shows.
    local count = "python print(sum(1 for b in gdb.breakpoints() if b.temporary))"
    local steps = { "kearly on", count, "kearly bootbreak arm", count }
    local outs = {}
    local index = 0

    local function next_step()
      index = index + 1
      local cmd = steps[index]

      if not cmd then
        if (tonumber(outs[4]) or 0) <= (tonumber(outs[2]) or 0) then
          status()
          pcall(function()
            require("features.dap.core.panels.registers").render()
            require("features.dap.core.sessions.target_session").probe()
          end)

          return
        end

        local dap = require("dap")
        local key = "dbg_kearly_" .. tostring(session.id)

        dap.listeners.after.event_stopped[key] = function(s)
          if s == session then
            dap.listeners.after.event_stopped[key] = nil
            -- u-boot is linked at 0, so in the kernel its symbols only rename small
            -- integers; run-gdb.sh drops them at the same point.
            if session.dbg_firmware_symbols then
              session.dbg_firmware_symbols = nil
              gdbq.run("remove-symbol-file -a 0", status, on)
            else
              status()
            end
          end
        end

        dap.set_session(session)
        require("features.dap.core.sessions.target_session").cont()

        return
      end

      gdbq.run(cmd, function(out)
        local text = vim.trim(tostring(out or ""))

        outs[index] = text
        if text:find("[Ee]rror") or text:find("Undefined") then
          notify.warn(cmd .. ": " .. (text:match("[^\n]+") or text))
        end

        vim.schedule(next_step)
      end, on)
    end

    notify.info("Arming the early-boot symbolizer")
    next_step()
  end)
end

-- A dying gdbstub tells the client nothing: watch the QEMU pid, per session.
local watchdogs = setmetatable({}, { __mode = "k" })

function M.stop_watchdog(session)
  local timer = session and watchdogs[session]

  if timer then
    watchdogs[session] = nil
    pcall(function()
      timer:stop()
      timer:close()
    end)
  end
end

-- gdb's DAP connects only after configurationDone, so what needs the target
-- waits for the first stop, the attach's.
function M.after_attach(session)
  local dap = require("dap")
  local key = "dbg_kbuildlab_" .. tostring(session.id)

  local function forget()
    dap.listeners.after.event_stopped[key] = nil
    dap.listeners.after.event_terminated[key] = nil
    dap.listeners.after.disconnect[key] = nil
  end

  dap.listeners.after.event_stopped[key] = function(s)
    if s == session then
      forget()
      M.load_firmware_symbols(session, function()
        M.arm_kaslr(session)
      end)
    end
  end

  dap.listeners.after.event_terminated[key] = function(s)
    if s == session then
      forget()
    end
  end

  dap.listeners.after.disconnect[key] = dap.listeners.after.event_terminated[key]
  M.watch_target(session)
end

function M.watch_target(session)
  M.stop_watchdog(session)
  local cfg = session and session.config or {}
  local pid = cfg.qemu_pid

  if not pid then
    return
  end

  local timer = assert(vim.uv.new_timer())

  watchdogs[session] = timer
  timer:start(
    2000,
    2000,
    vim.schedule_wrap(function()
      if watchdogs[session] ~= timer then
        return
      end

      if session.closed then
        M.stop_watchdog(session)

        return
      end

      -- Only ESRCH means gone; EPERM is a live QEMU of another user (sudo for a TAP device).
      local _, _, err = vim.uv.kill(pid, 0)

      if err ~= "ESRCH" then
        return
      end

      M.stop_watchdog(session)
      notify.error(("The QEMU process (pid %s) is gone; the gdbstub died with it"):format(pid))
      pcall(function()
        session:disconnect({ terminateDebuggee = false })
      end)

      -- Close the session, not the windows: what the guest printed stays readable.
      -- Only the session this watched: another may have become the current one meanwhile.
      vim.defer_fn(function()
        local dap_now = require("dap")

        if dap_now.session() == session then
          pcall(dap_now.close)
        elseif not session.closed then
          pcall(function()
            session:close()
          end)
        end
      end, 1200)
    end)
  )
end

function M.start(opts)
  opts = opts or {}
  M.candidates(function(cands, why)
    if not cands then
      notify.error(why)

      return
    end

    local items = {}

    for _, c in ipairs(cands) do
      items[#items + 1] = c
    end

    items[#items + 1] = "manual"

    vim.ui.select(items, {
      prompt = "kbuildlab guest to debug",
      format_item = function(item)
        if item == "manual" then
          return "a guest kbuildlab did not start: name its tree and port"
        end

        return M.describe(item)
      end,
    }, function(choice)
      if not choice then
        return
      end

      -- Attach where the kernel is, or arm early boot; the gdb, the trust for the kernel's scripts and what
      -- gdbtools is told come from kbuildlab when the adapter starts.
      local function launch(cfg, early)
        cfg.kgdb_auto = early and true or false
        local kaslr = cfg.kaslr_state

        if not early and kaslr == "unknown" then
          notify.warn("KASLR state is unknown here; if symbols do not line up, attach in early-boot mode")
        elseif not early and kaslr == "on" then
          -- Under KASLR nothing lines up until the slide is measured.
          notify.warn(
            "This guest booted with KASLR on. vmlinux symbols are at their link addresses until the slide "
              .. "is measured: run `kearly on` then `kearly calibrate <symbol>` in the gdb console, or attach in early-boot mode."
          )
        end

        require("dap").run(cfg)
      end

      local function run(cfg)
        if opts.kgdb_auto ~= nil then
          launch(cfg, opts.kgdb_auto)

          return
        end

        local kaslr = cfg.kaslr_state or "unknown"
        local modes = {
          { early = false, label = "Attach now — wherever the kernel has got to" },
          {
            early = true,
            label = "Early boot — stop on the first head.S instruction, MMU still off"
              .. (kaslr ~= "off" and (", KASLR " .. kaslr) or ""),
          },
        }

        vim.ui.select(modes, {
          prompt = "How to attach",
          format_item = function(m)
            return m.label
          end,
        }, function(mode)
          if mode then
            launch(cfg, mode.early)
          end
        end)
      end

      if choice == "manual" then
        M.manual(run)

        return
      end

      if choice.busy then
        notify.error("This gdbstub already has a client attached; detach it first.")

        return
      end

      if not choice.tree then
        M.manual(run, choice.port)

        return
      end

      run(build(choice))
    end)
  end)
end

return M
