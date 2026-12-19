-- Language servers started from Mason's or PATH's program with fixed arguments, never a repository's. nvim-lspconfig
-- starts jsonls, cssls, html, yamlls and oxlint from <root>/node_modules/.bin when a repository ships one, which runs
-- that repository's program on opening a file. On Windows, npm-based servers resolve through node.exe directly instead
-- of cmd.exe wrappers, jdtls sanitizes its workspace folder name and JVM arguments, and julials refuses cmd.exe-unsafe
-- workspace paths and defaults SYMBOL_CACHE_DOWNLOAD=0.
local WIN = vim.fn.has("win32") == 1

local function npm_server_cmd(binary, extra_args)
  if not WIN then
    return vim.list_extend({ binary }, extra_args)
  end

  return function(dispatchers, config)
    local npm = require("features.util.windows.npm_launcher")
    local node = npm.resolve(vim.fn.exepath(binary))
    local argv = node and vim.list_extend({ node.node, node.script }, extra_args)
      or vim.list_extend({ binary }, extra_args)

    return vim.lsp.rpc.start(argv, dispatchers, {
      cwd = config.cmd_cwd,
      env = config.cmd_env,
      detached = config.detached,
    })
  end
end

local function jdtls_cmd(dispatchers, config)
  local name = "default"

  if config.root_dir then
    local folder = vim.fs.basename(config.root_dir)

    -- nvim-lspconfig's own name, the folder's, when it has nothing cmd.exe would read; else its letters and digits
    -- and a hash of the root as the file system spells it, so one folder is one workspace however it was reached.
    if folder:match("^[%w._-]+$") then
      name = folder
    else
      local real = vim.uv.fs_realpath(config.root_dir) or config.root_dir

      name = ("%s-%s"):format((folder:gsub("[^%w._-]", "_")), vim.fn.sha256(real):sub(1, 12))
    end
  end

  local data = vim.fs.joinpath(vim.fn.stdpath("cache"), "jdtls", "workspace", name)
  local cmd_args = WIN and require("features.util.windows.cmd_arguments") or nil

  if cmd_args and cmd_args.unsafe(data) then
    error(("jdtls is not started: its workspace %s holds a character cmd.exe would read as a command"):format(data))
  end

  local cmd = { "jdtls", "-data", data }

  -- As nvim-lspconfig passes them, refusing cmd.exe metacharacters on Windows.
  for arg in (os.getenv("JDTLS_JVM_ARGS") or ""):gmatch("%S+") do
    if cmd_args and cmd_args.unsafe(arg) then
      error("jdtls is not started: JDTLS_JVM_ARGS holds a character cmd.exe would read as a command")
    end

    cmd[#cmd + 1] = "--jvm-arg=" .. arg
  end

  return vim.lsp.rpc.start(cmd, dispatchers, {
    cwd = config.cmd_cwd,
    env = config.cmd_env,
    detached = config.detached,
  })
end

local function julials_cmd(dispatchers, config)
  local workspace_dir = config.root_dir
  local env_path = config.julia_env_path and vim.fn.expand(config.julia_env_path)

  if not env_path and workspace_dir then
    local function has(file)
      local st = vim.uv.fs_stat(vim.fs.joinpath(workspace_dir, file))

      return st ~= nil and st.type == "file"
    end

    if (has("Project.toml") and has("Manifest.toml")) or (has("JuliaProject.toml") and has("JuliaManifest.toml")) then
      env_path = workspace_dir
    end
  end

  if not env_path then
    local ok, res = pcall(function()
      return vim
        .system({
          "julia",
          "--startup-file=no",
          "--history-file=no",
          "-e",
          "using Pkg; print(dirname(Pkg.Types.Context().env.project_file))",
        }, { text = true, timeout = 10000 })
        :wait()
    end)

    if ok and res and res.code == 0 and type(res.stdout) == "string" and res.stdout ~= "" then
      env_path = vim.trim(res.stdout)
    end
  end

  if WIN and env_path and require("features.util.windows.cmd_arguments").unsafe(env_path) then
    error(("julials is not started: %s holds a character cmd.exe would read as a command"):format(env_path))
  end

  local cmd_env = vim.tbl_extend("keep", config.cmd_env or {}, {
    SYMBOL_SERVER = config.symbol_server,
    SYMBOL_CACHE_DOWNLOAD = config.symbol_cache_download == true and "1" or "0",
  })

  local argv = env_path and { "julia-lsp", env_path } or { "julia-lsp" }

  return vim.lsp.rpc.start(argv, dispatchers, {
    cwd = config.cmd_cwd,
    env = cmd_env,
    detached = config.detached,
  })
end

local FIXED = {
  awk_ls = { cmd = npm_server_cmd("awk-language-server", {}) },
  bashls = { cmd = npm_server_cmd("bash-language-server", { "start" }) },
  jsonls = { cmd = npm_server_cmd("vscode-json-language-server", { "--stdio" }) },
  cssls = { cmd = npm_server_cmd("vscode-css-language-server", { "--stdio" }) },
  html = { cmd = npm_server_cmd("vscode-html-language-server", { "--stdio" }) },
  yamlls = { cmd = npm_server_cmd("yaml-language-server", { "--stdio" }) },
  oxlint = { cmd = npm_server_cmd("oxlint", { "--lsp" }) },
  vtsls = { cmd = npm_server_cmd("vtsls", { "--stdio" }) },
  jdtls = { cmd = jdtls_cmd },
}

return {
  "neovim/nvim-lspconfig",
  -- Through vim.lsp.config, not opts.servers: which servers start stays LazyVim's and mason-lspconfig's to decide.
  -- julials uses opts.setup so mason-lspconfig's automatic_enable excludes it instead of overwriting cmd with an
  -- unguarded julia-lsp.cmd call and SYMBOL_CACHE_DOWNLOAD=1.
  opts = function(_, opts)
    for name, fixed in pairs(FIXED) do
      local server = (opts.servers or {})[name]

      -- A spec's own cmd is kept.
      if not (type(server) == "table" and server.cmd) then
        vim.lsp.config(name, fixed)
      end
    end

    opts.servers = opts.servers or {}
    opts.servers.julials = vim.tbl_deep_extend("force", { mason = false }, opts.servers.julials or {})
    opts.setup = opts.setup or {}
    opts.setup.julials = function(_, sopts)
      local merged = vim.tbl_deep_extend("force", { cmd = julials_cmd }, sopts)

      vim.lsp.config("julials", merged)
      if vim.fn.executable("julia-lsp") == 1 then
        vim.lsp.enable("julials")
      end

      return true
    end
  end,
}
