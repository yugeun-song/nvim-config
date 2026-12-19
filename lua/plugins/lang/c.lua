-- C and C++: clangd, cscope and tags tuned for big trees, gf on #include, indentation from the project and
-- clang-format without autoformat, the C coding style where a project sets none (C, C++, CUDA), every #if branch on
-- request, and Visual Studio projects on Windows. The code lives in lua/features/lang/c/.
local c = require("features.lang.c")
local clang_format_by_ft = {}

-- clang-format formats every language of clangd: without an entry a format request would go to clangd, whose fallback
-- style (below) is not the C coding style.
for _, ft in ipairs(c.C_FAMILY) do
  clang_format_by_ft[ft] = { "clang_format" }
end

local specs = {
  {
    "nvim-treesitter/nvim-treesitter",
    opts = { ensure_installed = { "c", "cpp" } },
  },
  {
    "mason-org/mason.nvim",
    opts = { ensure_installed = { "clangd", "clang-format" } },
  },
  {
    "neovim/nvim-lspconfig",
    opts = function(_, opts)
      local clangd = require("features.lang.c.clangd")
      local tmp = clangd.private_tmp()

      opts.servers = opts.servers or {}
      opts.servers.clangd = vim.tbl_deep_extend("force", opts.servers.clangd or {}, {
        -- Not through Mason: its clangd exists only for x64 Linux (glibc), x64 Windows and macOS; PATH serves the rest.
        mason = false,
        cmd = {
          "clangd",
          "--background-index",
          "--clang-tidy",
          "--completion-style=detailed",
          "--header-insertion=never",
          -- What clangd formats and writes (code actions, fixes) where no .clang-format is found. It takes only a
          -- predefined style, not the C coding style itself (lua/features/lang/c/coding_style.lua), which clang-format
          -- applies; WebKit is the nearest: 4 spaces, function braces alone, no column limit ({ 1 } spaced). One
          -- clangd serves Objective-C too, whose edits it writes in WebKit as well, while clang-format formats it
          -- LLVM: a second clangd for it would index a mixed project twice.
          "--fallback-style=WebKit",
          -- Preambles on disk: a kernel preamble is 10-15 MB per open file, and seven
          -- trees open at once filled a 16 GB machine.
          "--pch-storage=disk",
          -- Unindexed trees yield to editing; an index built ahead of time skips the wait.
          "--background-index-priority=background",
          -- Bound the answers that can blow up on kernel-sized symbol sets.
          "--limit-results=200",
          "--limit-references=2000",
          -- Neovim logs server stderr at ERROR; clangd's info lines grew lsp.log past 100 MB.
          "--log=error",
          "-j=" .. vim.uv.available_parallelism(),
        },
        cmd_env = { TMPDIR = tmp, TMP = tmp, TEMP = tmp },
      })

      local init_options = opts.servers.clangd.init_options or {}
      local fallback_flags = require("features.lang.c.coding_style").CLANGD_FALLBACK_FLAGS

      init_options.fallbackFlags = vim.iter({ init_options.fallbackFlags or {}, fallback_flags }):flatten():totable()
      opts.servers.clangd.init_options = init_options

      if vim.fn.has("win32") == 1 then
        local flag = clangd.query_driver()

        if flag then
          table.insert(opts.servers.clangd.cmd, flag)
        end

        opts.servers.clangd.before_init = clangd.with_native_build_commands(opts.servers.clangd.before_init)
      end
    end,
  },
  {
    "stevearc/conform.nvim",
    opts = {
      formatters_by_ft = clang_format_by_ft,
      formatters = {
        clang_format = {
          -- The project's .clang-format, else the C coding style; Objective-C keeps clang-format's defaults (LLVM).
          prepend_args = function(_, ctx)
            local style = require("features.lang.c.coding_style")

            if style.clang_format_file(ctx.dirname) or not vim.list_contains(c.STYLED, vim.bo[ctx.buf].filetype) then
              return {}
            end

            return { "--style=" .. style.clang_format_style(ctx.buf) }
          end,
        },
      },
    },
  },
  {
    "dhananjaylatkar/cscope_maps.nvim",
    dependencies = { "nvim-telescope/telescope.nvim" },
    -- Its commands and keys load it, and so does gd in assembler asking for cscope's answers (require loads it).
    cmd = { "Cs", "Cscope", "Cstag" },
    keys = {
      {
        "<leader>is",
        function()
          require("cscope").find("s", vim.fn.expand("<cword>"))
        end,
        desc = "Cscope: Find Symbol",
      },
      {
        "<leader>ig",
        function()
          require("cscope").find("g", vim.fn.expand("<cword>"))
        end,
        desc = "Cscope: Find Global Def",
      },
      {
        "<leader>ic",
        function()
          require("cscope").find("c", vim.fn.expand("<cword>"))
        end,
        desc = "Cscope: Find Callers",
      },
      {
        "<leader>id",
        function()
          require("cscope").find("d", vim.fn.expand("<cword>"))
        end,
        desc = "Cscope: Find Callees",
      },
      {
        "<leader>it",
        function()
          require("cscope").find("t", vim.fn.expand("<cword>"))
        end,
        desc = "Cscope: Find Text",
      },
      {
        "<leader>ie",
        function()
          require("cscope").find("e", vim.fn.expand("<cword>"))
        end,
        desc = "Cscope: Find Egrep",
      },
      {
        "<leader>if",
        function()
          require("cscope").find("f", vim.fn.expand("<cfile>"))
        end,
        desc = "Cscope: Find File",
      },
      {
        "<leader>ii",
        function()
          require("cscope").find("i", vim.fn.expand("<cfile>"))
        end,
        desc = "Cscope: Find Includes",
      },
      {
        "<leader>ia",
        function()
          require("cscope").find("a", vim.fn.expand("<cword>"))
        end,
        desc = "Cscope: Find Assignments",
      },
    },
    opts = {
      disable_maps = true,
      cscope = {
        db_file = {},
        picker = "telescope",
        tag = {
          keymap = false,
        },
      },
    },
    config = function(_, opts)
      require("cscope_maps").setup(opts)
      require("features.util.telescope_exact").guard_cscope()

      local cscope = require("cscope")
      local get_result = cscope.get_result

      ---@diagnostic disable-next-line: duplicate-set-field
      cscope.get_result = function(op_n, op_s, symbol, hide_log)
        local navigation = require("features.lang.asm.definition_navigation")
        local database = navigation.cscope_database()

        vim.g.cscope_maps_db_file = database and database .. "::@" or nil

        local rc, hits = get_result(op_n, op_s, symbol, hide_log)

        if op_s ~= "g" or not hits then
          return rc, hits
        end

        local kept = navigation.real_definitions(hits, symbol)

        return rc, #kept > 0 and kept or hits
      end

      -- Upstream cscope.tag_get_info() passes tag.cmd and tag.filename directly to `rg -n <filter> <file>` without
      -- `--`, so a hostile tags file can inject rg options such as `--pre=<cmd>` or trigger SMB access via UNC paths.
      ---@diagnostic disable-next-line: duplicate-set-field
      cscope.tag_get_info = function(tag)
        if type(tag) ~= "table" or type(tag.filename) ~= "string" or type(tag.cmd) ~= "string" then
          return {}
        end

        local filename = tag.filename

        if filename == "" or filename:sub(1, 1) == "-" then
          return {}
        end

        if vim.fn.has("win32") == 1 and filename:match("^[/\\][/\\]") then
          return {}
        end

        local bin = ""

        if vim.fn.executable("rg") == 1 then
          bin = "rg"
        elseif vim.fn.executable("grep") == 1 then
          bin = "grep"
        end

        if bin == "" then
          return {}
        end

        local filter = tag.cmd:gsub("^/", ""):gsub("/$", ""):gsub("[\\~?*|{\\[()%-%.%+]", function(x)
          return "\\" .. x
        end)

        local proc = vim
          .system({ bin, "-n", "--", filter, filename }, {
            text = true,
            env = bin == "rg" and { RIPGREP_CONFIG_PATH = "" } or nil,
          })
          :wait()

        if proc.code ~= 0 or type(proc.stdout) ~= "string" then
          return {}
        end

        local res = {}

        for _, line in ipairs(vim.split(proc.stdout, "\n", { plain = true })) do
          local lnum, text = line:match("^(%d+):(.*)$")

          if lnum then
            res[#res + 1] = { lnum = lnum, text = text }
          end
        end

        return res
      end
    end,
  },
  {
    -- Indentation, gf on #include and tags over the language server's tagfunc, with the first buffer they serve
    -- (lua/features/lang/c/init.lua).
    "c_and_cpp",
    virtual = true,
    ft = require("features.lang.c").FILETYPES,
    config = function()
      require("features.lang.c").setup()
    end,
  },
  {
    "all_ifdef_branches",
    virtual = true,
    -- With the first C-family buffer: its state-file watcher has nothing to do before one.
    ft = require("features.lang.c.all_ifdef_branches.filetypes"),
    config = function()
      local ifdef_all = require("features.lang.c.all_ifdef_branches")

      ifdef_all.setup()
      Snacks.toggle({
        name = "All #if Branches",
        get = function()
          return ifdef_all.enabled
        end,
        set = ifdef_all.set,
      }):map("<leader>uB")
    end,
  },
}

-- Windows only: compile_commands.json from a Visual Studio project, rebuilt when it falls behind
-- (lua/features/lang/c/msvc_toolchain/compile_database.lua).
if vim.fn.has("win32") == 1 then
  specs[#specs + 1] = {
    "msvc_compile_database",
    virtual = true,
    cmd = "MsvcCompileDb",
    ft = { "c", "cpp", "cuda" },
    config = function()
      local db = require("features.lang.c.msvc_toolchain.compile_database")
      local group = vim.api.nvim_create_augroup("msvc_compile_database", { clear = true })

      vim.api.nvim_create_user_command("MsvcCompileDb", function(args)
        db.generate({ configuration = args.fargs[1], platform = args.fargs[2] })
      end, {
        nargs = "*",
        -- The solution's own configurations and platforms, as its last database found them.
        complete = function(lead, line)
          return vim.tbl_filter(function(name)
            return vim.startswith(name:lower(), lead:lower())
          end, db.complete(line))
        end,
        desc = "compile_commands.json from the nearest .sln, .slnx or .vcxproj: MsvcCompileDb [Configuration] [Platform]",
      })

      vim.api.nvim_create_autocmd("FileType", {
        group = group,
        pattern = { "c", "cpp", "cuda" },
        callback = function(ev)
          db.ensure(ev.buf)
        end,
      })

      vim.api.nvim_create_autocmd("BufWritePost", {
        group = group,
        pattern = { "*.sln", "*.slnx", "*.vcxproj", "*.props", "*.targets" },
        callback = db.forget,
      })

      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        local ft = vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype

        if ft == "c" or ft == "cpp" or ft == "cuda" then
          db.ensure(buf)
        end
      end
    end,
  }
end

return specs
