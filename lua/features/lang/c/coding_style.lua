-- The C coding style where a project sets none, in C-family buffers. styles/c_family/ holds it: .clang-format is
-- clang-format's style and the indentation (indentation.lua), .editorconfig what the editor does besides, with the text
-- past its line length tinted (lua/features/editor/text_overflow.lua). clangd's warnings for a file without a compile
-- command are below.
local M = {}

local REPOSITORY = vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)):match("^(.*)/lua/")
  or vim.fs.normalize(vim.fn.stdpath("config"))

local STYLE_DIRECTORY = vim.fs.joinpath(REPOSITORY, "styles", "c_family")
local EDITORCONFIG_FILE = vim.fs.joinpath(STYLE_DIRECTORY, ".editorconfig")

M.CLANG_FORMAT_FILE = vim.fs.joinpath(STYLE_DIRECTORY, ".clang-format")

-- The oldest clang-format that reads every key of CLANG_FORMAT_FILE.
M.CLANG_FORMAT_MAJOR = 17

-- The style's warnings for a file with no compile command. clangd reads such a .h as Objective-C++, so the constructs
-- of C99 and C11 are not flagged as extensions there, and -std=gnu11, an error there and in C++, is left out.
-- -pedantic calls clangd's preamble (leading #include lines alone) an empty translation unit if they declare nothing.
M.CLANGD_FALLBACK_FLAGS = {
  "-Wall",
  "-Wextra",
  "-pedantic",
  "-Wshadow",
  "-Wformat",
  "-Werror=format-security",
  "-Wno-unused-parameter",
  "-Wno-language-extension-token",
  "-Wno-c99-extensions",
  "-Wno-c11-extensions",
  "-Wno-c++20-designator",
  "-Wno-empty-translation-unit",
}

function M.clang_format_file(dir)
  return require("features.util.upward_file").nearest({ ".clang-format", "_clang-format" }, dir)
end

-- clang-format's --style for a buffer without a .clang-format. It takes a file or keys, not both: a buffer indented
-- otherwise (a project's .editorconfig) gets a copy of the file with its own indentation, which goes with Neovim's
-- temporary directory.
function M.clang_format_style(buf)
  local bo = vim.bo[buf]
  local indent = bo.shiftwidth > 0 and bo.shiftwidth or bo.tabstop
  local default = require("features.lang.c.indentation").default()

  if indent == default.shiftwidth and bo.expandtab == default.expandtab then
    return "file:" .. M.CLANG_FORMAT_FILE
  end

  local keys = {
    IndentWidth = indent,
    BracedInitializerIndentWidth = indent,
    TabWidth = bo.tabstop,
    UseTab = bo.expandtab and "Never" or "ForIndentation",
  }

  local lines = {}

  for line in io.lines(M.CLANG_FORMAT_FILE) do
    if not keys[line:match("^%w+") or ""] then
      lines[#lines + 1] = line
    end
  end

  for key, value in vim.spairs(keys) do
    lines[#lines + 1] = key .. ": " .. value
  end

  local path = vim.fn.tempname()

  vim.fn.writefile(lines, path)

  return "file:" .. path
end

-- Neovim's own handlers of the .editorconfig properties that indent, by name; M.setup() puts others in their place.
local indentation_handlers = {}

local function has_clang_format(buf)
  local name = vim.api.nvim_buf_get_name(buf)

  return M.clang_format_file(name == "" and vim.fn.getcwd() or vim.fs.dirname(name)) ~= nil
end

-- Whether a section's glob is for this file and not for every file.
local function names_file(glob, directory, path)
  if glob == "*" or glob == "**" then
    return false
  end

  local pattern = glob:find("/", 1, true) and glob:gsub("^/", "") or "**/" .. glob
  local ok, matcher = pcall(vim.glob.to_lpeg, pattern)
  local relative = vim.fs.relpath(directory, path)

  return ok and relative ~= nil and matcher:match(relative) ~= nil
end

-- The lines of a project's file; none when it cannot be read, as Neovim takes such an .editorconfig.
local function lines_of(file)
  local handle = io.open(file)

  if not handle then
    return {}
  end

  local text = handle:read("*a") or ""

  handle:close()

  return vim.split(text, "\n")
end

-- Whether a project's .editorconfig indents this file in a section of its own, such as [*.{c,h}]. [*] says nothing about
-- C: a repository of Markdown and JSON has its two spaces there.
local function has_own_indentation(buf)
  local path = vim.fs.normalize(vim.api.nvim_buf_get_name(buf))

  if path == "" then
    return false
  end

  for _, file in ipairs(require("features.util.upward_file").all(".editorconfig", vim.fs.dirname(path))) do
    local is_root, is_for_file = false, false

    for _, line in ipairs(lines_of(file)) do
      local glob = line:match("^%s*%[(.*)%]%s*$")
      local name, value = line:lower():match("^%s*([%w_]+)%s*[=:]%s*(%S+)")

      if glob then
        is_for_file = names_file(glob, vim.fs.dirname(file), path)
      elseif name == "root" then
        is_root = value == "true"
      elseif is_for_file and indentation_handlers[name] then
        return true
      end
    end

    if is_root then
      return false
    end
  end

  return false
end

-- Neovim applies a project's .editorconfig after FileType. Its indentation is passed over where the style's stays.
function M.setup()
  local properties = require("editorconfig").properties

  for _, name in ipairs({ "indent_style", "indent_size", "tab_width" }) do
    local handler = properties[name]

    indentation_handlers[name] = handler

    properties[name] = function(buf, value, options)
      local is_styled = vim.list_contains(require("features.lang.c").C_FAMILY, vim.bo[buf].filetype)

      if not is_styled or has_clang_format(buf) or has_own_indentation(buf) then
        handler(buf, value, options)
      end
    end
  end
end

-- The properties of EDITORCONFIG_FILE, each for Neovim's own handler of that name.
local function editorconfig_properties()
  local properties = {}

  for line in io.lines(EDITORCONFIG_FILE) do
    local name, value = line:match("^([%w_]+)%s*=%s*(%S+)")

    if name then
      properties[name] = value
    end
  end

  return properties
end

-- Called from FileType in a C-family buffer, after the indentation. A project's .editorconfig applies after this and
-- wins; when the file type is set again later it does not, so what it set (b:editorconfig) is kept here too.
function M.apply(buf)
  if has_clang_format(buf) then
    return
  end

  local defaults = editorconfig_properties()
  local project = vim.deepcopy(vim.b[buf].editorconfig or {})

  if not has_own_indentation(buf) then
    for property in pairs(indentation_handlers) do
      project[property] = nil
    end
  end

  local handlers = vim.tbl_extend("force", require("editorconfig").properties, indentation_handlers)
  local properties = vim.tbl_extend("force", defaults, project)

  for property in pairs(defaults) do
    handlers[property](buf, properties[property], properties)
  end

  require("features.editor.text_overflow").enable(buf)
end

-- The major version of the clang-format on PATH, or nil without one.
function M.clang_format_major()
  if vim.fn.executable("clang-format") ~= 1 then
    return nil
  end

  local ok, res = pcall(function()
    return vim.system({ "clang-format", "--version" }, { text = true }):wait(5000)
  end)

  return ok and res.code == 0 and tonumber((res.stdout or ""):match("version (%d+)")) or nil
end

return M
