-- nvim-dap set up for this configuration: the gdb adapters, the winbar, the signs, the console's keys and the debugger
-- windows. The launch configurations, what a session's events do and the :Dbg commands are in the files beside this one.
-- lua/plugins/dap/core.lua loads it together with nvim-dap.
local M = {}

local function adaptive(full, short)
  return function(width)
    return (width or 0) >= 140 and full or short
  end
end

-- nvim-dap-view's options: its winbar sections are this configuration's panels.
function M.dap_view_options()
  return {
    winbar = {
      show = true,
      -- No sections or default: a session without gdb gets nvim-dap-view as it ships. dbg.context picks
      -- the gdb ring or the stock one per session; the ring stays up after the session ends.
      custom_sections = {
        watch = {
          label = adaptive("Locals+Globals(A)", "Var(A)"),
          keymap = "A",
          action = function()
            require("features.dap.core.panels.watch_expressions").probe()
          end,
          buffer = function()
            return require("features.dap.core.panels.watch_expressions").buffer()
          end,
        },
        registers = {
          label = adaptive("Registers(X)", "Reg(X)"),
          keymap = "X",
          action = function()
            require("features.dap.core.panels.registers").render()
          end,
          buffer = function()
            return require("features.dap.core.panels.registers").buffer()
          end,
        },
        memory = {
          label = adaptive("Memory(M)", "Mem(M)"),
          keymap = "M",
          action = function()
            require("features.dap.core.panels.memory").refresh()
          end,
          buffer = function()
            return require("features.dap.core.panels.memory").buffer()
          end,
        },
        mappings = {
          label = adaptive("Mappings(P)", "Map(P)"),
          keymap = "P",
          action = function()
            require("features.dap.core.panels.memory_mappings").probe()
          end,
          buffer = function()
            return require("features.dap.core.panels.memory_mappings").buffer()
          end,
        },
        controlflow = {
          label = adaptive("Control flow(O)", "CFG(O)"),
          keymap = "O",
          action = function()
            require("features.dap.core.panels.control_flow_graph").probe()
          end,
          buffer = function()
            return require("features.dap.core.panels.control_flow_graph").buffer()
          end,
        },
        session = {
          label = adaptive("Target(I)", "Tgt(I)"),
          keymap = "I",
          action = function()
            require("features.dap.core.sessions.target_session").probe()
          end,
          buffer = function()
            return require("features.dap.core.sessions.target_session").buffer()
          end,
        },
      },
    },
    windows = {
      size = 0.34,
      position = "below",
      terminal = { position = "left", hide = { "gdb", "gdb_kbuildlab", "gdb_linux_kernel", "gdb_kernel" } },
    },
    virtual_text = { enabled = true },
    -- "open", not true: the panel stays up when the session ends so its
    -- output can be read; <leader>du closes it.
    auto_toggle = "open",
  }
end

local function console_to_prompt(buf)
  local win = vim.fn.bufwinid(buf)

  if win == -1 then
    return
  end

  local last = vim.api.nvim_buf_line_count(buf)
  local text = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""

  pcall(vim.api.nvim_win_set_cursor, win, { last, #text })
end

-- In a gdb session i I a A type at the console's prompt; in any other they are Vim's own.
local function console_prompt_keys(buf)
  for _, key in ipairs({ "i", "I", "a", "A" }) do
    vim.keymap.set("n", key, function()
      if not require("features.dap.core.sessions.session_profile").is_gdb() then
        vim.api.nvim_feedkeys(key, "n", false)

        return
      end

      console_to_prompt(buf)
      vim.cmd("startinsert!")
    end, { buffer = buf, desc = "gdb console: type at the prompt" })
  end
end

function M.setup()
  local dap = require("dap")
  local discover = require("features.dap.core.sessions.discovery")
  local context = require("features.dap.core.sessions.session_profile")
  local group = vim.api.nvim_create_augroup("dbg", { clear = true })

  local labels = {
    scopes = adaptive("Scopes(S)", "Sco(S)"),
    watches = adaptive("Watches(W)", "Wat(W)"),
    threads = adaptive("Call stack(T)", "Stk(T)"),
    breakpoints = adaptive("Breakpoints(B)", "Brk(B)"),
    repl = adaptive("gdb console(R)", "gdb(R)"),
    console = adaptive("Output(C)", "Out(C)"),
    exceptions = adaptive("Exceptions(E)", "Exc(E)"),
    sessions = adaptive("Sessions(K)", "Ses(K)"),
  }

  -- The winbar of a gdb / kbuildlab session; dbg.context only switches to it.
  context.set_gdb_winbar({
    sections = {
      "scopes",
      "watch",
      "watches",
      "registers",
      "memory",
      "mappings",
      "controlflow",
      "disassembly",
      "threads",
      "breakpoints",
      "session",
      "repl",
      "console",
    },
    default_section = "scopes",
    show_keymap_hints = false,
    labels = labels,
  })

  -- An LLDB session keeps the panels that speak plain DAP; the others run gdb commands.
  context.set_lldb_winbar({
    sections = {
      "scopes",
      "watches",
      "registers",
      "memory",
      "disassembly",
      "threads",
      "breakpoints",
      "repl",
      "console",
    },
    default_section = "scopes",
    show_keymap_hints = false,
    labels = vim.tbl_extend("force", labels, { repl = adaptive("LLDB console(R)", "lldb(R)") }),
  })

  -- nvim-dap-view rebinds its section keys (A, I) on the console each time it shows it; ours go back on top.
  pcall(function()
    local winbar = require("dap-view.options.winbar")
    local key = "set_action_keymaps"
    local bind = winbar[key]

    if type(bind) == "function" and not winbar.dbg_console_keys then
      winbar.dbg_console_keys = true
      winbar[key] = function(bufnr, ...)
        bind(bufnr, ...)

        if bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "dap-repl" then
          console_prompt_keys(bufnr)
        end
      end
    end
  end)

  -- The panels are winfixbuf, so bufferline's keys raise E1513 from inside
  -- one. Wrap the commands rather than rebinding keys.
  pcall(function()
    local commands = require("bufferline.commands")

    for _, name in ipairs({ "go_to", "cycle", "pick", "move", "exec" }) do
      local original = commands[name]

      if type(original) == "function" and not commands["dbg_wrapped_" .. name] then
        commands["dbg_wrapped_" .. name] = true
        commands[name] = function(...)
          require("features.dap.core.panels.layout").unfix_for_buffer_switch()

          return original(...)
        end
      end
    end
  end)

  -- Only a stop in a session with the panels jumps through the layout; other adapters keep nvim-dap's.
  for _, adapter in ipairs({ "gdb", "gdb_kbuildlab", "gdb_linux_kernel", "gdb_kernel", "lldb" }) do
    dap.defaults[adapter].switchbuf = function(bufnr, line, column)
      require("features.dap.core.panels.layout").jump(bufnr, line, column)
    end
  end

  -- nvim-dap warns "Source missing" on every stop without a line table, which
  -- is most of early boot. The session says so once and shows disassembly.
  local dap_utils = require("dap.utils")

  if not dap_utils.dbg_quiet_source_missing then
    local report = dap_utils.notify

    rawset(dap_utils, "notify", function(msg, ...)
      if type(msg) == "string" and msg:find("^Source missing, cannot jump to frame") and context.has_panels() then
        return
      end

      return report(msg, ...)
    end)

    dap_utils.dbg_quiet_source_missing = true
  end

  local warned = {}

  -- Same toolkit as the kbuildlab adapter: the control-flow backend is generic,
  -- and the kernel-only commands stay inert without a vmlinux.
  dap.adapters.gdb = function(callback, config)
    local notify = require("features.dap.core.sessions.notifications")
    -- launch.json configurations skip the filter below.
    local unsupported = config.dbg_qemuser and discover.unsupported_here("qemu_user")

    if unsupported then
      notify.error(unsupported)

      return
    end

    -- Cross-arch usermode (dbg_qemuser or an external target): the ELF gives the arch, which picks gdb,
    -- sysroot and QEMU. Host-arch configs set neither.
    if config.program and (config.dbg_qemuser or config.target) then
      config.arch = config.arch or discover.elf_arch(config.program)
      -- A new socket for each run: a replayed configuration (<leader>dc, restart) carries the last run's, which ended
      -- with that run.
      if config.dbg_qemuser and (not config.target or config.target == config.qemu_socket) then
        config.qemu_socket = require("features.dap.qemu.user_mode").socket_path()
        config.target = config.qemu_socket
      end

      if config.sysroot == nil then
        config.sysroot = require("features.dap.qemu.user_mode").default_sysroot(config.arch)
      end
    end

    -- Probed off the main loop: a first probe can take 10 s.
    discover.prefetch(config.arch, config.gdb_bin, function()
      -- The host's own gdb debugs host programs; another arch needs one built for it.
      local bin, why, broken = config.gdb_bin, nil, nil

      if bin then
        local ok

        ok, why = discover.gdb_supports_dap(bin)
        if not ok then
          bin = nil
        end
      else
        bin, why, broken = discover.gdb_for(config.arch)
      end

      if not bin then
        notify.error(why)

        return
      end

      for _, note in ipairs(broken or {}) do
        if not warned[note] then
          warned[note] = true
          notify.warn("skipped " .. note)
        end
      end

      local foreign = require("features.dap.core.sessions.gdbstub_watchdog").foreign_listener(config.target)

      if foreign then
        notify.error(foreign)

        return
      end

      local args = { "-q", "-i", "dap", "-iex", "set pagination off" }

      -- Without the sysroot gdb resolves nothing past the main binary; QEMU
      -- gets the same root by -L. Reject control characters so -iex cannot run a second GDB command.
      if type(config.sysroot) == "string" and config.sysroot ~= "" then
        if config.sysroot:find("%c") then
          notify.error("sysroot holds a control character; refusing to start gdb")

          return
        end

        table.insert(args, "-iex")
        table.insert(args, "set sysroot " .. config.sysroot)
      end

      local tool, terr = discover.gdbtools_loader()

      -- gdbtools is optional: warn once, start without it.
      if terr and not warned[terr] then
        warned[terr] = true
        notify.warn(terr .. "; gdb starts without gdbtools")
      end

      if tool then
        table.insert(args, "-ex")
        table.insert(args, "source " .. tool)
      end

      local spec = { type = "executable", command = bin, args = args }

      if config.dbg_qemuser and config.qemu_socket then
        -- A gdb attached to a QEMU that never started would wait forever; say why and start nothing.
        require("features.dap.qemu.user_mode").spawn(config, function()
          callback(spec)
        end, function(msg)
          notify.error(msg)
        end)
      else
        callback(spec)
      end
    end)
  end

  -- kbuildlab describes the session of its guest (gdb, -iex lines that trust the tree's scripts/gdb, gdbtools facts,
  -- vmlinux), asked afresh at every start. Without kbuildlab there is no such session.
  dap.adapters.gdb_kbuildlab = function(callback, config)
    local notify = require("features.dap.core.sessions.notifications")
    local kbl = config.kbl or {}
    local unsupported = discover.unsupported_here("kbuildlab")

    if unsupported then
      notify.error(unsupported)

      return
    end

    if not (type(kbl.tree) == "string" and kbl.tree ~= "" and tonumber(kbl.port)) then
      notify.error("This configuration names no kbuildlab tree and port; start it with :DbgKbuildlab")

      return
    end

    if kbl.tree:sub(1, 1) == "-" or kbl.tree:find("%c") then
      notify.error("Invalid kbuildlab tree name; refusing to start")

      return
    end

    local args = { "attach", kbl.tree, "--port", tostring(kbl.port), "--json" }
    -- "Attach now" leaves gdbtools inert until `kearly on`.
    local env = { GDBTOOLS_AUTO = config.kgdb_auto and "1" or "0" }

    discover.kbuildlab_json(args, env, function(spec, why)
      if type(spec) ~= "table" then
        notify.error(why or "kbuildlab described no session")

        return
      end

      local gdb = type(spec.gdb) == "string" and spec.gdb ~= "" and spec.gdb or "gdb"

      discover.prefetch(nil, gdb, function()
        local dap_ok, dap_why = discover.gdb_supports_dap(gdb)

        if not dap_ok then
          notify.error(dap_why)

          return
        end

        -- kbuildlab's guests and a port typed in are gdbstubs on localhost too.
        local foreign = require("features.dap.core.sessions.gdbstub_watchdog").foreign_listener(spec.target)

        if foreign then
          notify.error(foreign)

          return
        end

        config.program = spec.vmlinux
        config.target = spec.target
        config.kernel_root = spec.src
        -- The ELF's name for it (aarch64, not the kernel's arm64), as for programs.
        config.arch = discover.elf_arch(spec.vmlinux or "") or spec.arch
        config.boot = spec.boot
        config.fwsym = spec.fwsym
        config.qemu_pid = spec.pid
        config.gdb_bin = spec.gdb
        config.kaslr_state = spec.kaslr == true and "on" or (spec.kaslr == false and "off" or "unknown")
        local gargs = { "-q", "-i", "dap" }

        for _, x in ipairs(spec.iex or {}) do
          vim.list_extend(gargs, { "-iex", x })
        end

        if spec.gdbtools then
          vim.list_extend(gargs, { "-ex", "source " .. spec.gdbtools })
        end

        local genv = vim.fn.environ()

        for k, v in pairs(spec.env or {}) do
          genv[k] = v
        end

        local env_list = {}

        for k, v in pairs(genv) do
          if k:find("^[^=]*$") then
            env_list[#env_list + 1] = k .. "=" .. tostring(v)
          end
        end

        callback({
          type = "executable",
          command = gdb,
          args = gargs,
          -- The attach answers once gdb has read vmlinux, 9-11 s here; 4 s warns every time.
          options = { env = env_list, initialize_timeout_sec = 60 },
        })
      end)
    end)
  end

  -- Launch configurations written before the adapter was named for kbuildlab use these.
  dap.adapters.gdb_linux_kernel = dap.adapters.gdb_kbuildlab
  dap.adapters.gdb_kernel = dap.adapters.gdb_kbuildlab

  require("features.dap.core.launch_configurations").setup(dap)

  -- Stop exactly the usermode QEMU this session started; jobstart also
  -- terminates it on nvim exit.
  local function stop_qemuser(session)
    local sock = session and session.config and session.config.qemu_socket

    if sock then
      require("features.dap.qemu.user_mode").stop(sock)
    end
  end

  dap.listeners.after.event_terminated["dbg_qemuser"] = stop_qemuser
  dap.listeners.after.event_exited["dbg_qemuser"] = stop_qemuser
  dap.listeners.after.disconnect["dbg_qemuser"] = stop_qemuser

  -- A launch or attach that fails closes the session with none of those events.
  dap.listeners.before.initialize["dbg_qemuser"] = function(session)
    if session.config and session.config.qemu_socket then
      session.on_close["dbg_qemuser"] = function()
        stop_qemuser(session)
      end
    end
  end

  vim.fn.sign_define("DapBreakpoint", { text = "●", texthl = "DiagnosticError", numhl = "" })
  vim.fn.sign_define("DapBreakpointCondition", { text = "◆", texthl = "DiagnosticWarn", numhl = "" })
  vim.fn.sign_define("DapBreakpointRejected", { text = "○", texthl = "DiagnosticHint", numhl = "" })
  vim.fn.sign_define("DapLogPoint", { text = "◇", texthl = "DiagnosticInfo", numhl = "" })
  vim.fn.sign_define(
    "DapStopped",
    { text = "▶", texthl = "DbgStopSign", linehl = "DbgStopLine", numhl = "DbgStopSign" }
  )

  -- Labelled "gdb console", so <CR> sends the line under the cursor to GDB
  -- instead of nvim-dap's variable expansion.
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "dap-repl",
    callback = function(ev)
      -- The REPL buffer outlives sessions: the keys are always set and decide per session, a session that is
      -- not gdb's getting nvim-dap's own behaviour.
      local buf = ev.buf

      -- blink.cmp completes dap-repl from buffer words; a command line wants
      -- no popup. GDB's own completion is still <C-x><C-o> via omnifunc.
      vim.b[buf].completion = false
      local function prompt()
        return vim.fn.prompt_getprompt(buf)
      end

      vim.keymap.set("n", "<CR>", function()
        if not context.is_gdb() then
          require("dap.ui").trigger_actions({ mode = "first" })

          return
        end

        local pre = prompt()
        local lnum = vim.api.nvim_win_get_cursor(0)[1]
        local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""

        if pre == "" or line:sub(1, #pre) ~= pre then
          require("dap.ui").trigger_actions({ mode = "first" })

          return
        end

        local command = line:sub(#pre + 1)
        local last = vim.api.nvim_buf_line_count(buf)

        if lnum ~= last then
          vim.bo[buf].modifiable = true
          pcall(vim.api.nvim_buf_set_lines, buf, last - 1, last, false, { pre .. command })
        end

        console_to_prompt(buf)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("A<CR>", true, false, true), "n", false)
      end, { buffer = buf, desc = "gdb console: run this line in gdb" })

      console_prompt_keys(buf)
    end,
    desc = "Make the gdb console take commands the way a console does",
  })

  local ok_baleia, baleia = pcall(require, "baleia")

  if ok_baleia then
    local colorizer = baleia.setup({})

    vim.api.nvim_create_autocmd("FileType", {
      group = group,
      pattern = { "dap-repl", "dap-view-term" },
      callback = function(ev)
        pcall(colorizer.automatically, ev.buf)
      end,
      desc = "Colorize ANSI output from gdb / pwndbg in the debug console",
    })
  end

  require("features.dap.core.panels.highlight_groups").setup_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      require("features.dap.core.panels.highlight_groups").setup_highlights()
    end,
    desc = "Keep the debugger panel highlights defined across colorscheme changes",
  })

  require("features.dap.core.session_panels").setup(dap, group)

  require("features.dap.core.sessions.notifications").setup(dap)
  require("features.dap.core.sessions.console").setup(dap)
  require("features.dap.core.sessions.function_and_address_breakpoints").setup(dap)
  require("features.dap.core.sessions.all_stop_remote").setup(dap)
  require("features.dap.core.sessions.gdb_adapter").setup(dap)
  require("features.dap.core.panels.disassembly").setup()
  require("features.dap.core.commands").setup()

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      pcall(function()
        require("features.dap.core.sessions.target_session").shutdown()
      end)
    end,
    desc = "Never leave a debug adapter behind when Neovim exits",
  })

  local resize_timer

  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      if not context.has_panels() then
        return
      end

      -- Once the resizing stops: dragging an edge fires this for every cell.
      resize_timer = resize_timer or assert(vim.uv.new_timer())
      resize_timer:stop()
      resize_timer:start(
        100,
        0,
        vim.schedule_wrap(function()
          pcall(function()
            require("features.dap.core.panels.layout").apply()
          end)
        end)
      )
    end,
    desc = "Re-measure the debugger layout against the terminal's cell grid",
  })

  vim.api.nvim_create_autocmd({ "WinNew", "WinClosed" }, {
    group = group,
    callback = function()
      if not context.has_panels() then
        return
      end

      vim.schedule(function()
        pcall(function()
          require("features.dap.core.panels.layout").resize()
        end)
      end)
    end,
    desc = "Keep the side column's shares after another window reflows it",
  })

  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
    group = group,
    callback = function(ev)
      local ft = vim.bo[ev.buf].filetype

      if not require("features.dap.core.panels.buffers_and_windows").is_debug_ft(ft) then
        return
      end

      local win = vim.fn.bufwinid(ev.buf)

      if win == -1 then
        return
      end

      vim.wo[win].list = false
      vim.wo[win].number = false
      vim.wo[win].relativenumber = false
      vim.wo[win].signcolumn = "no"
      vim.wo[win].wrap = false
      if ft:match("^dbg%-") then
        vim.schedule(function()
          pcall(function()
            require("features.dap.core.panels.buffers_and_windows").enforce_unique(ev.buf)
          end)
        end)
      end
    end,
    desc = "Keep listchars and gutters out of the debugger panels, one window per panel",
  })
end

return M
