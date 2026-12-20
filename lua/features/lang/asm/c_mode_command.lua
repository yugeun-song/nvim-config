-- The compile command of an assembler file, as one clangd can read. clangd parses no assembler, but read as C the file
-- goes through the same preprocessor: its #include lines, macros and #if branches come out as the build sees them. So
-- only what the preprocessor and the target take is kept from the project's command: include directories,
-- definitions, and the options that predefine macros. Anything else (outputs, plugins, -specs) is dropped.
local compile_commands = require("features.lang.c.compile_commands")
local conditional_code = require("features.lang.asm.conditional_code")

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

-- What to define for a project that does not say how it assembles: some have a name of their own for __ASSEMBLER__.
---@return string[]
function M.guessed_definitions()
  return vim.tbl_map(function(name)
    return "-D" .. name
  end, conditional_code.defined_names())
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
---@return string[]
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

  return out
end

---@class include_search where a command has an #include looked for
---@field directory string the one its relative paths start from
---@field quoted string[] directories for "name" only
---@field angled string[] directories for both
---@field forced string[] files included before the first line

-- Where a translated command looks for headers.
---@param command c_mode_command
---@return include_search
function M.include_search(command)
  local search = { directory = command.workingDirectory, quoted = {}, angled = {}, forced = {} }
  local later = {}
  local lists = {
    ["-iquote"] = search.quoted,
    ["-I"] = search.angled,
    ["-isystem"] = later,
    ["-idirafter"] = later,
    ["-include"] = search.forced,
  }

  for i, argument in ipairs(command.compilationCommand) do
    local list, value = lists[argument], command.compilationCommand[i + 1]

    -- The guessed directories are written in one word.
    if vim.startswith(argument, "-I") and #argument > 2 then
      list, value = search.angled, argument:sub(3)
    end

    if list and value then
      list[#list + 1] = vim.fn.isabsolutepath(value) == 1 and value or vim.fs.joinpath(search.directory, value)
    end
  end

  vim.list_extend(search.angled, later)

  return search
end

-- The command without its machine options, and without its target if KEEPS_TARGET is false: gcc has options that clang
-- does not know (-mabi=lp64 for AArch64), and there are more cross compilers than clang knows targets. What it left out
-- comes second.
local function reduced(command, keeps_target)
  local out, left_out, i = {}, {}, 1

  while i <= #command do
    local argument = command[i]
    local names_target = argument == "-target" or vim.startswith(argument, "--target=")

    if is_machine_option(argument) or (names_target and not keeps_target) then
      left_out[#left_out + 1] = argument
      if argument == "-target" then
        i = i + 1
        left_out[#left_out + 1] = command[i]
      end
    else
      out[#out + 1] = argument
    end

    i = i + 1
  end

  return out, table.concat(left_out, " ")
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

---@class c_mode_command
---@field workingDirectory string
---@field compilationCommand string[]
---@field machine string? what it says of the machine beyond the command after it in the list

-- done(commands, is_known): what to give clangd for FILE, the best first: the project's command for it, else its
-- compile_flags.txt; or a guess, the command of the file nearest to it or the project's root as an include directory. A
-- command is followed by the same one without its machine options, and that by one without its target.
---@param file string
---@param root string?
---@param done fun(commands: c_mode_command[], is_known: boolean)
function M.for_file(file, root, done)
  local function finish(entry, is_known)
    local arguments = vim.list_slice(entry and compile_commands.arguments(entry) or { DRIVER })

    if not entry then
      vim.list_extend(arguments, M.guessed_includes(root))
    end

    if not is_known then
      vim.list_extend(arguments, M.guessed_definitions())
    end

    local directory = entry and type(entry.directory) == "string" and entry.directory or root or vim.fs.dirname(file)
    local command = M.translate(arguments, file)
    local commands = { { workingDirectory = directory, compilationCommand = command } }

    for _, keeps_target in ipairs({ true, false }) do
      local fewer, left_out = reduced(command, keeps_target)

      if left_out ~= "" then
        commands[#commands].machine = left_out
        commands[#commands + 1] = { workingDirectory = directory, compilationCommand = fewer }
        command = fewer
      end
    end

    done(commands, is_known)
  end

  local database = compile_commands.database_for(file)

  local flags = flags_file(file)

  if not database then
    return finish(flags, flags ~= nil)
  end

  compile_commands.entry_for(database, file, { extensions = { "s", "sx", "asm" } }, function(entry)
    entry = entry or flags
    if entry then
      return finish(entry, true)
    end

    compile_commands.nearest_entry(database, file, function(nearest)
      finish(nearest, false)
    end)
  end)
end

return M
