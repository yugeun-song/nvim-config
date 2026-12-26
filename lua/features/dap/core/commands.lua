-- The :Dbg commands (docs/features/dap.md lists them).
local M = {}

function M.setup()
  local context = require("features.dap.core.sessions.session_profile")

  vim.api.nvim_create_user_command("DbgBreak", function(o)
    if o.args ~= "" then
      require("features.dap.core.sessions.function_and_address_breakpoints").toggle(o.args)
    else
      require("features.dap.core.sessions.function_and_address_breakpoints").prompt()
    end
  end, { nargs = "?", desc = "Break on a function name or 0xADDRESS" })

  vim.api.nvim_create_user_command("DbgInline", function(o)
    if context.block_unless_gdb_session("Inline values") then
      return
    end

    local mode = o.args

    require("features.dap.core.panels.inline_values").toggle(mode == "" and nil or mode == "on")
  end, {
    nargs = "?",
    complete = function()
      return { "on", "off" }
    end,
    desc = "Show variable values where they are used, not only where they are declared",
  })

  vim.api.nvim_create_user_command("DbgClose", function()
    if context.block_if_managed_session("The debugger layout") then
      return
    end

    require("features.dap.core.panels.layout").leave()
  end, { desc = "Close every debugger window and restore the previous layout" })

  vim.api.nvim_create_user_command("DbgBreakpoints", function()
    require("features.dap.core.sessions.function_and_address_breakpoints").pick()
  end, { desc = "List every breakpoint the debugger will stop on" })

  vim.api.nvim_create_user_command("DbgState", function()
    if context.block_if_managed_session("This report") then
      return
    end

    local state = require("features.dap.core.sessions.target_capabilities").state()

    if not state then
      require("features.dap.core.sessions.notifications").info("No debug session is running")

      return
    end

    local lines = {}

    for _, feature in ipairs({
      "line_breakpoints",
      "source_stepping",
      "function_breakpoints",
      "instruction_breakpoints",
      "disassembly",
      "qemu_monitor",
    }) do
      local ok, reason = require("features.dap.core.sessions.target_capabilities").supports(feature)

      lines[#lines + 1] = ("%-24s %s%s"):format(feature, ok and "yes" or "no", reason and ("  " .. reason) or "")
    end

    require("features.dap.core.sessions.notifications").info(
      ("%s / %s / %s / debug info: %s\n%s"):format(
        state.backend,
        state.request,
        state.kind,
        state.debug_info,
        table.concat(lines, "\n")
      )
    )
  end, { desc = "Report what this session supports and why" })

  vim.api.nvim_create_user_command("DbgTargets", function()
    require("features.dap.kbuildlab").show_report()
  end, { desc = "Report the guests kbuildlab sees on this machine" })

  vim.api.nvim_create_user_command("DbgKbuildlab", function()
    require("features.dap.kbuildlab").start()
  end, { desc = "Pick a kbuildlab guest and attach the debugger" })

  vim.api.nvim_create_user_command("DbgKbuildlabEarly", function()
    require("features.dap.kbuildlab").start({ kgdb_auto = true })
  end, { desc = "Attach to a kbuildlab guest with the early-boot machinery armed (GDBTOOLS_AUTO=1)" })

  vim.api.nvim_create_user_command("DbgLog", function()
    require("features.dap.core.sessions.notifications").show_log()
  end, { desc = "Everything the debugger reported, including messages that scrolled past" })

  vim.api.nvim_create_user_command("DbgLayoutReset", function()
    if context.block_if_managed_session("The debugger layout") then
      return
    end

    require("features.dap.core.panels.layout").rebuild()
  end, { desc = "Rebuild the debugger windows, leaving the session and breakpoints alone" })

  vim.api.nvim_create_user_command("DbgControlFlow", function()
    require("features.dap.core.panels.control_flow_graph").toggle_in_editor()
  end, { desc = "Show the control flow in the source window, and the source again on a second call" })

  vim.api.nvim_create_user_command("DbgMemory", function(o)
    require("features.dap.core.panels.memory").open(o.args)
  end, { nargs = "?", desc = "Open the DAP-driven memory view" })

  vim.api.nvim_create_user_command("DbgSafeMem", function(o)
    if context.block_if_managed_session("The memory read guard") then
      return
    end

    local mode = o.args ~= "" and o.args or "auto"

    if mode ~= "on" and mode ~= "off" and mode ~= "auto" then
      require("features.dap.core.sessions.notifications").error("DbgSafeMem takes on, off or auto")

      return
    end

    require("features.dap.qemu.monitor").mode = mode
    require("features.dap.qemu.monitor").invalidate()
    require("features.dap.core.sessions.notifications").info("Memory read guard: " .. mode)
  end, {
    nargs = "?",
    complete = function()
      return { "on", "off", "auto" }
    end,
    desc = "Guard memory reads against QEMU device-region dispatch",
  })

  vim.api.nvim_create_user_command("DbgMappings", function()
    require("features.dap.core.panels.memory_mappings").open()
  end, { desc = "Show the target memory map" })

  vim.api.nvim_create_user_command("DbgLayout", function(o)
    if context.block_if_managed_session("The debugger layout") then
      return
    end

    local layout = require("features.dap.core.panels.layout")

    if o.args ~= "" then
      layout.preset = o.args
    end

    layout.apply()
    require("features.dap.core.sessions.notifications").info("Layout " .. layout.preset .. ": " .. layout.describe())
  end, {
    nargs = "?",
    complete = function()
      return { "auto", "wide", "compact" }
    end,
    desc = "Switch the debugger window layout",
  })

  vim.api.nvim_create_user_command("DbgRegisters", function()
    require("features.dap.core.panels.registers").open()
  end, { desc = "Open the DAP-driven register view" })
end

return M
