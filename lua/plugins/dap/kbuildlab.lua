-- kbuildlab's QEMU guests, debugged through gdb (lua/features/dap/kbuildlab.lua).
-- The commands are made with the debugger's others (lua/features/dap/core/init.lua); these load it.
return {
  "mfussenegger/nvim-dap",
  cmd = { "DbgKbuildlab", "DbgKbuildlabEarly" },
  keys = {
    {
      "<leader>dq",
      function()
        require("features.dap.kbuildlab").start()
      end,
      desc = "Debug: attach a kbuildlab guest",
    },
    {
      "<leader>dQ",
      function()
        require("features.dap.kbuildlab").show_report()
      end,
      desc = "Debug: kbuildlab guests report",
    },
  },
}
