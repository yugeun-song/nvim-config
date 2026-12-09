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
        -- Microsoft's builds of the SDK send telemetry from `dotnet tool exec` and the server's restores.
        cmd_env = { DOTNET_CLI_TELEMETRY_OPTOUT = "1" },
        -- nvim-lspconfig's before_init runs the command with --version in Neovim's working directory and waits: about
        -- a second at each start, and a false error where that directory's global.json picks another SDK. The pinned
        -- server is newer than the 5.8.0 it checks for.
        before_init = function() end,
      })
    end,
  },
}
