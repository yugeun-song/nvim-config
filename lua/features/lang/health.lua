-- :checkhealth features.lang. Tree-sitter parsers are the ones the merged configuration asks for.
local status = require("features.util.feature_status")

local M = {}

local function c_family()
  vim.health.start("C, C++, CUDA and assembly")
  status.programs("C and C++ language server", { "clangd" }, { ":MasonInstall clangd" })

  if status.find("clangd") then
    status.available("All #if branches (<leader>uB)", "clangd's inactive regions")
  else
    status.blocked("All #if branches (<leader>uB)", "needs clangd")
  end

  status.programs("C and C++ navigation", { "cscope", "ctags" })

  if vim.fn.has("win32") == 1 then
    local flag = require("features.lang.c.clangd").query_driver()

    if flag then
      status.available("MinGW targets in clangd", flag)
    else
      vim.health.info(
        "MinGW targets in clangd: off; vim.g.clangd_query_driver = true lets clangd ask the gcc and clang on PATH, "
          .. "with a database's own -specs (trusted projects only)"
      )
    end
  end

  local style = require("features.lang.c.coding_style")
  local major = style.clang_format_major()
  local feature = "C coding style where a project sets none (<leader>cf)"
  local advice = { ":MasonInstall clang-format" }

  if major and major >= style.CLANG_FORMAT_MAJOR then
    status.available(feature, ("clang-format %d"):format(major))
  elseif status.find("clang-format") then
    local reason = ("clang-format %s; the style needs %d or later"):format(major or "?", style.CLANG_FORMAT_MAJOR)

    status.blocked(feature, reason, advice)
  else
    status.blocked(feature, "missing clang-format", advice)
  end

  local cuda = require("features.lang.cuda").toolkit()

  if cuda then
    status.available("CUDA in clangd", cuda .. "; an nvcc compile command is read as clang's")
  else
    status.blocked("CUDA in clangd", "no toolkit in CUDA_PATH or beside nvcc; clangd looks only in its own places", {
      "install the CUDA toolkit, or set CUDA_PATH",
    })
  end

  if status.parser("asm") then
    status.available("Assembly highlighting, inline asm and PTX in C/C++/CUDA")
  else
    status.blocked("Assembly highlighting", "no tree-sitter parser for asm", { ":TSInstall asm" })
  end

  -- Each one found adds its answers; the buffer and its tags need none.
  local sources = { "the buffer", "tags" }

  for _, program in ipairs({ "clangd", "cscope", "global", "rg" }) do
    sources[#sources + 1] = status.find(program) and program or nil
  end

  status.available("gd, gr and K in assembler and inline assembly", table.concat(sources, ", "))

  if not status.WINDOWS then
    status.unsupported("MSVC environment and Visual Studio compile databases", "they are Visual Studio's")

    return
  end

  local msvc = require("features.lang.c.msvc_toolchain.developer_environment").read()
  local tools_dir = vim.env.VCToolsInstallDir

  if msvc and msvc.off then
    vim.health.info("MSVC environment: off (<leader>uX turns it on)")
  elseif tools_dir and tools_dir ~= "" then
    status.available("MSVC environment", ("%s, cl %s"):format(tools_dir, vim.fn.exepath("cl")))
  elseif msvc and msvc.none then
    status.blocked("MSVC environment", "no Visual Studio with the MSVC tools (C++ desktop workload) found")
  else
    status.blocked("MSVC environment", "not captured yet; it is, in the background, at the next start")
  end

  local msbuild = require("features.lang.c.msvc_toolchain.compile_database").msbuild_location()

  if msbuild then
    status.available("Visual Studio compile databases (:MsvcCompileDb)", msbuild)
  else
    status.blocked("Visual Studio compile databases (:MsvcCompileDb)", "no MSBuild found through vswhere")
  end
end

-- `dotnet tool exec`, which starts the C# server, came with the .NET 10 SDK.
local CSHARP_SDK_MAJOR = 10

-- The newest .NET SDK's major version. The host looks for SDKs where the working directory's global.json points
-- (sdk.paths), so the query runs from the cache directory, as the C# server does.
local function dotnet_sdk_major()
  if vim.fn.executable("dotnet") ~= 1 then
    return nil
  end

  local ok, res = pcall(function()
    return vim.system({ "dotnet", "--list-sdks" }, { text = true, cwd = vim.fn.stdpath("cache") }):wait(5000)
  end)

  if not ok or res.code ~= 0 then
    return nil
  end

  local newest

  for line in (res.stdout or ""):gmatch("[^\n]+") do
    local major = tonumber(line:match("^(%d+)%."))

    if major and (not newest or major > newest) then
      newest = major
    end
  end

  return newest
end

local function csharp()
  local feature = "C# language server (Roslyn)"
  local advice = { ("the distribution's .NET SDK %d or later (Arch: dotnet-sdk)"):format(CSHARP_SDK_MAJOR) }
  local major = dotnet_sdk_major()

  if major and major >= CSHARP_SDK_MAJOR then
    status.available(feature, (".NET SDK %d"):format(major))
  elseif status.find("dotnet") then
    local found = major and (".NET SDK %d"):format(major) or "no .NET SDK"

    status.blocked(feature, ("%s; it needs %d or later"):format(found, CSHARP_SDK_MAJOR), advice)
  else
    status.blocked(feature, "missing dotnet", advice)
  end
end

local function other_languages()
  vim.health.start("Other languages")
  status.programs("Common Lisp REPL", { "sbcl" })

  local alive_lsp = require("features.lang.lisp.alive_lsp")
  local server = "Common Lisp language server (alive-lsp)"

  if alive_lsp.ready() then
    status.available(server, alive_lsp.directory())
  elseif not status.find("sbcl") then
    status.blocked(server, "missing sbcl")
  else
    status.blocked(server, "no ocicl.csv in " .. alive_lsp.directory(), { "docs/features/lang.md#common-lisp" })
  end

  status.programs("Common Lisp lint", { "ocicl" })
  status.programs("Racket REPL", { "racket" })
  require("features.lang.haskell").add_to_path()
  status.programs(
    "Haskell",
    { "ghc", "cabal", { "haskell-language-server-wrapper", "haskell-language-server" } },
    { "https://www.haskell.org/ghcup/" }
  )

  status.programs("Haskell lint", { "hlint" }, { "https://github.com/ndmitchell/hlint" })
  require("features.lang.lean").add_to_path()
  status.programs("Lean 4", { "lean", "lake" }, { "https://github.com/leanprover/elan" })
  require("features.lang.blood.toolchain").add_to_path()
  status.programs("Blood", { "blood" }, { "https://blood-lang.org" })
  status.programs("Python lint and format", { "ruff" })
  pcall(require, "mason")
  status.programs("Ruby REPL", { "irb" }, { "the distribution's irb (Arch: ruby-irb)" })
  -- ruby-lsp requires Bundler even when it reads no Gemfile.
  status.programs("Ruby language server", { "ruby-lsp", "bundle" }, {
    ":MasonInstall ruby-lsp",
    "the distribution's Bundler (Arch: ruby-bundler)",
  })

  if vim.fn.has("win32") == 1 then
    status.unsupported(
      "Ruby debugger",
      "rdbg serves a Unix socket, which Neovim reaches only as a named pipe here, or TCP without authentication"
    )
  else
    status.programs("Ruby debugger", { "rdbg" }, { ":MasonInstall rdbg" })
  end

  csharp()
end

local function parsers()
  vim.health.start("Tree-sitter parsers")

  local wanted = status.plugin_options("nvim-treesitter").ensure_installed or {}
  local seen, missing = {}, {}

  for _, lang in ipairs(type(wanted) == "table" and wanted or {}) do
    if not seen[lang] then
      seen[lang] = true
      if not status.parser(lang) then
        missing[#missing + 1] = lang
      end
    end
  end

  table.sort(missing)
  if #missing == 0 then
    status.available(("all %d the configuration asks for"):format(vim.tbl_count(seen)))
  else
    status.blocked(("%d not installed"):format(#missing), table.concat(missing, ", "), {
      ":TSInstall " .. table.concat(missing, " "),
    })
  end

  status.programs("Parser builds", { "tree-sitter", { "cc", "gcc", "clang", "cl" }, "curl", "tar" })
end

function M.check()
  c_family()
  other_languages()
  parsers()
end

return M
