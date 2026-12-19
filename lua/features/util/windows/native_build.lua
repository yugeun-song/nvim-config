-- Windows only: how this repository's native programs (native/*.c) are built, for the code that builds them
-- (ime_helper.lua, wsl_bridge.lua) and for clangd. Visual Studio's cl (MSVC) compiles them; clang targeting MSVC
-- reads them only in their tests' static checks (tests/<program>/run.ps1).
local M = {}

local uv = vim.uv

-- The repository is what comes before this file's lua/ directory, at whatever depth the module sits.
M.REPOSITORY = vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)):match("^(.*)/lua/")
  or vim.fs.normalize(vim.fn.stdpath("config"))

-- argv[0] of the commands clangd gets: the name makes clangd read the switches as cl's. clangd never runs it.
local CLANGD_DRIVER = "cl.exe"

-- tests/<program>/*.c as tests/<program>/run.ps1 compiles each; every one includes native/<program>.c.
local TEST_SWITCHES = {
  ["unit.c"] = { "/nologo", "/W4", "/fsanitize=address", "/Zi", "/Od" },
  ["fuzz.c"] = { "/nologo", "/W3", "/fsanitize=fuzzer", "/fsanitize=address", "/Zi", "/Od" },
}

local function is_local_drive_path(path)
  return type(path) == "string"
    and path:match("^%a:[/\\]") ~= nil
    and not path:find(":", 3, true)
    and not path:find("[%z\1-\31\127]")
end

local function sanitize_dir_list(value)
  if type(value) ~= "string" or value == "" then
    return nil
  end

  local kept = {}

  for entry in vim.gsplit(value, ";", { plain = true, trimempty = true }) do
    if is_local_drive_path(entry) then
      local real = uv.fs_realpath(entry)

      if real and is_local_drive_path(real) then
        kept[#kept + 1] = real
      end
    end
  end

  return table.concat(kept, ";")
end

-- What the build takes from the environment besides its own arguments: strip extra compiler/linker option vars and
-- drop relative or network entries from INCLUDE and LIB.
function M.build_env()
  local env = {
    CL = "",
    _CL_ = "",
    LINK = "",
    _LINK_ = "",
    EXTERNAL_INCLUDE = "",
    LIBPATH = "",
    VS_UNICODE_OUTPUT = "",
  }

  local inc = sanitize_dir_list(uv.os_getenv("INCLUDE"))

  if inc then
    env.INCLUDE = inc
  end

  local lib = sanitize_dir_list(uv.os_getenv("LIB"))

  if lib then
    env.LIB = lib
  end

  return env
end

function M.is_process_dead(pid)
  local _, _, err = uv.kill(pid, 0)

  return err == "ESRCH"
end

-- The cl of the toolset the MSVC environment names (Neovim's, from a Developer prompt or the captured one in
-- lua/features/lang/c/msvc_toolchain/developer_environment.lua), by its full path: PATH can list folders other
-- users may write before the toolset's own.
function M.cl_in_toolset()
  local dir = uv.os_getenv("VCToolsInstallDir")

  if type(dir) ~= "string" or not is_local_drive_path(dir) then
    return nil
  end

  local real_dir = uv.fs_realpath(dir)

  if type(real_dir) ~= "string" or not is_local_drive_path(real_dir) then
    return nil
  end

  local host = (uv.os_uname().machine or ""):lower():find("arm") and "Hostarm64" or "Hostx64"
  local cl = vim.fs.joinpath(real_dir, "bin", host, "x64", "cl.exe")
  local st = uv.fs_stat(cl)
  local real_cl = st and st.type == "file" and uv.fs_realpath(cl) or nil

  return type(real_cl) == "string" and is_local_drive_path(real_cl) and real_cl or nil
end

-- The compilers that build SRC, in the order they are tried: cl only. Warnings fail the build (/WX), the linker's
-- too: a library for another machine is only a warning otherwise. The C runtime is linked in, so the program loads
-- no DLL but the system's own. version is what the program's `version` names its compiler.
---@param src string
function M.compilers(src)
  return {
    {
      name = "cl",
      version = "msvc",
      locate = M.cl_in_toolset,
      args = function(out, program)
        return {
          program,
          "/nologo",
          -- The object beside the build's own temporary .exe: another Neovim may be building at the same time.
          "/Fo" .. out:sub(1, -5) .. ".obj",
          "/O2",
          "/MT",
          "/GS",
          "/W4",
          "/WX",
          "/sdl",
          "/guard:cf",
          "/Fe" .. out,
          src,
          "/link",
          "/WX",
          "/DYNAMICBASE",
          "/HIGHENTROPYVA",
          "/NXCOMPAT",
          "/guard:cf",
          "/DEPENDENTLOADFLAG:0x800",
          "/CETCOMPAT",
        }
      end,
    },
  }
end

-- cl's compile switches for SRC as the build passes them, without its outputs, the source and the linker's part.
local function compile_switches(src)
  local args = M.compilers(src)[1].args("OUT.exe", CLANGD_DRIVER)
  local switches = {}

  for i = 2, #args do
    local arg = args[i]

    if arg == "/link" then
      break
    end

    if arg ~= src and not arg:find("^/F[eo]") then
      switches[#switches + 1] = arg
    end
  end

  return switches
end

-- Whether a clangd rooted at ROOT serves this repository: its root is the repository or a directory in it
-- (native/ is a root of its own, as its .clang-format is a root marker).
---@param root string?
function M.serves(root)
  if not root or root == "" then
    return false
  end

  local function spelled(path)
    return vim.fs.normalize(uv.fs_realpath(path) or path):lower()
  end

  return vim.fs.relpath(spelled(M.REPOSITORY), spelled(root)) ~= nil
end

-- The command that builds each native program and each of its tests, keyed by file, in the form clangd's
-- compilationDatabaseChanges takes. A program's tests are the .c files in tests/<program>/.
---@return table<string, { workingDirectory: string, compilationCommand: string[] }>
function M.clangd_commands()
  local commands = {}

  local function add(file, switches)
    local command = vim.list_extend({ CLANGD_DRIVER }, switches)

    command[#command + 1] = file
    commands[file] = { workingDirectory = M.REPOSITORY, compilationCommand = command }
  end

  local native = vim.fs.joinpath(M.REPOSITORY, "native")

  for name, kind in vim.fs.dir(native) do
    local program = kind == "file" and name:match("^(.+)%.c$")

    if program then
      local src = vim.fs.joinpath(native, name)
      local switches = compile_switches(src)
      local tests = vim.fs.joinpath(M.REPOSITORY, "tests", program)

      add(src, switches)
      for test, test_kind in vim.fs.dir(tests) do
        if test_kind == "file" and test:match("%.c$") then
          add(vim.fs.joinpath(tests, test), TEST_SWITCHES[test] or switches)
        end
      end
    end
  end

  return commands
end

return M
