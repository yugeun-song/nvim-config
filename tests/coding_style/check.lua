-- The C coding style of styles/c_family/ in a C-family file with no .clang-format above it: the buffer's options, the
-- indentation while typing, and what clang-format gets; and that a project's own .clang-format or .editorconfig wins.
--   nvim -l tests/coding_style/check.lua
-- Runs on any system in about 2 s, without the plugins, in a throwaway directory. Without clang-format its steps print
-- SKIP.
local script = vim.fs.normalize(vim.fn.fnamemodify(arg[0], ":p"))
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(script)))
local root = vim.fs.normalize(vim.fn.tempname())
local mason = vim.fs.joinpath(vim.fn.stdpath("data"), "mason", "bin")

vim.opt.runtimepath:prepend(repo)
vim.env.PATH = vim.env.PATH .. (vim.fn.has("win32") == 1 and ";" or ":") .. mason
vim.o.swapfile = false
vim.cmd("filetype plugin indent on")
vim.cmd.runtime("plugin/editorconfig.lua")
require("features.lang.c").setup()

local failures = 0

local function same(got, want, what)
  local ok = vim.deep_equal(got, want)

  failures = failures + (ok and 0 or 1)
  print(
    ok and "PASS " .. what or ("FAIL %s\n     want %s\n     got  %s"):format(what, vim.inspect(want), vim.inspect(got))
  )
end

local function write(name, lines)
  local path = vim.fs.joinpath(root, name)

  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines, path)
end

local function open(name)
  vim.cmd.edit(vim.fn.fnameescape(vim.fs.joinpath(root, name)))
end

local function options()
  local bo = vim.bo

  return { bo.shiftwidth, bo.tabstop, bo.expandtab, bo.textwidth }
end

local function text()
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end

local function type_keys(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

-- What lua/plugins/lang/c.lua gives clang-format for the current buffer.
local function formatter_arguments()
  for _, spec in ipairs(require("plugins.lang.c")) do
    if spec[1] == "stevearc/conform.nvim" then
      local ctx = { buf = 0, dirname = vim.fs.dirname(vim.api.nvim_buf_get_name(0)) }

      return spec.opts.formatters.clang_format.prepend_args(nil, ctx)
    end
  end
end

local function format()
  local name = vim.api.nvim_buf_get_name(0)
  local command = vim.list_extend({ "clang-format", "--assume-filename=" .. name }, formatter_arguments())
  local result = vim.system(command, { stdin = text(), text = true }):wait()

  return result.code == 0 and vim.split(result.stdout, "\n", { trimempty = true }) or result.stderr
end

-- 1. No project file ---------------------------------------------------------------------------------------------------

local STYLE = { 4, 4, true, 100 }

for filetype, name in vim.spairs({ c = "a.c", cpp = "a.cpp", cuda = "a.cu", objc = "a.m", objcpp = "a.mm" }) do
  write("bare/" .. name, { "#import <stdio.h>", "\tint x;", "\tint y;" })
  open("bare/" .. name)
  same({ vim.bo.filetype, options() }, { filetype, STYLE }, filetype .. ": the style, in a file indented with tabs too")
end

open("bare/new.c")
same({ vim.b.autoformat, options() }, { false, STYLE }, "a new file: the style, and no format on save")

type_keys(
  "iint f(int v)<CR>{<CR>switch (v) {<CR>case 1:<CR>return 1;<CR>default:<CR>break;<CR>}<CR>return 0;<CR>}<Esc>"
)

local TYPED = {
  "int f(int v)",
  "{",
  "    switch (v) {",
  "    case 1:",
  "        return 1;",
  "    default:",
  "        break;",
  "    }",
  "    return 0;",
  "}",
}

same(text(), TYPED, "typing: case lines up with switch, and an open brace keeps its indentation")
vim.api.nvim_buf_set_lines(0, 0, 1, false, { "int f(int v)  " })
vim.cmd("silent write")
same(text()[1], "int f(int v)  ", "writing changes no line")

open("bare/new.cpp")
type_keys("iclass A {<CR>public:<CR>int x;<CR>};<CR>namespace n {<CR>int y;<CR>}<Esc>")
same(text(), { "class A {", "  public:", "    int x;", "};", "namespace n {", "int y;", "}" }, "typing C++")
vim.bo.filetype = "text"
same({ vim.bo.indentexpr, vim.bo.cinoptions }, { "", "" }, "another file type drops the C indentation")

-- 2. A project's own files ---------------------------------------------------------------------------------------------

write("kernel/.clang-format", { "IndentWidth: 8", "ContinuationIndentWidth: 8", "UseTab: Always" })
open("kernel/a.c")
same({ options(), formatter_arguments() }, { { 8, 8, false, 0 }, {} }, "a project's .clang-format replaces the style")

write("google/.clang-format", { "BasedOnStyle: Google" })
open("google/a.c")
type_keys("iint f(int v) {<CR>switch (v) {<CR>case 1:<CR>return 1;<CR>}<CR>}<Esc>")
same(
  text(),
  { "int f(int v) {", "  switch (v) {", "    case 1:", "      return 1;", "  }", "}" },
  "typing follows a project's .clang-format"
)

local C_SECTION = { "root = true", "[*]", "indent_size = 8", "[*.{c,h}]", "indent_size = 2" }

write("two/.editorconfig", C_SECTION)
open("two/a.c")
same(options(), { 2, 2, true, 100 }, "a project's .editorconfig for C files wins, and the style fills in the rest")
vim.bo.filetype = "cpp"
same(options(), { 2, 2, true, 100 }, "... also when the file type is set again")

-- A repository of other languages.
write("notes/.editorconfig", { "root = true", "[*]", "indent_style = tab", "indent_size = 2", "max_line_length = 80" })
open("notes/sub/a.c")
same(options(), { 4, 4, true, 80 }, "a project's [*] does not indent C")
vim.bo.filetype = "cpp"
same(options(), { 4, 4, true, 80 }, "... nor when the file type is set again")
vim.api.nvim_set_current_dir(vim.fs.joinpath(root, "two"))
vim.cmd.enew()
vim.bo.filetype = "c"
same(options(), STYLE, "a buffer without a name has the style")
open("notes/a.json")
same({ vim.bo.shiftwidth, vim.bo.expandtab }, { 2, false }, "... and indents its other files")

-- 3. clang-format ------------------------------------------------------------------------------------------------------

local major = require("features.lang.c.coding_style").clang_format_major()

if major and major >= require("features.lang.c.coding_style").CLANG_FORMAT_MAJOR then
  local SOURCE = {
    "#include <stdio.h>",
    '#include "b.h"',
    "enum color { RED, GREEN };",
    "int main(void) {",
    "  int v[] = {1, 2};",
    "  if (v[0]) return 1;",
    "}",
  }

  -- b.h is the main header of every b.* here, so it goes first.
  local function formatted(indent)
    return {
      '#include "b.h"',
      "",
      "#include <stdio.h>",
      "enum color {",
      indent .. "RED,",
      indent .. "GREEN",
      "};",
      "int main(void)",
      "{",
      indent .. "int v[] = { 1, 2 };",
      indent .. "if (v[0]) {",
      indent .. indent .. "return 1;",
      indent .. "}",
      "}",
    }
  end

  for _, name in ipairs({ "bare/b.c", "bare/b.cpp", "bare/b.cu", "bare/b.m", "bare/b.mm" }) do
    write(name, SOURCE)
    open(name)
    same(format(), formatted("    "), "clang-format: " .. name)
  end

  write("notes/b.c", SOURCE)
  open("notes/b.c")
  same(format(), formatted("    "), "clang-format: a project's [*] does not indent C")

  write("two/b.c", SOURCE)
  open("two/b.c")
  same(format(), formatted("  "), "clang-format: the indentation of a project's .editorconfig")
  vim.bo.expandtab = false
  vim.bo.shiftwidth = 0
  same(format(), formatted("\t"), "clang-format: a buffer indented with tabs")
else
  print("SKIP clang-format (needs clang-format 17 or later)")
end

vim.api.nvim_set_current_dir(repo)
vim.fn.delete(root, "rf")

if failures > 0 then
  print(failures .. " failed")
  vim.cmd.cquit(1)
end
