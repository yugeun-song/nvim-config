-- What the debugger's windows do as a session starts, stops and ends: which panels are refreshed, the layout, the winbar,
-- and the watchdog of a kbuildlab guest's gdbstub.
local M = {}

function M.setup(dap, group)
  local context = require("features.dap.core.sessions.session_profile")

  local function gdb_session_running()
    for _, s in pairs(dap.sessions() or {}) do
      if context.has_panels(s) then
        return true
      end
    end

    return false
  end

  -- Paint from the stackTrace response, not the stopped event: before it
  -- lands, `current_frame` is the previous stop's.
  local awaiting = {}

  local PANELS = {
    registers = function()
      require("features.dap.core.panels.registers").render()
    end,
    watch = function()
      require("features.dap.core.panels.watch_expressions").probe()
    end,
    memory = function()
      require("features.dap.core.panels.memory").on_stopped()
    end,
    session = function()
      require("features.dap.core.sessions.target_session").probe()
    end,
    mappings = function()
      require("features.dap.core.panels.memory_mappings").probe()
    end,
    cfg = function()
      require("features.dap.core.panels.control_flow_graph").probe()
    end,
  }

  local LLDB_PANELS = { registers = true, memory = true }

  local function allowed(key, session)
    return not context.is_lldb(session) or LLDB_PANELS[key] == true
  end

  local dirty = {}

  local function refresh_panels(session)
    local panel = require("features.dap.core.panels.buffers_and_windows")

    for key, refresh in pairs(PANELS) do
      if not allowed(key, session) then
        dirty[key] = nil
      elseif panel.visible(key) then
        dirty[key] = nil
        pcall(refresh)
      else
        dirty[key] = true
      end
    end
  end

  -- By buffer, not by name: the control-flow graph's buffer is renamed for the tabline.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function(ev)
      local key = require("features.dap.core.panels.buffers_and_windows").key_of(ev.buf)
      local session = dap.session()

      -- A running target has nothing to show; the next stop refreshes it.
      if key and dirty[key] and session and session.stopped_thread_id and allowed(key, session) then
        dirty[key] = nil
        vim.schedule(function()
          pcall(PANELS[key])
        end)
      end
    end,
    desc = "Refresh a debugger panel that missed stops while hidden",
  })

  local function paint(session)
    if dap.session() ~= session then
      return
    end

    if not context.has_panels(session) then
      return
    end

    refresh_panels(session)
    pcall(function()
      require("features.dap.core.panels.layout").resize()
      if not require("features.dap.core.sessions.console").has_source(session.current_frame) then
        pcall(vim.fn.sign_unplace, session.sign_group)
        require("features.dap.core.panels.layout").show_disassembly()
      end
    end)

    -- nvim-dap-disasm only redraws on the scopes response while on screen;
    -- ask it directly once the window is settled.
    vim.schedule(function()
      pcall(function()
        require("dap-disasm").refresh()
      end)

      -- A fallback when no disassemble request follows (nothing new to fetch); the listener below marks as soon
      -- as the instructions are in, however slow the target.
      vim.defer_fn(function()
        pcall(function()
          require("features.dap.core.panels.disassembly").mark(session)
        end)
      end, 250)
    end)
  end

  -- nvim-dap-disasm replaces its whole buffer on each answer, which drops the marks: drawn again after it.
  dap.listeners.after.disassemble["dbg_pc"] = function(session)
    vim.schedule(function()
      pcall(function()
        require("features.dap.core.panels.disassembly").mark(session, { keep_cursor = true })
      end)
    end)
  end

  -- Winbar follows the active session's profile; the gdb-only painting
  -- below stays gated.
  dap.listeners.after.event_stopped["dbg_winbar"] = function(session)
    if require("dap").session() == session then
      pcall(function()
        context.apply_winbar(session)
      end)
    end
  end

  dap.listeners.after.event_stopped["dbg_panels"] = function(session, body)
    if not context.has_panels(session) then
      return
    end

    pcall(function()
      require("features.dap.core.panels.registers").mark_stop()
    end)

    -- dbg.session.focus continues this thread.
    if body and body.threadId then
      session["dbg_stopped_thread"] = body.threadId
    end

    awaiting[session.id] = true
  end

  dap.listeners.after.stackTrace["dbg_panels"] = function(session, err, _, payload)
    if not context.has_panels(session) then
      return
    end

    if not awaiting[session.id] then
      return
    end

    if payload and payload.startFrame and payload.startFrame > 0 then
      return
    end

    awaiting[session.id] = nil
    if not err then
      -- Back to frame 0 before anything reads it, or the panels describe the caller.
      pcall(function()
        require("features.dap.core.sessions.console").realign(session)
      end)
    end

    vim.schedule(function()
      paint(session)
    end)
  end

  local function snapshot_layout(session)
    if not context.has_panels(session) then
      return
    end

    pcall(function()
      require("features.dap.core.panels.layout").snapshot()
    end)
  end

  dap.listeners.after.initialize["dbg_panels"] = snapshot_layout
  dap.listeners.before.event_initialized["dbg_panels"] = snapshot_layout

  dap.listeners.after.event_initialized["dbg_panels"] = function(session)
    pcall(function()
      -- GDB's DAP mishandles a negative instructionOffset and codelldb rejects the -0 a zero one encodes to,
      -- so only gdb starts the disassembly at the pc.
      require("dap-disasm").set_memref(nil, context.is_gdb(session) and -1 or 16)
    end)

    pcall(function()
      context.apply_winbar(session)
      require("features.dap.core.sessions.target_capabilities").invalidate(session)
      require("features.dap.core.sessions.target_session").remember(session.config)
      if not context.has_panels(session) then
        -- DbgLayout may have built the panels with no session up.
        if not gdb_session_running() then
          require("features.dap.core.panels.layout").drop_panels()
        end

        return
      end

      require("features.dap.core.panels.layout").enter()
      if context.is_gdb(session) then
        require("features.dap.kbuildlab").after_attach(session)
      end
    end)
  end

  -- Ending a session leaves the windows as they were, to be read;
  -- :DbgClose and <leader>du are explicit.
  local function teardown(session)
    pcall(function()
      require("features.dap.core.sessions.target_capabilities").invalidate(session)
      require("features.dap.kbuildlab").stop_watchdog(session)
    end)
  end

  -- Losing the gdbstub does not terminate the DAP session, so say so.
  dap.listeners.after.event_initialized["dbg_watchdog"] = function(session)
    if not context.is_kbuildlab(session) then
      return
    end

    pcall(function()
      require("features.dap.core.sessions.gdbstub_watchdog").start(session)
    end)
  end

  dap.listeners.after.event_output["dbg_watchdog"] = function(session, body)
    pcall(function()
      require("features.dap.core.sessions.gdbstub_watchdog").saw_text(body and body.output, session)
    end)
  end

  dap.listeners.after.event_terminated["dbg_watchdog"] = function(session)
    pcall(function()
      require("features.dap.core.sessions.gdbstub_watchdog").stop(session)
    end)
  end

  dap.listeners.after.disconnect["dbg_watchdog"] = function(session)
    pcall(function()
      require("features.dap.core.sessions.gdbstub_watchdog").stop(session)
    end)
  end

  dap.listeners.after.event_terminated["dbg_panels"] = teardown
  dap.listeners.after.disconnect["dbg_panels"] = teardown

  dap.listeners.after.event_terminated["dbg_inline"] = function()
    pcall(function()
      require("features.dap.core.panels.inline_values").clear()
    end)
  end
end

return M
