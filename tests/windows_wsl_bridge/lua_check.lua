-- Cross-platform Lua checks for the WSL bridge modules, validators, wt.exe escaping, WSL-side IME bridge,
-- and zero-cost behavior off Windows. Runs in a throwaway XDG root on any system:
--   nvim -l tests/windows_wsl_bridge/lua_check.lua
local script = vim.fs.normalize(vim.fn.fnamemodify(arg[0], ":p"))
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(script)))

if not os.getenv("WSL_BRIDGE_TEST_ROOT") then
  local root = vim.fn.tempname() .. "-wsl-bridge"
  local env = { WSL_BRIDGE_TEST_ROOT = root }

  for _, kind in ipairs({ "CONFIG", "DATA", "STATE", "CACHE" }) do
    env["XDG_" .. kind .. "_HOME"] = vim.fs.joinpath(root, kind:lower())
  end

  local res = vim.system({ vim.v.progpath, "-l", script }, { env = env, text = true }):wait()

  io.stdout:write(res.stdout or "")
  io.stderr:write(res.stderr or "")
  vim.fs.rm(root, { recursive = true, force = true })
  vim.cmd.cquit(res.code)
end

package.path = vim.fs.joinpath(repo, "lua", "?.lua")
  .. ";"
  .. vim.fs.joinpath(repo, "lua", "?", "init.lua")
  .. ";"
  .. package.path

local wsl = require("features.util.windows.wsl")
local wsl_bridge = require("features.util.windows.wsl_bridge")
local ime_wsl_bridge = require("features.editor.korean_input.wsl_bridge")

local failures = 0
local WIN = vim.fn.has("win32") == 1

local function check(ok, what)
  failures = failures + (ok and 0 or 1)
  print((ok and "PASS " or "FAIL ") .. what)
end

-- 1. Distro parser: English, Korean localized header, UTF-16LE BOM, spaces in name.
local utf8_sample =
  "  NAME            STATE           VERSION\r\n* archlinux       Running         2\r\n  Ubuntu 24.04    Stopped         2\r\n"

local parsed = wsl.parse_distro_list(utf8_sample)

check(#parsed == 2, "parse_distro_list count: " .. #parsed)
check(
  parsed[1]
    and parsed[1].name == "archlinux"
    and parsed[1].default == true
    and parsed[1].state == "Running"
    and parsed[1].version == 2,
  "parsed default archlinux"
)

check(
  parsed[2]
    and parsed[2].name == "Ubuntu 24.04"
    and parsed[2].default == false
    and parsed[2].state == "Stopped"
    and parsed[2].version == 2,
  "parsed space-containing distro"
)

check(wsl.default_distro(parsed) == "archlinux", "default_distro picks starred")

local function encode_utf16le(text)
  local out = {}
  local i = 1
  local len = #text

  while i <= len do
    local b = text:byte(i)
    local cp

    if b < 0x80 then
      cp = b
      i = i + 1
    elseif b < 0xE0 and i + 1 <= len then
      local b2 = text:byte(i + 1)

      cp = (b - 0xC0) * 64 + (b2 - 0x80)
      i = i + 2
    elseif b < 0xF0 and i + 2 <= len then
      local b2, b3 = text:byte(i + 1, i + 2)

      cp = (b - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80)
      i = i + 3
    elseif i + 3 <= len then
      local b2, b3, b4 = text:byte(i + 1, i + 3)

      cp = (b - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80)
      i = i + 4
    else
      cp = 0xFFFD
      i = i + 1
    end

    if cp < 0x10000 then
      out[#out + 1] = string.char(cp % 256, math.floor(cp / 256))
    else
      local v = cp - 0x10000
      local hi = 0xD800 + math.floor(v / 1024)
      local lo = 0xDC00 + (v % 1024)

      out[#out + 1] = string.char(hi % 256, math.floor(hi / 256), lo % 256, math.floor(lo / 256))
    end
  end

  return table.concat(out)
end

local ko_text = "  이름            상태           버전\r\n* archlinux       실행 중         2\r\n"
local ko_utf16 = "\255\254" .. encode_utf16le(ko_text)
local ko_parsed = wsl.parse_distro_list(ko_utf16)

check(
  #ko_parsed == 1 and ko_parsed[1].name == "archlinux" and ko_parsed[1].default == true,
  "parse_distro_list handles UTF-16LE + BOM + localized header"
)

local pair_text = "* archlinux       Running \240\159\152\128      2\r\n"
local pair_parsed = wsl.parse_distro_list("\255\254" .. encode_utf16le(pair_text))

check(
  #pair_parsed == 1 and pair_parsed[1].name == "archlinux" and pair_parsed[1].version == 2,
  "parse_distro_list handles UTF-16LE surrogate pairs"
)

for _, bad_utf16 in ipairs({ "\255\254\0\216", "\255\254\0\220", "\255\254\0", "\0\216" }) do
  check(type(wsl.parse_distro_list(bad_utf16)) == "table", "parse_distro_list survives malformed UTF-16LE")
end

check(#wsl.parse_distro_list("") == 0 and #wsl.parse_distro_list(nil) == 0, "empty distro list")

-- 2. Validators.
check(wsl.validate_distro("archlinux") and wsl.validate_distro("Ubuntu 24.04"), "valid distros")
for _, bad in ipairs({
  "",
  "-d",
  " arch",
  "arch ",
  "arch;id",
  "arch/b",
  "arch\\b",
  'arch"b',
  "arch\nb",
  ("a"):rep(130),
}) do
  check(not wsl.validate_distro(bad), ("rejects distro %q"):format(bad))
end

check(wsl.validate_linux_dir("~") and wsl.validate_linux_dir("/home/user/a & b"), "valid linux dirs")
for _, bad in ipairs({ "", "rel", "~user", "/tmp\nid", "/tmp\0id" }) do
  check(not wsl.validate_linux_dir(bad), ("rejects dir %q"):format(bad))
end

check(
  wsl.validate_linux_nvim("nvim")
    and wsl.validate_linux_nvim("/usr/bin/nvim")
    and wsl.validate_linux_nvim("/opt/nvim/nvim-0.13"),
  "valid linux nvim"
)

for _, bad in ipairs({
  "",
  "sh",
  "/bin/sh",
  "/mnt/c/nvim/nvim",
  "/usr/bin/nvim;id",
  'nvim"x',
  "nvim --cmd",
  "/usr/../bin/nvim",
  "/usr/./bin/nvim",
  "/usr/..",
  "/bin/nvim\nid",
}) do
  check(not wsl.validate_linux_nvim(bad), ("rejects nvim %q"):format(bad))
end

check(wsl.validate_linux_file("src/a;b & $(id).c"), "valid linux file")
check(not wsl.validate_linux_file("") and not wsl.validate_linux_file("a\nb"), "rejects empty/control linux file")

-- 3. wt.exe command builder encodes dir/files as base64 and forbids ';' across all arguments.
if not WIN then
  local wt_argv, wt_err = wsl.build_wt_command("C:\\Neovim\\bin\\nvim.exe", "C:\\cfg\\scripts\\wsl.lua", {
    distro = "archlinux",
    dir = "/tmp/a;b & $(calc) 한글",
    nvim = "/usr/bin/nvim",
    files = { "x;y.c", "한글 파일.h" },
    wt_exe = "C:\\WindowsApps\\wt.exe",
  })

  check(wt_argv ~= nil and not wt_err, "build_wt_command succeeds on hostile Linux paths")
  local has_semi = false

  for _, part in ipairs(wt_argv or {}) do
    if part:find(";", 1, true) then
      has_semi = true
    end
  end

  check(not has_semi, "wt.exe argv contains zero semicolons")
end

-- 4. WSL-side IME bridge env validation & stdout protocol parser.
local valid_cfg, verr = ime_wsl_bridge._validate_env(
  "12345",
  "/mnt/c/Users/user/AppData/Local/nvim-data/nvim-config/windows_ime_helper",
  "windows_ime_helper-193cd248da984790-10beb.exe"
)

check(valid_cfg ~= nil and not verr and valid_cfg.ui_pid == "12345", "validates WSL IME bridge env")
for _, bad in ipairs({
  { "0", "/mnt/c/a/nvim-config/windows_ime_helper", "windows_ime_helper-1-2.exe" },
  { "abc", "/mnt/c/a/nvim-config/windows_ime_helper", "windows_ime_helper-1-2.exe" },
  { "123", "relative/nvim-config/windows_ime_helper", "windows_ime_helper-1-2.exe" },
  { "123", "/mnt/c/../evil/nvim-config/windows_ime_helper", "windows_ime_helper-1-2.exe" },
  { "123", "/mnt/c/Windows/System32", "windows_ime_helper-1-2.exe" },
  { "123", "/mnt/c/a/nvim-config/windows_ime_helper", "cmd.exe" },
  { "123", "/mnt/c/a/nvim-config/windows_ime_helper", "../windows_ime_helper-1-2.exe" },
}) do
  check(ime_wsl_bridge._validate_env(bad[1], bad[2], bad[3]) == nil, ("refuses IME env %s / %s"):format(bad[2], bad[3]))
end

check(
  ime_wsl_bridge._validate_env("12345", "/mnt/c/a/nvim-config/windows_ime_helper", "windows_ime_helper-1-2.exe").target
    == "12345",
  "env target is ui_pid"
)

local sample_mounts = table.concat({
  "none /mnt/wsl tmpfs rw,relatime 0 0",
  "C:\\134 /mnt/c 9p rw,noatime,aname=drvfs;path=C:\\;uid=1000;gid=1000 0 0",
  "drvfs /windrive/d\\040disk drvfs rw,path=D:\\134,uid=1000 0 0",
  "\\\\server\\share /mnt/share 9p rw,aname=drvfs;path=\\\\server\\share;uid=1000 0 0",
}, "\n")

local mounts = ime_wsl_bridge._parse_drvfs_mounts(sample_mounts)

check(
  mounts.c == "/mnt/c" and mounts.d == "/windrive/d disk" and vim.tbl_count(mounts) == 2,
  "parses local drvfs mounts and skips UNC shares"
)

check(
  ime_wsl_bridge._windows_to_wsl_path("C:\\Users\\홍길동\\AppData\\Local", mounts)
    == "/mnt/c/Users/홍길동/AppData/Local",
  "converts Korean Windows LocalAppData path to WSL mount path"
)

check(
  ime_wsl_bridge._windows_to_wsl_path("d:/custom/data/", mounts) == "/windrive/d disk/custom/data",
  "converts non-C drive with space in mountpoint"
)

for _, bad_win in ipairs({
  "",
  "relative\\path",
  "\\rooted\\path",
  "\\\\server\\share\\dir",
  "C:\\Users\\a:stream\\Local",
  "C:\\Users\\..\\Local",
  "E:\\unmounted\\Local",
  "C:\\Users\\bad\nchar",
}) do
  check(ime_wsl_bridge._windows_to_wsl_path(bad_win, mounts) == nil, ("refuses Windows path %q"):format(bad_win))
end

local cmd_utf16 = "\255\254"
  .. encode_utf16le("LOCALAPPDATA=C:\\Users\\홍길동\\AppData\\Local\r\nNVIM_APPNAME=custom-nvim\r\n")

local parsed_vars = ime_wsl_bridge._parse_cmd_set_utf16le(cmd_utf16)
local cand_dirs = ime_wsl_bridge._candidate_helper_dirs(parsed_vars, mounts)

check(
  #cand_dirs == 2
    and cand_dirs[1] == "/mnt/c/Users/홍길동/AppData/Local/custom-nvim-data/nvim-config/windows_ime_helper"
    and cand_dirs[2] == "/mnt/c/Users/홍길동/AppData/Local/nvim-data/nvim-config/windows_ime_helper",
  "builds primary and fallback WSL helper directories from UTF-16LE cmd.exe output"
)

local hostile_dirs = ime_wsl_bridge._candidate_helper_dirs({
  localappdata = "C:\\Users\\user\\AppData\\Local",
  nvim_appname = "../evil",
}, mounts)

check(
  #hostile_dirs == 1 and hostile_dirs[1] == "/mnt/c/Users/user/AppData/Local/nvim-data/nvim-config/windows_ime_helper",
  "sanitizes traversal NVIM_APPNAME to default nvim-data"
)

local accept_output = require("features.util.windows.input_state_watcher").accept_output
local lines, rest, why = accept_output("", "10\n")

check(#lines == 1 and lines[1] == "10" and rest == "" and not why, "IME accept_output valid line")
lines, rest, why = accept_output("", "bad\n")
check(why ~= nil and rest == "", "IME accept_output rejects invalid line")

-- 5. Zero-cost checks off Windows.
if not WIN then
  local spec = dofile(vim.fs.joinpath(repo, "lua", "plugins", "util", "wsl.lua"))
  local p, pwhy = wsl_bridge.path()

  check(type(spec) == "table" and next(spec) == nil, "plugins/util/wsl.lua returns {} off Windows")
  check(wsl.is_available() == false, "wsl.is_available() is false off Windows")
  check(p == nil and pwhy == "Windows only", "wsl_bridge.path() does nothing off Windows")
  check(
    not vim.uv.fs_stat(require("features.util.storage").path("data", "windows_wsl_bridge")),
    "no bridge directory created off Windows"
  )
end

-- 6. Direct connection defaults (no history table, host UI matching).
check(wsl.recent == nil, "wsl.recent history API is removed")
local prev_neovide = vim.g.neovide

vim.g.neovide = nil
check(wsl.default_mode(true) == "tui", "default_mode uses tui in terminal host even when neovide exists")
vim.g.neovide = true
check(wsl.default_mode(true) == "gui", "default_mode uses gui in Neovide host when neovide exists")
check(wsl.default_mode(false) == "tui", "default_mode falls back to tui without neovide executable")
vim.g.neovide = prev_neovide

-- 7. WSL2 Linux container isolation and dynamic path/tool discovery + safe fallbacks.
local scratch = vim.fs.joinpath(os.getenv("WSL_BRIDGE_TEST_ROOT"), "dynamic")

vim.fn.mkdir(scratch, "p")

local marker_path = vim.fs.joinpath(scratch, "containerenv")

check(ime_wsl_bridge._is_container({
  env_container = "",
  marker_files = { marker_path },
  cgroup_text = "0::/init.scope\n",
}) == false, "bare WSL2 systemd init.scope is not misclassified as a container")

check(ime_wsl_bridge._is_container({
  env_container = "podman",
  marker_files = { marker_path },
  cgroup_text = "0::/init.scope\n",
}) == true, "detects container from $container environment variable")

check(ime_wsl_bridge._is_container({
  env_container = "",
  marker_files = { marker_path },
  cgroup_text = "0::/machine.slice/libpod-8f2a1c.scope/container\n",
}) == true, "detects rootless podman container from cgroup on WSL2")

vim.fn.writefile({}, marker_path)
check(ime_wsl_bridge._is_container({
  env_container = "",
  marker_files = { marker_path },
  cgroup_text = "0::/\n",
}) == true, "detects container from /.containerenv or /.dockerenv marker file")

local d_drive = vim.fs.joinpath(scratch, "mnt_d")
local custom_sys32 = vim.fs.joinpath(d_drive, "WINNT", "system32")
local custom_cmd = vim.fs.joinpath(custom_sys32, "CMD.EXE")
local fake_cmd_dir = vim.fs.joinpath(d_drive, "NotPe", "System32")

local function write_bin(path, bytes)
  local f = assert(io.open(path, "wb"))

  f:write(bytes)
  f:close()
end

vim.fn.mkdir(custom_sys32, "p")
vim.fn.mkdir(fake_cmd_dir, "p")
write_bin(custom_cmd, "MZ\144\0")
write_bin(vim.fs.joinpath(fake_cmd_dir, "cmd.exe"), "#!/bin/sh\n")

local real_d = vim.uv.fs_realpath(d_drive) or d_drive
local custom_mounts = { d = (real_d:gsub("\\", "/")) }
local found_cmd = ime_wsl_bridge._find_windows_cmd(custom_mounts, {})

check(
  found_cmd ~= nil and vim.fs.normalize(found_cmd):lower() == vim.fs.normalize(custom_cmd):lower(),
  "dynamically discovers non-C:\\Windows System32\\cmd.exe with PE validation"
)

local empty_drive = vim.fs.joinpath(scratch, "mnt_e")

vim.fn.mkdir(empty_drive, "p")
check(
  ime_wsl_bridge._find_windows_cmd({ e = ((vim.uv.fs_realpath(empty_drive) or empty_drive):gsub("\\", "/")) }, {})
    == nil,
  "returns nil cleanly when no valid PE cmd.exe exists on mounted drives"
)

local backends = require("features.editor.korean_input.backends")
local leds_dir = vim.fs.joinpath(scratch, "leds")
local generic_led = vim.fs.joinpath(leds_dir, WIN and "usb-capslock" or "tpacpi::capslock")

vim.fn.mkdir(generic_led, "p")
check(backends.caps_led(leds_dir) == nil, "caps_led returns nil cleanly when no brightness file exists")

local generic_brightness = vim.fs.joinpath(generic_led, "brightness")

vim.fn.writefile({ "0" }, generic_brightness)
check(
  vim.fs.normalize(backends.caps_led(leds_dir) or "") == vim.fs.normalize(generic_brightness),
  "caps_led falls back to non-input* platform or HID LED node"
)

check(not backends.answers_from_memory(generic_brightness), "another driver's LED is read in the background")

if not WIN then
  local input_led = vim.fs.joinpath(leds_dir, "input4::capslock")
  local input_brightness = vim.fs.joinpath(input_led, "brightness")

  vim.fn.mkdir(input_led, "p")
  vim.fn.writefile({ "1" }, input_brightness)
  check(
    vim.fs.normalize(backends.caps_led(leds_dir) or "") == vim.fs.normalize(input_brightness),
    "caps_led prioritizes input*::capslock when multiple LED nodes exist"
  )

  check(backends.answers_from_memory(input_brightness), "a keyboard's own LED is read at once")
end

local qemu_user = require("features.dap.qemu.user_mode")
local sysroot_dir = vim.fs.joinpath(scratch, "aarch64-sysroot")

vim.fn.mkdir(sysroot_dir, "p")
check(qemu_user._parse_printed_sysroot("\n") == nil, "qemu sysroot parser ignores empty output")
check(qemu_user._parse_printed_sysroot("/\n") == nil, "qemu sysroot parser refuses host root /")
check(
  qemu_user._parse_printed_sysroot(sysroot_dir .. "\n") == vim.fs.normalize(sysroot_dir, { expand_env = false }),
  "qemu sysroot parser accepts existing compiler-reported sysroot directory"
)

local cuda = require("features.lang.cuda")
local win_pf = vim.fs.joinpath(scratch, "ProgramFiles")
local cuda_12_4 = vim.fs.joinpath(win_pf, "NVIDIA GPU Computing Toolkit", "CUDA", "v12.4", "include")
local cuda_12_8 = vim.fs.joinpath(win_pf, "NVIDIA GPU Computing Toolkit", "CUDA", "v12.8", "include")

vim.fn.mkdir(cuda_12_4, "p")
vim.fn.mkdir(cuda_12_8, "p")
vim.fn.writefile({ "// stub" }, vim.fs.joinpath(cuda_12_4, "cuda_runtime.h"))
vim.fn.writefile({ "// stub" }, vim.fs.joinpath(cuda_12_8, "cuda_runtime.h"))

local best_cuda = cuda._discover_toolkit({
  env = {},
  nvcc_path = "",
  is_windows = true,
  windows_roots = { win_pf },
})

check(
  best_cuda == vim.fs.normalize(vim.fs.dirname(cuda_12_8)),
  "CUDA discovery picks newest valid Windows toolkit when CUDA_PATH and PATH lack it"
)

check(cuda._discover_toolkit({
  env = {},
  nvcc_path = "",
  is_windows = false,
  unix_roots = { vim.fs.joinpath(scratch, "no_cuda") },
}) == nil, "CUDA discovery returns nil safely when no valid toolkit exists")

check(cuda._discover_toolkit({
  env = {},
  nvcc_path = "",
  is_windows = false,
  unix_roots = { vim.fs.dirname(cuda_12_8) },
}) == vim.fs.normalize(vim.fs.dirname(cuda_12_8)), "CUDA discovery searches the Unix roots off Windows")

local asm = require("features.lang.asm")
local server_keys = asm.server_keys(true)
local c_buf = vim.api.nvim_create_buf(false, true)

vim.bo[c_buf].filetype = "c"
asm.setup()
local buf_maps = {}

for _, m in ipairs(vim.api.nvim_buf_get_keymap(c_buf, "n")) do
  buf_maps[m.lhs] = m.callback
end

check(
  #server_keys == 3
    and rawequal(server_keys[1][2], buf_maps.gd)
    and rawequal(server_keys[2][2], buf_maps.gr)
    and rawequal(server_keys[3][2], buf_maps.K),
  "asm server_keys(true) and FileType buffer maps share identical closures"
)

vim.api.nvim_buf_delete(c_buf, { force = true })

print(("== %d failed"):format(failures))
vim.cmd.cquit(failures == 0 and 0 or 1)
