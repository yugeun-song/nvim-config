-- Windows: nvim-treesitter updates a parser by renaming <lang>.so to <lang>.so<hrtime> and deleting that, but Windows
-- cannot delete a DLL a running Neovim has loaded, so the copy stays. An hrtime past 1e14 (about 28 hours of uptime)
-- prints as "2.96e+14", and nvim-treesitter then lists the copy as the language "<lang>.so2", which every :TSUpdate
-- fails to find. Each start deletes, in the background, the copies no Neovim holds any more.
local function remove_replaced_parsers()
  local dir = require("nvim-treesitter.config").get_install_dir("parser")

  vim.uv.fs_scandir(dir, function(err, handle)
    if err or not handle then
      return
    end

    while true do
      local name, kind = vim.uv.fs_scandir_next(handle)

      if not name then
        break
      end

      -- Only nvim-treesitter's renamed copies: a language name, ".so", then the hrtime it printed.
      if kind ~= "directory" and name:match("^[%w_]+%.so%d[%d%.e%+]*$") then
        -- One a running Neovim still holds stays until a later start.
        vim.uv.fs_unlink(dir .. "/" .. name, function() end)
      end
    end
  end)
end

-- nvim-treesitter copies a parser first and writes its revision file after. An installation cut off in between leaves a
-- parser without one, and from then on every update of all parsers fails on the missing file without a message: the
-- queries move on with the plugin, the parsers stay old, and highlighting fails. An empty file reads as an outdated
-- revision, so the update that is starting builds the parser again. nvim-treesitter fires User TSUpdate just before it
-- compares the revisions.
local function mark_parsers_without_revision()
  local config = require("nvim-treesitter.config")
  local known = require("nvim-treesitter.parsers")
  local dir = config.get_install_dir("parser-info")

  for _, lang in ipairs(config.get_installed("parsers")) do
    local file = vim.fs.joinpath(dir, lang .. ".revision")

    if known[lang] and not vim.uv.fs_stat(file) then
      vim.fn.writefile({}, file)
    end
  end
end

return {
  {
    "nvim-treesitter/nvim-treesitter",
    -- A function, not init: lazy.nvim keeps one init per plugin, and lua/plugins/lang/asm.lua has nvim-treesitter's.
    -- Each spec's opts function runs; the sweep is scheduled after LazyVim's setup has set the install directory.
    opts = function(_, opts)
      -- Parsers of the languages without a file in lua/plugins/lang/, which add their own. LazyVim installs its
      -- own list too (c, bash, lua, markdown, python, ...); the lists are joined.
      opts.ensure_installed = opts.ensure_installed or {}
      vim.list_extend(opts.ensure_installed, {
        "awk",
        "css",
        "dockerfile",
        "erlang",
        "git_config",
        "git_rebase",
        "gitattributes",
        "gitcommit",
        "java",
        "julia",
        "kconfig",
        "kotlin",
        "make",
      })

      vim.api.nvim_create_autocmd("User", {
        pattern = "TSUpdate",
        group = vim.api.nvim_create_augroup("treesitter_missing_revisions", { clear = true }),
        callback = mark_parsers_without_revision,
        desc = "Let a parser update repair parsers whose revision file is missing",
      })

      if vim.fn.has("win32") == 1 then
        vim.schedule(remove_replaced_parsers)
      end
    end,
  },
  {
    -- With the first file of a type it closes tags in (its config/plugin.lua lists them all), not with every file.
    "windwp/nvim-ts-autotag",
    event = function()
      return {}
    end,
    ft = {
      "astro",
      "blade",
      "dot",
      "elixir",
      "eruby",
      "glimmer",
      "handlebars",
      "hbs",
      "heex",
      "html",
      "htmlangular",
      "htmldjango",
      "javascript",
      "javascript.glimmer",
      "javascript.jsx",
      "javascriptreact",
      "liquid",
      "markdown",
      "ocaml.mlx",
      "php",
      "rescript",
      "rust",
      "svelte",
      "templ",
      "twig",
      "typescript",
      "typescript.glimmer",
      "typescript.tsx",
      "typescriptreact",
      "vento",
      "vue",
      "xml",
    },
  },
}
