-- gd, gr and K in assembler and in GNU C inline assembly, and every index behind them and behind C's: what they find on
-- x86-64, AArch64 and RISC-V, that one name's several things are told apart, and that nothing leads to a file or a line
-- that is gone once the indexes are outdated.
--   nvim -l tests/code_navigation/check.lua
-- Runs on any system in about 15 s, without the plugins: small projects in a throwaway root, with no index, then with
-- tags, cscope.out and GTAGS, with a compile database, then with a clangd whose files change behind it. A step whose
-- tool is not installed prints SKIP.
local script = vim.fs.normalize(vim.fn.fnamemodify(arg[0], ":p"))
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(script)))

-- Run again with every stdpath in the throwaway root, so that nothing of the user's is read or written; Mason's
-- programs are looked for first.
if not os.getenv("CODE_NAVIGATION_TEST_ROOT") then
  local root = vim.fs.normalize(vim.uv.fs_realpath(vim.fs.dirname(vim.fn.tempname())) or vim.fn.tempname())
  local mason = vim.fs.joinpath(vim.fn.stdpath("data"), "mason", "bin")
  local separator = vim.fn.has("win32") == 1 and ";" or ":"
  local env = {
    CODE_NAVIGATION_TEST_ROOT = vim.fs.joinpath(root, "projects"),
    PATH = vim.env.PATH .. separator .. mason,
  }

  for _, kind in ipairs({ "CONFIG", "DATA", "STATE", "CACHE" }) do
    env["XDG_" .. kind .. "_HOME"] = vim.fs.joinpath(root, kind:lower())
  end

  local result = vim.system({ vim.v.progpath, "-l", script }, { env = env, text = true }):wait()

  io.stdout:write(result.stdout or "")
  io.stderr:write(result.stderr or "")
  vim.cmd.cquit(result.code)
end

vim.opt.runtimepath:prepend(repo)

local root = vim.fs.normalize(assert(os.getenv("CODE_NAVIGATION_TEST_ROOT")))
local failures = 0

local function check(ok, what)
  failures = failures + (ok and 0 or 1)
  print((ok and "PASS " or "FAIL ") .. what)
end

local function same(got, want, what)
  local ok = vim.deep_equal(got, want)

  check(ok, ok and what or ("%s\n     want %s\n     got  %s"):format(what, vim.inspect(want), vim.inspect(got)))
end

local function has(...)
  for _, program in ipairs({ ... }) do
    if vim.fn.executable(program) == 0 then
      return false
    end
  end

  return true
end

-- Projects --------------------------------------------------------------------------------------------------------------

local project

local function path_of(name)
  return vim.fs.joinpath(project, name)
end

local function write(name, text)
  vim.fn.mkdir(vim.fs.dirname(path_of(name)), "p")
  vim.fn.writefile(vim.split(text, "\n", { trimempty = true }), path_of(name))
end

-- cscope cannot read a database in a directory with a blank in its path.
local function start_project(name, files)
  project = vim.fs.joinpath(root, (name:gsub(" ", "-")))
  vim.fn.mkdir(project, "p")
  write("Makefile", "all:")
  for file, text in pairs(files) do
    write(file, text)
  end
end

local function run(...)
  local result = vim.system({ ... }, { cwd = project, text = true }):wait()

  assert(result.code == 0, table.concat({ ... }, " ") .. ": " .. (result.stderr or ""))
end

local INDEXES = {
  { name = "no index", programs = {}, build = function() end },
  {
    name = "tags",
    programs = { "ctags" },
    build = function()
      run("ctags", "--quiet=yes", "-R", "--languages=Asm,C", "--langmap=Asm:.S", ".")
    end,
  },
  {
    name = "cscope.out",
    programs = { "cscope" },
    build = function()
      local files = vim.fs.find(function(name)
        return name:find("%.[chS]$") ~= nil
      end, { path = project, type = "file", limit = math.huge })

      vim.fn.writefile(
        vim.tbl_map(function(file)
          return vim.fs.relpath(project, file)
        end, files),
        path_of("cscope.files")
      )

      run("cscope", "-b", "-q", "-k")
    end,
  },
  {
    name = "GTAGS",
    programs = { "gtags", "global" },
    build = function()
      run("gtags")
    end,
  },
}

-- The keys --------------------------------------------------------------------------------------------------------------

-- What a key came to: the picker's list, a preview or a message.
local shown, said

package.loaded["features.editor.code_search.results_picker"] = {
  remember_origin = function() end,
  open = function(_, hits)
    shown = hits
  end,
}

---@diagnostic disable-next-line: duplicate-set-field
vim.lsp.util.open_floating_preview = function(lines)
  said = table.concat(lines, "\n")
end

---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(message)
  said = message
end

local KEYS = {
  gd = function()
    require("features.lang.asm.definition_navigation").definition()
  end,
  gr = function()
    require("features.lang.asm.reference_navigation").references()
  end,
  K = function()
    require("features.lang.asm.definition_navigation").hover()
  end,
}

local FILETYPES = { S = "asm", c = "c", h = "c" }

-- What a step does to each file that it opens.
local on_open = function(_) end ---@type fun(buf: integer)

local function open(name)
  vim.cmd.edit({ path_of(name), bang = true })
  vim.bo.filetype = FILETYPES[name:match("[^.]+$")]
  vim.bo.tags = "./tags;"
  on_open(vim.api.nvim_get_current_buf())
end

local function place(path, lnum)
  return ("%s:%d"):format(vim.fs.relpath(project, vim.fs.normalize(path)) or path, lnum)
end

-- The only line of a file that holds TEXT.
local function line_with(name, text)
  local found

  for lnum, line in ipairs(vim.fn.readfile(path_of(name))) do
    if line:find(text, 1, true) then
      assert(not found, ("two lines of %s hold %s"):format(name, text))
      found = lnum
    end
  end

  return assert(found, ("no line of %s holds %s"):format(name, text))
end

local function at(name, text)
  return place(path_of(name), line_with(name, text))
end

-- Presses a key on WORD in the line of NAME that holds TEXT: where it went, the sorted list it opened, or what it said.
-- Where nothing is to happen, PATIENCE_MS says how long that is waited for.
local function press(key, name, text, word, patience_ms)
  open(name)

  local lnum = line_with(name, text)
  local column = assert(vim.fn.getline(lnum):find("%f[%w_]" .. vim.pesc(word) .. "%f[^%w_]"))

  vim.api.nvim_win_set_cursor(0, { lnum, column - 1 })

  local function here()
    return place(vim.api.nvim_buf_get_name(0), vim.fn.line("."))
  end

  local start = here()

  shown, said = nil, nil
  KEYS[key]()
  vim.wait(patience_ms or 3000, function()
    return shown ~= nil or said ~= nil or here() ~= start
  end, 5)

  if shown then
    local places = vim.tbl_map(function(hit)
      return place(hit.filename, hit.lnum)
    end, shown)

    table.sort(places)

    return places
  end

  return said or here()
end

-- 1. Assembler ----------------------------------------------------------------------------------------------------------

-- {name} stands for an architecture's own line. f1 is a function wherever it is called, also on RISC-V, where a
-- register has the name.
local ENTRY = [[
#include "offsets.h"
#define STACK_SIZE 4096
  .macro save_regs reg
  {save}
  .endm
  .text
entry:
  save_regs {register}
  {stack}
  {counter}
  {flags}
  {call_c}
  {to_done}
2:
  {to_2}
.Ldone:
  {call_f1}
  ret
f1:
  ret
shared_counter:
  .quad 0
]]

local INLINE = [[
extern int c_helper(int);
int inline_user(int in)
{
  int result;
  asm volatile("{call_c}\n\t"
               "{move}"
               : [out] "=r" (result)
               : [in] "r" (in));
  return result;
}
]]

local OFFSETS = [[
#define OFF_FLAGS 3
]]

local MAIN = [[
#include "offsets.h"
int c_helper(int flags)
{
  return flags & OFF_FLAGS;
}
]]

local ARCHITECTURES = {
  x86_64 = {
    save = "pushq \\reg",
    register = "%rbp",
    stack = "subq $STACK_SIZE, %rsp",
    counter = "leaq shared_counter(%rip), %rax",
    flags = "movl $OFF_FLAGS, %edi",
    call_c = "call c_helper@PLT",
    to_done = "jz .Ldone",
    to_2 = "jnz 2b",
    call_f1 = "call f1",
    move = "movl %[in], %[out]",
  },
  aarch64 = {
    save = "str \\reg, [sp, #-16]!",
    register = "x30",
    stack = "sub sp, sp, #STACK_SIZE",
    counter = "adrp x0, shared_counter",
    flags = "mov w0, #OFF_FLAGS",
    call_c = "bl c_helper",
    to_done = "cbz w0, .Ldone",
    to_2 = "b.ne 2b",
    call_f1 = "bl f1",
    move = "mov %w[out], %w[in]",
  },
  riscv64 = {
    save = "sd \\reg, 0(sp)",
    register = "ra",
    stack = "addi sp, sp, -STACK_SIZE",
    counter = "la t0, shared_counter",
    flags = "li a0, OFF_FLAGS",
    call_c = "call c_helper",
    to_done = "beqz a0, .Ldone",
    to_2 = "bnez t2, 2b",
    call_f1 = "call f1",
    move = "mv %[out], %[in]",
  },
}

local function filled(text, architecture)
  return (text:gsub("{([%w_]+)}", architecture))
end

local function check_assembler(name, index)
  local architecture = ARCHITECTURES[name]
  local what = ("%s, %s: gd, gr and K"):format(name, index.name)
  local wrong = {}

  if not has(unpack(index.programs)) then
    return print(("SKIP %s (needs %s)"):format(what, table.concat(index.programs, ", ")))
  end

  start_project(name .. " " .. index.name, {
    ["entry.S"] = filled(ENTRY, architecture),
    ["inline.c"] = filled(INLINE, architecture),
    ["offsets.h"] = OFFSETS,
    ["main.c"] = MAIN,
  })

  index.build()

  local function expect(got, want, case)
    if not vim.deep_equal(got, want) then
      wrong[#wrong + 1] = ("%s: want %s, got %s"):format(case, vim.inspect(want), vim.inspect(got))
    end
  end

  local function leads(file, text, word, target, target_text)
    expect(press("gd", file, text, word), at(target, target_text), "gd on " .. word .. " in " .. file)
  end

  leads("entry.S", architecture.stack, "STACK_SIZE", "entry.S", "#define STACK_SIZE")
  leads("entry.S", architecture.save, "reg", "entry.S", ".macro save_regs")
  leads("entry.S", "save_regs " .. architecture.register, "save_regs", "entry.S", ".macro save_regs")
  leads("entry.S", architecture.counter, "shared_counter", "entry.S", "shared_counter:")
  leads("entry.S", architecture.flags, "OFF_FLAGS", "offsets.h", "#define OFF_FLAGS")
  leads("entry.S", architecture.call_c, "c_helper", "main.c", "int c_helper(")
  leads("entry.S", architecture.to_done, "Ldone", "entry.S", ".Ldone:")
  leads("entry.S", architecture.to_2, "2b", "entry.S", "2:")
  leads("entry.S", architecture.call_f1, "f1", "entry.S", "f1:")
  leads("inline.c", architecture.call_c, "c_helper", "main.c", "int c_helper(")
  leads("inline.c", architecture.move, "out", "inline.c", '[out] "=r"')

  local register = architecture.register:match("%w+")
  local instruction = architecture.stack:match("%w+")
  local nothing = "%s is %s here, and no macro has its name"

  expect(
    press("gd", "entry.S", "save_regs " .. architecture.register, register),
    nothing:format(register, "a register")
  )

  expect(press("gd", "entry.S", architecture.stack, instruction), nothing:format(instruction, "an instruction"))
  expect(
    press("gr", "entry.S", architecture.to_2, "2b"),
    { at("entry.S", "2:"), at("entry.S", architecture.to_2) },
    "gr on 2b"
  )

  local uses = press("gr", "entry.S", architecture.call_c, "c_helper")

  for _, use in ipairs({ at("entry.S", architecture.call_c), at("main.c", "int c_helper("), at("inline.c", "extern") }) do
    expect(type(uses) == "table" and vim.list_contains(uses, use), true, "gr on c_helper lists " .. use)
  end

  local preview = press("K", "entry.S", architecture.stack, "STACK_SIZE")

  expect(type(preview) == "string" and preview:match("#define STACK_SIZE 4096"), "#define STACK_SIZE 4096", "K")
  check(#wrong == 0, table.concat({ what, unpack(wrong) }, "\n     "))
end

for _, name in ipairs({ "x86_64", "aarch64", "riscv64" }) do
  for _, index in ipairs(INDEXES) do
    check_assembler(name, index)
  end
end

-- Tags whose address is a line number, as a kernel's are, and whose name stands on no line.
start_project("numbered tags", {
  ["Kconfig"] = "config ARM\n  bool\nconfig SMP\n  bool\n",
  ["head.S"] = "  .word CONFIG_SMP\n  bl secondary\n",
  ["smp.c"] = "int other;\nvoid secondary(void)\n{\n}\n",
})

write("tags", 'CONFIG_SMP\tKconfig\t3;"\tc\nsecondary\tsmp.c\t2;"\tf\n')
open("head.S")
same(
  press("gd", "head.S", "CONFIG_SMP", "CONFIG_SMP"),
  "Kconfig:3",
  "numbered tags: a name that its line does not spell"
)

same(press("gd", "head.S", "secondary", "secondary"), "smp.c:2", "numbered tags: a function")
vim.wait(1100)
write("smp.c", "// one\n// two\nint other;\nvoid secondary(void)\n{\n}\n")
same(press("gd", "head.S", "secondary", "secondary"), "smp.c:4", "numbered tags: a function whose line moved")

-- 2. One name, several things -------------------------------------------------------------------------------------------

-- Two machines, a and b, with the same names, of which the compile database builds a. reset is a's function: C uses it
-- through its declaration, and other files have a reset of their own.
local LINKAGE = [[
#define ENTRY(name) .globl name; .balign 4; name:
#define LOCAL(name) name:
#define END(name) .size name, . - name
#define END_LABEL(name, last) last: .size name, . - name
#define EXPORT(name) .section ".exports", "a"; .quad name; .previous
]]

local MACHINE = [[
#ifndef MACHINE_H
#define MACHINE_H
#ifdef __ASSEMBLER__
	.macro load_address, reg, symbol
	adrp	\reg, \symbol
	.endm
#ifdef WITH_CHECKS
	.macro check_stack
	nop
	.endm
#else
	.macro check_stack
	.endm
#endif
	.macro handler name, target = fallback
	.globl	\name
\name:
	b	\target
	.endm
#else
#define load_address(x) x
#endif
#endif
]]

local START = [[
#include <linkage.h>
#include <machine.h>
ENTRY(reset)
	load_address x0, table
	check_stack
	bl	init_el1
	bl	later
	bl	on_error
	bl	far_handler
END(reset)
EXPORT(reset)
LOCAL(init_el1)
	ret
	handler on_error
count = 0
	.rept 2
	mov	x1, #count
count = count + 1
	.endr
count = 10
	mov	x2, #count
LOCAL(table)
	.quad	0
END_LABEL(table, table_end)
	.quad	table_end
#ifdef WITH_CHECKS
limit = 1
#else
limit = 2
#endif
	mov	x3, #limit
#define OFFSET(x) (x - reset)
]]

local PROGRAM = {
  ["include/linkage.h"] = LINKAGE,
  ["include/reset.h"] = "void reset(void);\nint count(int x);\n",
  ["a/include/machine.h"] = MACHINE,
  ["b/include/machine.h"] = MACHINE,
  ["a/start.S"] = START,
  ["b/start.S"] = START,
  ["a/later.S"] = "#include <linkage.h>\nENTRY(later)\n\tb reset\n\tb table\ntable:\n\tbl both\nEND(later)\n",
  ["b/later.S"] = "#include <linkage.h>\nENTRY(later)\n\tb reset\nEND(later)\n",
  ["a/function.S"] = "#include <machine.h>\n\thandler far_handler, target = later\n",
  ["common/uses.c"] = "#include <reset.h>\nvoid uses(void)\n{\n  reset();\n  count(1);\n}\n",
  ["common/prose.c"] = "/*\n   The reset vector, as reset\nreset (cold)\n*/\nint prose;\n",
  ["a/prose.S"] = "/*\n * Calls reset(1) first.\n   bl reset\n */ bl reset\n\tnop // reset, then later\n"
    .. "#include <linkage.h>\n#include <machine.h>\n",
  ["common/own.c"] = "static void reset(void)\n{\n}\nvoid own(void)\n{\n  reset();\n}\n",
  ["common/both.c"] = 'int both(int x)\n{\n  return x;\n}\nvoid call_both(void)\n{\n  asm("bl both");\n}\n',
  ["common/member.c"] = "struct ops { int reset; } ops = { .reset = 1 };\n#ifdef reset\n#undef reset\n#endif\n",
}

local BUILT = {
  "a/start.S",
  "a/later.S",
  "a/function.S",
  "a/prose.S",
  "common/prose.c",
  "common/uses.c",
  "common/own.c",
  "common/both.c",
  "common/member.c",
}

-- The options of a gcc that clang refuses: what it read with fewer of them must not be asked with all of them again.
local OPTIONS = { "aarch64-linux-gnu-gcc", "-mabi=lp64", "-DWITH_CHECKS", "-Iinclude", "-Ia/include", "-c" }

local function write_database(name, files)
  write(
    name,
    vim.json.encode(vim.tbl_map(function(file)
      return {
        directory = project,
        file = path_of(file),
        arguments = vim.list_extend(vim.list_slice(OPTIONS), { path_of(file) }),
      }
    end, files))
  )
end

-- The assembler clangd as lua/plugins/lang/asm.lua starts it, once it reads the buffer.
local function attach_clangd_asm(buf)
  local clangd_asm = require("features.lang.asm.clangd_asm")

  if vim.bo[buf].filetype ~= "asm" then
    return
  end

  local config = clangd_asm.server()

  config.name = clangd_asm.NAME
  config.root_dir = project
  config.capabilities = vim.tbl_deep_extend("force", vim.lsp.protocol.make_client_capabilities(), config.capabilities)
  config.on_attach = { config.on_attach }
  vim.lsp.start(config, { bufnr = buf })
  vim.wait(10000, function()
    return require("features.lang.asm.preprocessor").knows(buf)
  end, 5)
end

-- Asks for each WORD in the line of NAME that holds TEXT.
local function check_names(what, key, cases)
  local wrong = {}

  for _, case in ipairs(cases) do
    local name, text, word, want = unpack(case)
    local got = press(key, name, text, word)

    if type(want) == "table" then
      table.sort(want)
    end

    if not vim.deep_equal(got, want) then
      wrong[#wrong + 1] = ("%s on %s: want %s, got %s"):format(key, word, vim.inspect(want), vim.inspect(got))
    end
  end

  check(#wrong == 0, table.concat({ what, unpack(wrong) }, "\n     "))
end

local RESET_USES = {
  "a/later.S:3",
  "a/prose.S:4",
  "a/start.S:11",
  "a/start.S:3",
  "a/start.S:32",
  "a/start.S:10",
  "common/uses.c:4",
  "include/reset.h:1",
}

local function check_program(what)
  check_names(what .. ": gd", "gd", {
    { "a/start.S", "load_address x0", "load_address", "a/include/machine.h:4" },
    { "a/start.S", "check_stack", "check_stack", "a/include/machine.h:8" },
    { "a/start.S", "EXPORT(reset)", "reset", "a/start.S:3" },
    { "a/start.S", "bl\tinit_el1", "init_el1", "a/start.S:12" },
    { "a/start.S", "bl\tlater", "later", "a/later.S:2" },
    { "a/start.S", "bl\tfar_handler", "far_handler", "a/function.S:2" },
    { "a/start.S", "bl\ton_error", "on_error", "a/start.S:14" },
    { "a/start.S", "mov\tx1", "count", "a/start.S:15" },
    { "a/start.S", "mov\tx2", "count", "a/start.S:20" },
    { "a/start.S", "load_address x0", "table", "a/start.S:22" },
    { "a/start.S", ".quad\ttable_end", "table_end", "a/start.S:24" },
    { "a/start.S", "mov\tx3", "limit", "a/start.S:27" },
    { "a/start.S", "#define OFFSET", "reset", "a/start.S:3" },
    { "a/start.S", "#ifdef WITH_CHECKS", "WITH_CHECKS", "WITH_CHECKS is defined by the compiler or its command line" },
    { "a/later.S", "b reset", "reset", "a/start.S:3" },
    { "a/later.S", "b table", "table", "a/later.S:5" },
  })

  check_names(what .. ": gr", "gr", {
    {
      "a/start.S",
      "ENTRY(reset)",
      "reset",
      RESET_USES,
    },
    { "a/prose.S", "Calls reset(1)", "reset", RESET_USES },
    { "a/prose.S", "*/ bl reset", "reset", RESET_USES },
    { "a/prose.S", "then later", "later", { "a/function.S:2", "a/later.S:2", "a/later.S:7", "a/start.S:7" } },
    { "a/prose.S", "Calls reset(1)", "Calls", { "a/prose.S:2" } },
    { "a/prose.S", "   bl reset", "bl", { "a/prose.S:4" } },
    { "a/start.S", "load_address x0", "table", { "a/start.S:22", "a/start.S:24", "a/start.S:4" } },
    {
      "a/start.S",
      "mov\tx2",
      "count",
      { "a/start.S:15", "a/start.S:17", "a/start.S:18", "a/start.S:20", "a/start.S:21" },
    },
    { "a/start.S", "load_address x0", "load_address", { "a/include/machine.h:4", "a/start.S:4" } },
    { "common/both.c", "bl both", "both", { "a/later.S:6", "common/both.c:1", "common/both.c:7" } },
  })
end

-- Names that macros spell, whose definitions are in no file here: _C_LABEL(name) is the symbol itself, L(name) a label of
-- its own, and an alias is the second name.
if has("rg") then
  start_project("spelled by macros", {
    ["leave.c"] = "void leave(void)\n{\n}\n",
    ["user.S"] = "\tcall spelled\n\tcall leave\n",
    ["spelled.S"] = "\t.globl _C_LABEL(spelled)\n_C_LABEL(spelled):\n\tjmp L(leave)\n\tcall _C_LABEL(leave)\n"
      .. "\tcall also_spelled\nL(leave):\n\tret\nweak_alias (spelled, also_spelled)\nlibc_hidden_def (spelled)\n",
  })

  check_names("names that macros spell: gd", "gd", {
    { "user.S", "call spelled", "spelled", "spelled.S:2" },
    { "user.S", "call leave", "leave", "leave.c:1" },
    { "spelled.S", "jmp L(leave)", "leave", "spelled.S:6" },
    { "spelled.S", "call _C_LABEL(leave)", "leave", "leave.c:1" },
    { "spelled.S", "call also_spelled", "also_spelled", "spelled.S:8" },
    { "spelled.S", "libc_hidden_def", "spelled", "spelled.S:2" },
  })
else
  print("SKIP names that macros spell (needs rg)")
end

if has("clangd", "rg") then
  start_project("program", PROGRAM)
  write_database("compile_commands.json", BUILT)
  on_open = attach_clangd_asm
  check_program("a program by its compile database")
  for _, index in ipairs(INDEXES) do
    if #index.programs > 0 and has(unpack(index.programs)) then
      index.build()
      check_program("a program by its compile database and " .. index.name)
    end
  end

  check(
    #vim.lsp.get_clients({ name = "clangd_asm" }) == 1,
    "a program by its compile database: clangd is still there after options that it refuses"
  )

  -- The database elsewhere, where the user's configuration of clangd says.
  start_project("program elsewhere", PROGRAM)
  write_database("../database/compile_commands.json", BUILT)

  local config = vim.fs.joinpath(vim.env.XDG_CONFIG_HOME, "clangd", "config.yaml")

  vim.fn.mkdir(vim.fs.dirname(config), "p")
  vim.fn.writefile({
    "If:",
    "  PathMatch: " .. project:gsub("[%p]", "\\%0") .. "/.*",
    "CompileFlags:",
    "  CompilationDatabase: " .. vim.fs.joinpath(vim.fs.dirname(project), "database"),
  }, config)

  if vim.fn.has("win32") == 0 and vim.fn.has("mac") == 0 then
    check_program("a program by clangd's configuration")
  end

  vim.fs.rm(config)
  on_open = function(_) end
  for _, client in ipairs(vim.lsp.get_clients({ name = "clangd_asm" })) do
    client:stop(true)
  end
else
  print("SKIP a program by its compile database (needs clangd, rg)")
end

-- 3. Outdated indexes ---------------------------------------------------------------------------------------------------

local CALLER = '#include "exit.h"\nvoid %s(void)\n{\n  leave_all();\n}\n'

-- The index is built, then the project changes: gone/ and old.c go, new.c and new.S come, and lines move down in exit.c
-- and user.c, where a call is also deleted.
local function start_outdated_project(name, build)
  start_project(name, {
    ["exit.h"] = "void leave_all(void);\n",
    ["exit.c"] = '#include "exit.h"\nvoid leave_all(void)\n{\n}\n',
    ["user.c"] = '#include "exit.h"\nvoid user(void)\n{\n  leave_all();\n  if (1) leave_all();\n}\n',
    ["old.c"] = CALLER:format("old"),
    ["gone/scaled_index.c"] = CALLER:format("main"),
    ["start.S"] = "  call main\n  call leave_all\n",
  })

  build()

  -- Time stamps of some file systems count in whole seconds.
  vim.wait(1100)
  vim.fs.rm(path_of("gone"), { recursive = true })
  vim.fs.rm(path_of("old.c"))
  write("new.c", CALLER:format("new"))
  write("new.S", "  call main\n  call leave_all\n")
  write("exit.c", '// one\n// two\n#include "exit.h"\nvoid leave_all(void)\n{\n}\n')
  write("user.c", '// one\n#include "exit.h"\nvoid user(void)\n{\n  if (1) leave_all();\n}\n')
end

-- What is left of the places each index named for leave_all: those in files that are there, on the lines that still hold
-- it. ctags lists definitions only, and GNU GLOBAL no call in assembler.
local CURRENT = {
  tags = { "exit.c:4" },
  ["cscope.out"] = { "exit.c:4", "exit.h:1", "start.S:2", "user.c:5" },
  GTAGS = { "exit.c:4", "exit.h:1", "user.c:5" },
}

local function places_of(hits)
  local places = vim.tbl_map(function(hit)
    return place(hit.filename, hit.lnum)
  end, hits)

  table.sort(places)

  return vim.list.unique(places)
end

-- What each index answers by itself, its hits and the files it names that are gone.
local ANSWERS = {
  tags = function()
    return require("features.lang.c.symbol_indexes").tags(0, "leave_all", function()
      return true
    end), {}
  end,
  ["cscope.out"] = function()
    return require("features.lang.c.cscope").query("symbol", "leave_all", project)
  end,
  GTAGS = function()
    local gtags = require("features.editor.code_search.backends.gtags")
    local hits, gone = gtags.query(nil, "leave_all", project)
    local uses, more_gone = gtags.query("-r", "leave_all", project)

    return vim.list_extend(hits, uses), vim.list_extend(gone, more_gone)
  end,
}

for _, index in ipairs(INDEXES) do
  local answer = ANSWERS[index.name]

  if not has(unpack(index.programs)) then
    print(("SKIP outdated %s (needs %s)"):format(index.name, table.concat(index.programs, ", ")))
  else
    start_outdated_project("outdated " .. index.name, index.build)
    open("new.S")

    if answer then
      local hits, gone = answer()

      same(places_of(hits), CURRENT[index.name], ("outdated %s: its hits are where they are now"):format(index.name))
      check(#gone > 0 or index.name == "tags", ("outdated %s: it says which files are gone"):format(index.name))
    end

    if has("rg") then
      same(
        press("gr", "new.S", "leave_all", "leave_all"),
        { "exit.c:4", "exit.h:1", "new.S:2", "new.c:4", "start.S:2", "user.c:5" },
        ("outdated %s: gr lists the files that came since, and none that is gone"):format(index.name)
      )
    end

    same(press("gd", "new.S", "leave_all", "leave_all"), "exit.c:4", ("outdated %s: gd"):format(index.name))
    same(
      press("gd", "new.S", "main", "main", 1000),
      "new.S:1",
      ("outdated %s: gd stays where the only definition is gone"):format(index.name)
    )
  end
end

-- 4. clangd: files that change behind it, and programs that share names ---------------------------------------------------

-- A compile database for some files of the project, and a clangd that has the buffer open.
local function start_clangd(files)
  local commands = vim.tbl_map(function(file)
    return { directory = project, file = path_of(file), arguments = { "cc", "-c", path_of(file) } }
  end, files)

  write("compile_commands.json", vim.json.encode(commands))
  require("features.lang.c.clangd_answers").setup()
  open(files[1])

  return assert(vim.lsp.get_client_by_id(assert(vim.lsp.start({
    name = "clangd",
    cmd = { "clangd", "--background-index", "--log=error" },
    root_dir = project,
  }, { bufnr = vim.api.nvim_get_current_buf() }))))
end

-- Every place in a clangd's answer about WORD in the line of the current buffer that holds TEXT, sorted.
local function ask_clangd(client, method, text, word, params)
  local uris = require("features.util.uri")
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local found, result

  for lnum, line in ipairs(lines) do
    if not found and line:find(text, 1, true) then
      found = { line = lnum - 1, character = line:find("%f[%w_]" .. word .. "%f[^%w_]") - 1 }
    end
  end

  client:request(
    method,
    params or { textDocument = { uri = uris.from_buf(buf) }, position = found, context = { includeDeclaration = true } },
    function(_, answer)
      result = answer or {}
    end,
    buf
  )

  vim.wait(10000, function()
    return result ~= nil
  end, 5)

  local places = vim.tbl_map(function(entry)
    local location = entry.location or entry

    return place(uris.to_fname(location.uri), location.range.start.line + 1)
  end, result and (result.uri and { result } or result) or {})

  table.sort(places)

  return places
end

local LIMIT = "#define LIMIT 10\nstruct box { int size; };\nint helper(int x);\nint made_by_macro(void);\n"
local HELPER = "int helper(int x)\n{\n  return x + 1;\n}\n"
local MACRO = "#define MAKE(name) int made_by_##name(void) { return 0; }\nMAKE(macro)\n"
local INCLUDE = '#include "api.h"\n'

local function check_changed_files()
  start_project("clangd", {
    ["api.h"] = LIMIT,
    ["helper.c"] = INCLUDE .. HELPER,
    ["made.c"] = INCLUDE .. MACRO,
    ["main.c"] = INCLUDE
      .. "int main(void)\n{\n  struct box b = { LIMIT };\n  return helper(b.size) + made_by_macro();\n}\n",
    ["user.c"] = INCLUDE .. "int user(void)\n{\n  return helper(2);\n}\n",
    ["gone/old.c"] = '#include "../api.h"\nint old_user(void)\n{\n  return helper(3);\n}\n',
  })

  local client = start_clangd({ "main.c", "helper.c", "made.c", "user.c", "gone/old.c" })
  local main = vim.api.nvim_get_current_buf()

  local function definition(word)
    vim.api.nvim_set_current_buf(main)

    return ask_clangd(client, "textDocument/definition", word, word)[1]
  end

  local function references()
    vim.api.nvim_set_current_buf(main)

    return ask_clangd(client, "textDocument/references", "helper", "helper")
  end

  local EVERYWHERE = { "api.h:3", "gone/old.c:4", "helper.c:2", "main.c:5", "user.c:4" }

  vim.wait(20000, function()
    return vim.deep_equal(references(), EVERYWHERE)
  end, 50)

  same(references(), EVERYWHERE, "clangd: its index of the project")

  local buffers = #vim.api.nvim_list_bufs()

  vim.wait(1100)
  vim.fs.rm(path_of("gone"), { recursive = true })
  write("api.h", "// one\n// two\n// three\n" .. LIMIT)
  write("user.c", "// one\n" .. INCLUDE .. "int user(void)\n{\n  return helper(2);\n}\n")
  write("made.c", "// one\n" .. INCLUDE .. MACRO)
  write("came.c", INCLUDE .. "int came(void)\n{\n  return helper(4);\n}\n")
  same(
    references(),
    has("rg") and { "api.h:6", "came.c:4", "helper.c:2", "main.c:5", "user.c:5" }
      or { "api.h:6", "helper.c:2", "main.c:5", "user.c:5" },
    "clangd: gr after files changed, one went and another came"
  )

  same(
    vim.tbl_map(definition, { "LIMIT", "box", "size", "made_by_macro" }),
    { "api.h:4", "api.h:5", "api.h:5", "made.c:4" },
    "clangd: gd into a changed header and to a name a macro makes"
  )

  same(
    ask_clangd(client, "workspace/symbol", "main", "main", { query = "old_user" }),
    {},
    "clangd: no symbol of a file that is gone"
  )

  same(#vim.api.nvim_list_bufs(), buffers, "clangd: reading changed files makes no buffers")

  if has("rg") then
    write("helper.c", INCLUDE)
    write("moved.c", INCLUDE .. "\n" .. HELPER)
    same(definition("helper"), "moved.c:3", "clangd: gd to a function that moved to a file it did not know")
    same(
      references(),
      { "api.h:6", "came.c:4", "main.c:5", "moved.c:3", "user.c:5" },
      "clangd: gr knows that file from then on"
    )

    vim.fs.rm(path_of("moved.c"))
  end

  vim.fs.rm(path_of("helper.c"))
  same(definition("helper"), "api.h:6", "clangd: gd to the declaration once no definition is left")

  -- A header changed in Neovim and not saved yet: clangd goes on including the one on disk.
  open("api.h")

  local header = vim.api.nvim_get_current_buf()

  vim.lsp.buf_attach_client(header, client.id)
  vim.api.nvim_buf_set_lines(header, 0, 0, false, { "// four" })
  same(
    vim.tbl_map(definition, { "LIMIT", "size", "helper" }),
    { "api.h:5", "api.h:6", "api.h:7" },
    "clangd: gd into a header with unsaved changes"
  )

  vim.api.nvim_buf_delete(header, { force = true })
  same(definition("LIMIT"), "api.h:4", "clangd: gd after these changes were discarded")
  client:stop(true)
end

-- Three programs, each with a main() and a static twice() in a main.c and a helper() of its own, and what they share.
local function check_programs()
  local files = {
    ["common/log.h"] = "void log_it(int x);\n",
    ["common/log.c"] = '#include "log.h"\nvoid log_it(int x)\n{\n}\n',
  }

  for _, name in ipairs({ "a", "b", "c" }) do
    files[name .. "/helper.h"] = "int helper(int x);\n"
    files[name .. "/helper.c"] = '#include "helper.h"\nint helper(int x)\n{\n  return x + 1;\n}\n'
    files[name .. "/main.c"] = '#include "../common/log.h"\n#include "helper.h"\n'
      .. "extern int add(int x), far(int x);\nstatic int twice(int x)\n{\n  return x * 2;\n}\n"
      .. "int main(void)\n{\n  log_it(1);\n  add(far(2));\n  return helper(twice(1));\n}\n"

    files[name .. "/add.c"] = "int add(int x)\n{\n  return x;\n}\n"
  end

  files["b/near/far.c"] = "int far(int x)\n{\n  return x;\n}\n"
  files["a/far.c"] = files["b/near/far.c"]

  start_project("programs", files)

  local sources = { "b/main.c" }

  for _, name in ipairs({ "a", "b", "c" }) do
    vim.list_extend(sources, { name .. "/helper.c", name .. "/add.c", name ~= "b" and name .. "/main.c" or nil })
  end

  local client = start_clangd(vim.list_extend(sources, { "common/log.c", "a/far.c", "b/near/far.c" }))

  local function references(text, word)
    return ask_clangd(client, "textDocument/references", text, word)
  end

  local function definitions(text, word)
    return ask_clangd(client, "textDocument/definition", text, word)
  end

  local SHARED = { "a/main.c:10", "b/main.c:10", "c/main.c:10", "common/log.c:2", "common/log.h:1" }

  -- Its index of the project comes file by file.
  vim.wait(20000, function()
    return vim.deep_equal(references("log_it(1)", "log_it"), SHARED)
      and definitions("add(far(2))", "add")[1] == "b/add.c:1"
      and #definitions("add(far(2))", "far") == 2
  end, 50)

  same(references("log_it(1)", "log_it"), SHARED, "programs: gr on what they share lists them all")
  same(references("int main", "main"), { "b/main.c:8" }, "programs: gr on main stays in its program")
  same(
    references("twice(1)", "twice"),
    { "b/main.c:12", "b/main.c:4" },
    "programs: gr on a static name stays in its file"
  )

  same(
    definitions("helper(twice", "helper"),
    { "b/helper.c:2" },
    "programs: gd through the header that declares a name"
  )

  same(definitions("log_it(1)", "log_it"), { "common/log.c:2" }, "programs: gd on what they share")
  same(definitions("add(far(2))", "add"), { "b/add.c:1" }, "programs: gd to the definition in the same directory")
  same(
    definitions("add(far(2))", "far"),
    { "a/far.c:1", "b/near/far.c:1" },
    "programs: gd offers them all where nothing tells which"
  )

  local nearest

  client:request("textDocument/definition", {
    textDocument = { uri = require("features.util.uri").from_buf(vim.api.nvim_get_current_buf()) },
    position = { line = 10, character = 6 },
  }, function(_, answer)
    nearest = answer
  end, vim.api.nvim_get_current_buf())

  vim.wait(10000, function()
    return nearest ~= nil
  end, 5)

  check(nearest and nearest[1].uri:find("/b/near/far.c", 1, true) ~= nil, "programs: the nearest of them first")
  client:stop(true)
end

if has("clangd") then
  check_changed_files()
  check_programs()
else
  print("SKIP clangd (needs clangd)")
end

print(("== %d failed"):format(failures))
vim.cmd.cquit(failures == 0 and 0 or 1)
