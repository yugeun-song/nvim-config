-- nvim-dap and this configuration's debugger: when it loads (the keys below) and with what. The setup itself is
-- lua/features/dap/core/init.lua, loaded with nvim-dap.
local function toggle_breakpoint()
  local dap = require("dap")

  if require("features.dap.core.sessions.session_profile").has_panels() then
    local ok, reason = require("features.dap.core.sessions.target_capabilities").supports("line_breakpoints")

    if not ok then
      require("features.dap.core.sessions.notifications").warn(reason .. " (<leader>dF)")

      return
    end
  end

  dap.toggle_breakpoint()
end

local function continue()
  require("features.dap.core.sessions.target_session").cont()
end

local function step_into()
  require("features.dap.core.sessions.target_session").step("into")
end

local function step_over()
  require("features.dap.core.sessions.target_session").step("over")
end

local function step_out()
  require("features.dap.core.sessions.target_session").step("out")
end

local function stop()
  require("features.dap.core.sessions.target_session").stop()
end

return {
  {
    "mason-org/mason.nvim",
    -- The LLDB adapter of the macOS and Windows configurations, and rustaceanvim's.
    opts = { ensure_installed = { "codelldb" } },
  },
  {
    "mfussenegger/nvim-dap",
    -- Its commands load it too (lua/features/dap/core/init.lua defines them).
    cmd = {
      "DbgBreak",
      "DbgBreakpoints",
      "DbgClose",
      "DbgControlFlow",
      "DbgInline",
      "DbgLayout",
      "DbgLayoutReset",
      "DbgLog",
      "DbgMappings",
      "DbgMemory",
      "DbgRegisters",
      "DbgSafeMem",
      "DbgState",
      "DbgTargets",
    },
    dependencies = {
      {
        "igorlfs/nvim-dap-view",
        opts = function()
          return require("features.dap.core").dap_view_options()
        end,
      },
      {
        "https://codeberg.org/Jorenar/nvim-dap-disasm.git",
        opts = {
          dapui_register = false,
          dapview_register = true,
          dapview = { keymap = "D", label = "Dis(D)", short_label = "Dis(D)" },
          -- GDB's DAP mishandles a negative instructionOffset (the window never
          -- contains the reference), so start at the program counter.
          ins_before_memref = 0,
          ins_after_memref = 40,
          columns = { "address", "instructionBytes", "instruction" },
        },
        -- Its view goes into nvim-dap-view. When that loads first (:Lazy load), it requires nvim-dap, whose
        -- dependency this is, and is still loading here: requiring it would loop, so the setup waits for it. A
        -- loaded module is a table; what require leaves while loading is not (LuaJIT's mark reads as a number).
        config = function(_, opts)
          local function setup()
            require("dap-view")
            require("dap-disasm").setup(opts)
          end

          if type(package.loaded["dap-view"]) == "table" then
            setup()
          else
            vim.schedule(setup)
          end
        end,
      },
    },
    keys = {
      {
        "<leader>db",
        toggle_breakpoint,
        desc = "Debug: toggle breakpoint",
      },
      {
        "<leader>dF",
        function()
          require("features.dap.core.sessions.function_and_address_breakpoints").prompt()
        end,
        desc = "Debug: break on a function name or address",
      },
      {
        "<leader>dg",
        function()
          require("features.dap.core.sessions.function_and_address_breakpoints").pick()
        end,
        desc = "Debug: list every breakpoint",
      },
      {
        "<leader>dB",
        function()
          vim.ui.input({ prompt = "Breakpoint condition: " }, function(cond)
            if cond then
              require("dap").set_breakpoint(cond)
            end
          end)
        end,
        desc = "Debug: conditional breakpoint",
      },
      {
        "<leader>dc",
        continue,
        desc = "Debug: run / continue (replays the last configuration)",
      },
      {
        "<leader>dn",
        function()
          require("features.dap.core.sessions.target_session").pick()
        end,
        desc = "Debug: new session, choose the configuration again",
      },
      {
        "<leader>ds",
        function()
          require("features.dap.core.sessions.target_session").open()
        end,
        desc = "Debug: session / target info",
      },
      {
        "<leader>dC",
        function()
          local dap = require("dap")
          local session = dap.session()

          if not (session and require("features.dap.core.sessions.session_profile").is_gdb(session)) then
            dap.run_to_cursor()

            return
          end

          if not session.stopped_thread_id then
            require("features.dap.core.sessions.notifications").info("Run to cursor needs the target stopped")

            return
          end

          local where

          if vim.bo.buftype == "" then
            where = { source = vim.api.nvim_buf_get_name(0), line = vim.api.nvim_win_get_cursor(0)[1] }
          elseif vim.bo.filetype == "dap-disassembly" then
            local addr = vim.api.nvim_get_current_line():match("^%s*(0x%x+)")

            where = addr and { address = addr }
          end

          if not where then
            require("features.dap.core.sessions.notifications").warn(
              "Run to cursor needs a source line or a disassembly address"
            )

            return
          end

          require("features.dap.core.sessions.function_and_address_breakpoints").run_to(session, where)
        end,
        desc = "Debug: run to cursor",
      },
      {
        "<leader>di",
        step_into,
        desc = "Debug: step into",
      },
      {
        "<leader>do",
        step_over,
        desc = "Debug: step over (next)",
      },
      {
        "<leader>dO",
        step_out,
        desc = "Debug: step out (finish)",
      },
      {
        "<leader>dj",
        function()
          require("dap").down()
        end,
        desc = "Debug: frame down",
      },
      {
        "<leader>dk",
        function()
          require("dap").up()
        end,
        desc = "Debug: frame up",
      },
      {
        "<leader>dl",
        function()
          require("dap").run_last()
        end,
        desc = "Debug: run last",
      },
      {
        "<leader>dP",
        function()
          require("dap").pause()
        end,
        desc = "Debug: pause",
      },
      {
        "<leader>dt",
        stop,
        desc = "Debug: stop (detach when attached)",
      },
      {
        "<leader>dT",
        function()
          local dap = require("dap")
          local session = dap.session()

          if not session then
            dap.terminate()

            return
          end

          require("features.dap.core.sessions.all_stop_remote").halt(session, function()
            dap.terminate()
          end)
        end,
        desc = "Debug: terminate (kills the guest)",
      },
      {
        "<leader>dr",
        function()
          require("dap").repl.toggle()
        end,
        desc = "Debug: toggle the debug console",
      },
      {
        "<leader>du",
        function()
          require("dap-view").toggle()
        end,
        desc = "Debug: toggle panel",
      },
      {
        "<leader>de",
        function()
          require("dap-view").hover()
        end,
        mode = { "n", "x" },
        desc = "Debug: evaluate",
      },
      {
        "<leader>dw",
        function()
          -- A panel has no expression under the cursor; ask for one there.
          local in_panel = require("features.dap.core.panels.buffers_and_windows").is_debug_ft(vim.bo.filetype)
            or vim.bo.buftype ~= ""

          local word = vim.fn.expand("<cexpr>")

          if in_panel or vim.trim(word) == "" then
            vim.ui.input({ prompt = "Watch expression: ", default = vim.trim(word) }, function(answer)
              if answer and vim.trim(answer) ~= "" then
                require("dap-view").add_expr(vim.trim(answer))
              end
            end)

            return
          end

          require("dap-view").add_expr()
        end,
        mode = { "n", "x" },
        desc = "Debug: add watch",
      },
      {
        "<leader>dR",
        function()
          require("features.dap.core.panels.registers").open()
        end,
        desc = "Debug: registers",
      },
      {
        "<leader>dm",
        function()
          require("features.dap.core.panels.memory").open()
        end,
        desc = "Debug: memory view",
      },
      {
        "<leader>dD",
        function()
          if require("features.dap.core.sessions.session_profile").block_if_managed("The disassembly view") then
            return
          end

          vim.cmd("DapDisasm")
        end,
        desc = "Debug: disassembly",
      },
      -- The function keys of VS Code and Visual Studio, beside the <leader>d keys.
      { "<F5>", continue, desc = "Debug: run / continue" },
      { "<S-F5>", stop, desc = "Debug: stop (detach when attached)" },
      { "<F9>", toggle_breakpoint, desc = "Debug: toggle breakpoint" },
      { "<F10>", step_over, desc = "Debug: step over" },
      { "<F11>", step_into, desc = "Debug: step into" },
      { "<S-F11>", step_out, desc = "Debug: step out" },
    },
    config = function()
      require("features.dap.core").setup()
    end,
  },
}
