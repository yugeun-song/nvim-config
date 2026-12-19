-- The compile command of an assembler file, as one clangd can read. clangd parses no assembler, but read as C the file
-- goes through the same preprocessor: its #include lines, macros and #if branches come out as the build sees them. So
-- only what the preprocessor and the target take is kept from the project's command: include directories,
-- definitions, and the options that predefine macros. Anything else (outputs, plugins, -specs) is dropped.
local compile_commands = require("features.lang.c.compile_commands")

local M = {}

local WIN = vim.fn.has("win32") == 1

-- Where a project without a compile command most often keeps its headers, besides the file's own directory.
local CONVENTIONAL_INCLUDES = { ".", "include" }

-- argv[0] is a name for clangd's driver mode; clangd runs no compiler.
local DRIVER = "clang"

M.BASE = { "-x", "c", "-D__ASSEMBLER__" }

-- Options whose value is the next argument, or the rest of this one.
local WITH_VALUE = {
  "-isystem",
  "-iquote",
  "-idirafter",
  "-iprefix",
  "-iwithprefixbefore",
  "-iwithprefix",
  "-isysroot",
  "-iframework",
  "-include",
  "-imacros",
  "-I",
  "-F",
  "-D",
  "-U",
}

-- Options whose value is only ever the next argument.
local BEFORE_VALUE = { ["-target"] = true, ["-arch"] = true, ["--sysroot"] = true }

-- Options with their value after =.
local JOINED = { "--target=", "--sysroot=", "--include-directory=" }

local ALONE = { ["-nostdinc"] = true, ["-undef"] = true, ["-ffreestanding"] = true, ["-pthread"] = true }

-- Options that pass the next argument to something else.
local WITH_FOREIGN_VALUE =
  { ["-Xclang"] = true, ["-mllvm"] = true, ["-include-pch"] = true, ["-Xassembler"] = true, ["-Xlinker"] = true }

local POSITION_INDEPENDENCE = { ["-fpic"] = true, ["-fpie"] = true, ["-fno-pic"] = true, ["-fno-pie"] = true }

-- The machine's options predefine what assembler tests: __riscv_vector, __AVX2__, __ARM_FEATURE_SVE, __PIC__, __CET__.
local function is_machine_option(argument)
  return argument:find("^%-m") ~= nil
    or POSITION_INDEPENDENCE[argument:lower()]
    or argument:find("^%-fcf%-protection") ~= nil
end

-- cl's and clang-cl's spellings.
local CL_OPTIONS = {
  { "/imsvc", "-isystem" },
  { "/FI", "-include" },
  { "/I", "-I" },
  { "/D", "-D" },
  { "/U", "-U" },
}

local CL_DRIVERS = { cl = true, ["clang-cl"] = true }

local COMPILER_LAUNCHERS = { ccache = true, sccache = true, distcc = true }

local COMPILERS = {
  gcc = true,
  cc = true,
  ["g++"] = true,
  ["c++"] = true,
  clang = true,
  ["clang++"] = true,
  cpp = true,
  as = true,
}

-- On Windows clangd would open a path on a network share, which signs in to its server.
---@param value any
function M.is_safe(value)
  return type(value) == "string" and value ~= "" and not (WIN and value:find("^[/\\][/\\]"))
end

-- The include directories to try for a project that names none.
---@param root string?
---@return string[]
function M.guessed_includes(root)
  local flags = {}

  for _, dir in ipairs(M.is_safe(root) and CONVENTIONAL_INCLUDES or {}) do
    local path = vim.fs.normalize(vim.fs.joinpath(root, dir), { expand_env = false })

    if vim.fn.isdirectory(path) == 1 then
      flags[#flags + 1] = "-I" .. path
    end
  end

  return flags
end

local function program_name(path)
  return (vim.fs.basename((tostring(path or ""):gsub("\\", "/"))):lower():gsub("%.exe$", ""))
end

-- A cross compiler's name carries its target: aarch64-linux-gnu-gcc-14, riscv64-unknown-elf-gcc.
local function target_in_name(name)
  local target, compiler = name:gsub("%-%d[%d%.]*$", ""):match("^(.+)%-([%a+]+)$")

  return target and COMPILERS[compiler] and target:find("^[%w_]+%-[%w_%-]+$") and target or nil
end

-- -Wp,-DX,-I,dir: options handed to the preprocessor.
local function add_preprocessor_options(out, list)
  local parts = vim.split(list, ",", { plain = true })
  local i = 1

  while i <= #parts do
    local option, value = parts[i]:match("^(%-[DUI])(.*)$")

    if option and value == "" then
      i = i + 1
      value = parts[i]
    end

    if option and M.is_safe(value) then
      vim.list_extend(out, { option, value })
    end

    i = i + 1
  end
end

-- The arguments of ARGV from I on that stand for an option with a value: the option as clang spells it, its value, and
-- the index of the last one read.
local function option_with_value(argv, i, is_cl)
  local argument, following = argv[i], argv[i + 1]

  if BEFORE_VALUE[argument] then
    return argument, following, i + 1
  end

  -- cl takes - for /.
  for _, names in ipairs(is_cl and CL_OPTIONS or {}) do
    local spelled = argument:gsub("^%-", "/")

    if spelled == names[1] then
      return names[2], following, i + 1
    elseif vim.startswith(spelled, names[1]) then
      return names[2], spelled:sub(#names[1] + 1), i
    end
  end

  for _, option in ipairs(WITH_VALUE) do
    if argument == option then
      return option, following, i + 1
    elseif vim.startswith(argument, option) then
      return option, argument:sub(#option + 1), i
    end
  end
end

-- The C mode command for FILE that the arguments of a compile command amount to.
---@param argv string[]
---@param file string
---@return string[] command, boolean has_target
function M.translate(argv, file)
  local out = vim.list_extend({ DRIVER }, M.BASE)
  local first = 1

  while COMPILER_LAUNCHERS[program_name(argv[first])] do
    first = first + 1
  end

  local driver = program_name(argv[first])
  local is_cl = CL_DRIVERS[driver] == true
  local has_target = false
  local i = first + 1

  while i <= #argv do
    local argument = argv[i]
    local is_foreign = WITH_FOREIGN_VALUE[argument] == true
    local option, value, last = option_with_value(argv, i, is_cl)

    if is_foreign then
      i = i + 1
    elseif option then
      if M.is_safe(value) then
        vim.list_extend(out, { option, value })
        has_target = has_target or option == "-target"
      end

      i = last or i
    elseif ALONE[argument] or is_machine_option(argument) then
      out[#out + 1] = argument
    elseif vim.startswith(argument, "-Wp,") then
      add_preprocessor_options(out, argument:sub(5))
    elseif is_cl and argument == "/X" then
      out[#out + 1] = "-nostdinc"
    else
      for _, option_name in ipairs(JOINED) do
        if vim.startswith(argument, option_name) and M.is_safe(argument:sub(#option_name + 1)) then
          out[#out + 1] = argument
          has_target = has_target or option_name == "--target="
        end
      end
    end

    i = i + 1
  end

  local target = not has_target and target_in_name(driver)

  if target then
    table.insert(out, 2, "--target=" .. target)
  end

  out[#out + 1] = file

  return out, has_target or type(target) == "string"
end

-- The command without its target and the target's own options: clang knows fewer targets than there are cross
-- compilers, and refuses the rest.
local function without_target(command)
  local out, i = {}, 1

  while i <= #command do
    if command[i] == "-target" then
      i = i + 1
    elseif not vim.startswith(command[i], "--target=") and not is_machine_option(command[i]) then
      out[#out + 1] = command[i]
    end

    i = i + 1
  end

  return out
end

-- The flags of the compile_flags.txt nearest to FILE.
local function flags_file(file)
  local path = require("features.util.upward_file").nearest("compile_flags.txt", vim.fs.dirname(file))
  local text = path and compile_commands.read_small(path)

  if not text then
    return nil
  end

  local arguments = { DRIVER }

  for line in vim.gsplit(text, "\r?\n") do
    local flag = vim.trim(line)

    if flag ~= "" and flag:sub(1, 1) ~= "#" then
      arguments[#arguments + 1] = flag
    end
  end

  return { directory = vim.fs.dirname(path), arguments = arguments }
end

-- done(commands): what to give clangd for FILE, the best first: the project's command for it, its compile_flags.txt,
-- the command of the file nearest to it, or the project's root as an include directory. A command with a target is
-- followed by the same one without.
---@param file string
---@param root string?
---@param done fun(commands: { workingDirectory: string, compilationCommand: string[] }[])
function M.for_file(file, root, done)
  local function finish(entry)
    local arguments = entry and compile_commands.arguments(entry)
      or vim.list_extend({ DRIVER }, M.guessed_includes(root))

    local directory = entry and type(entry.directory) == "string" and entry.directory or root or vim.fs.dirname(file)
    local command, has_target = M.translate(arguments, file)
    local commands = { { workingDirectory = directory, compilationCommand = command } }

    if has_target then
      commands[2] = { workingDirectory = directory, compilationCommand = without_target(command) }
    end

    done(commands)
  end

  local database = compile_commands.database_for(file)

  if not database then
    return finish(flags_file(file))
  end

  compile_commands.entry_for(database, file, { extensions = { "s", "sx", "asm" } }, function(entry)
    entry = entry or flags_file(file)
    if entry then
      return finish(entry)
    end

    compile_commands.nearest_entry(database, file, finish)
  end)
end

return M
