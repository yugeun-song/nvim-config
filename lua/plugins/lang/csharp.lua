-- C#: Microsoft's Roslyn language server, which the .NET SDK runs with `dotnet tool exec`. The package lands in the
-- NuGet cache: nothing is installed globally, and PATH stays as it is.
local ROSLYN_PACKAGE = "roslyn-language-server@5.13.0-1.26514.10"
local NUGET_ORG = "https://api.nuget.org/v3/index.json"

return {
  {
    "nvim-treesitter/nvim-treesitter",
    opts = { ensure_installed = { "c_sharp" } },
  },
  {
    "neovim/nvim-lspconfig",
    opts = function(_, opts)
      opts.servers = opts.servers or {}
      opts.servers.roslyn_ls = vim.tbl_deep_extend("force", opts.servers.roslyn_ls or {}, {
        enabled = vim.fn.executable("dotnet") == 1,
        mason = false,
        -- nuget.org alone, and a working directory outside the project: an opened repository's NuGet.config could
        -- name another source for the package, and its global.json another SDK to run it.
        cmd = {
          "dotnet",
          "tool",
          "exec",
          "--yes",
          "--source",
          NUGET_ORG,
          ROSLYN_PACKAGE,
          "--",
          "--stdio",
          "--autoLoadProjects",
          "--telemetryLevel",
          "off",
        },
        cmd_cwd = vim.fn.stdpath("cache"),
        -- The server runs as a daemon that would stay 15 minutes after Neovim closes.
        cmd_env = { ROSLYN_LANGUAGE_SERVER_DAEMON_KEEPALIVE = "0" },
      })
    end,
  },
}
