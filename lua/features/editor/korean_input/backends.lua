local M = {}

local ibus = require("features.editor.korean_input.ibus")

-- Over SSH these tools would act on the remote host's IME.
function M.remote()
  return (vim.env.SSH_CONNECTION or "") ~= "" or (vim.env.SSH_TTY or "") ~= ""
end

-- macOS needs no installed tool: its own osascript calls Text Input Sources, by its full path, since a program of the
-- same name could come first on PATH and macOS protects /usr/bin.
local OSASCRIPT = "/usr/bin/osascript"
local MACOS_PROBE_TIMEOUT_MS = 5000
local BUS_TIMEOUT_MS = 500

local function jxa(script)
  return { OSASCRIPT, "-l", "JavaScript", "-e", script }
end

-- Selects the English layout used last (ABC, U.S., Dvorak). Only an enabled source can be selected, and that one may
-- have been removed since; then the ASCII-capable source used last is tried. An error ends osascript with exit code 1.
local MACOS_SWITCH_JXA = [==[
ObjC.import("Carbon");
const noErr = 0;
const selected = (source) => Number($.TISSelectInputSource(source)) === noErr;
if (!selected($.TISCopyCurrentASCIICapableKeyboardLayoutInputSource())
    && !selected($.TISCopyCurrentASCIICapableKeyboardInputSource())) {
  throw new Error("macOS selected no English input source: enable ABC or U.S. in the keyboard settings");
}
]==]

-- sourceId() gives a source's ID, or "" when it cannot be read. TISGetInputSourceProperty returns a bare pointer;
-- CFMakeCollectable, which returns its argument unchanged, is bound here only to give it an object's type.
local MACOS_SOURCE_ID_JXA = [==[
ObjC.import("AppKit");
ObjC.import("Carbon");
ObjC.bindFunction("CFMakeCollectable", ["id", ["void *"]]);
const sourceId = (source) => {
  const id = ObjC.unwrap($.CFMakeCollectable($.TISGetInputSourceProperty(source, $.kTISPropertyInputSourceID)));
  return typeof id === "string" ? id : "";
};
]==]

-- Prints Caps Lock and the IME as two digits, 1 for on and for Hangul, or - for an IME that cannot be read. It prints
-- on a change, and every few seconds, since the first write after Neovim closes the pipe ends it. A process sees another
-- program's switch only after its run loop ran, so each turn runs the loop once without waiting. The turns stay inside
-- this process: macOS gives Caps Lock changes only to programs allowed to watch the keyboard.
local MACOS_WATCH_JXA = MACOS_SOURCE_ID_JXA
  .. [==[
const intervalSeconds = 0.05;
const turnsBetweenWrites = 100;
const capsLockFlag = 1 << 16;
const utf8 = 4;
const out = $.NSFileHandle.fileHandleWithStandardOutput;
let last = "";
let turns = 0;
for (;;) {
  $.CFRunLoopRunInMode($.kCFRunLoopDefaultMode, 0, false);
  const id = sourceId($.TISCopyCurrentKeyboardInputSource());
  const caps = Number($.NSEvent.modifierFlags) & capsLockFlag ? "1" : "0";
  const ime = id === "" ? "-" : /Korean|Gureum\.han/.test(id) ? "1" : "0";
  if (caps + ime !== last || ++turns >= turnsBetweenWrites) {
    last = caps + ime;
    turns = 0;
    out.writeData($(last + "\n").dataUsingEncoding(utf8));
  }
  delay(intervalSeconds);
}
]==]

-- Prints the current source's ID and the English layout's, changing nothing.
local MACOS_PROBE_JXA = MACOS_SOURCE_ID_JXA
  .. [==[
[$.TISCopyCurrentKeyboardInputSource(), $.TISCopyCurrentASCIICapableKeyboardLayoutInputSource()].map(sourceId).join("\n");
]==]

-- For :FeatureStatus: the current source's ID and the English layout's, or nil and why macOS did not answer.
function M.macos_sources()
  local ok, res = pcall(function()
    return vim.system(jxa(MACOS_PROBE_JXA), { text = true, timeout = MACOS_PROBE_TIMEOUT_MS }):wait()
  end)

  if not ok then
    return nil, tostring(res)
  end

  local current, english = (res.stdout or ""):match("^(%w[^\n]*)\n(%w[^\n]*)\n?$")

  if res.code ~= 0 or not current then
    local why = vim.trim(res.stderr or "")

    return nil, ("osascript: exit code %d, %s"):format(res.code, why ~= "" and why or "no input source IDs")
  end

  return { current = current, english = english }
end

-- Switches the Windows keyboard layout.
local IM_SELECT = { program = "im-select.exe", argv = { "im-select.exe", "1033" } }

-- The variables that name a session's input method. GLFW_IM_MODULE is not one: it says "ibus" for fcitx5 too.
local SETTINGS = { "XMODIFIERS", "GTK_IM_MODULE", "QT_IM_MODULE" }

local function is_ibus_set()
  for _, name in ipairs(SETTINGS) do
    local value = vim.env[name] or ""

    if value:find("fcitx", 1, true) then
      return false
    elseif value:find("ibus", 1, true) then
      return true
    end
  end
end

local function has_linux_gui_im()
  if (vim.env.WAYLAND_DISPLAY or "") == "" and (vim.env.DISPLAY or "") == "" then
    return false
  end

  return is_ibus_set() ~= nil
end

-- Containers on a WSL2 host share the WSL2 kernel (has("wsl") == 1) and run Linux input methods, never Windows' IME.
local function use_wsl_host()
  if vim.fn.has("wsl") == 0 then
    return false
  end

  local wsl_bridge = require("features.editor.korean_input.wsl_bridge")

  if wsl_bridge.in_container() then
    return false
  end

  if (vim.uv.os_getenv("NVIM_WSL_UI_PID") or "") ~= "" then
    return true
  end

  if not wsl_bridge.interop_enabled() and has_linux_gui_im() then
    return false
  end

  return true
end

-- Asks the session bus itself, which starts no program.
local function bus_query(method, argument)
  return {
    "dbus-send",
    "--session",
    "--print-reply",
    "--dest=org.freedesktop.DBus",
    "/org/freedesktop/DBus",
    "org.freedesktop.DBus." .. method,
    argument,
  }
end

-- Whether IBus runs and fcitx5 does not. The session bus is asked, not fcitx5-remote, which would start fcitx5.
local function is_only_ibus_running()
  local ok, res = pcall(function()
    return vim.system(bus_query("ListNames"), { text = true, timeout = BUS_TIMEOUT_MS }):wait()
  end)

  if not ok or res.code ~= 0 then
    return false
  end

  -- fcitx5 takes IBus' name as well.
  return res.stdout:find('"org.freedesktop.IBus"', 1, true) ~= nil
    and res.stdout:find('"org.fcitx.Fcitx5"', 1, true) == nil
end

local ibus_session = nil

-- Whether IBus is this session's input method: the settings name it, or without any, only IBus runs or is installed.
-- fcitx5 goes first where that leaves both. In an IBus session fcitx5-remote must not run at all: D-Bus starts fcitx5
-- for it, which ends IBus.
local function is_ibus_session()
  if ibus_session == nil then
    if vim.fn.executable("ibus") == 0 then
      ibus_session = false
    else
      ibus_session = is_ibus_set()
    end

    if ibus_session == nil and vim.fn.executable("fcitx5-remote") == 1 then
      ibus_session = is_only_ibus_running()
    elseif ibus_session == nil then
      ibus_session = vim.fn.executable("fcitx-remote") == 0
    end
  end

  return ibus_session
end

-- Installed switch commands, preferred first, each { program, argv }. opts.build = false: never start the Windows
-- helper's build.
function M.english_commands(opts)
  if M.remote() then
    return {}
  end

  local candidates

  if vim.fn.has("mac") == 1 then
    candidates = { { program = OSASCRIPT, argv = jxa(MACOS_SWITCH_JXA) } }
  elseif vim.fn.has("win32") == 1 then
    -- windows_ime_helper turns the IME to its English mode and keeps the keyboard layout; im-select.exe switches
    -- layouts.
    local ime_helper = require("features.util.windows.ime_helper").path(opts)

    candidates = { IM_SELECT }
    if ime_helper then
      table.insert(candidates, 1, { program = ime_helper, argv = { ime_helper, "ime-english" } })
    end
  elseif use_wsl_host() then
    if require("features.editor.korean_input.wsl_bridge").resolve({ probe = false }) then
      return {}
    end

    candidates = { IM_SELECT }
  elseif is_ibus_session() then
    candidates = { { program = "ibus", argv = ibus.switch_command() } }
  else
    candidates = {
      { program = "fcitx5-remote", argv = { "fcitx5-remote", "-c" } },
      { program = "fcitx-remote", argv = { "fcitx-remote", "-c" } },
      { program = "ibus", argv = ibus.switch_command() },
    }
  end

  return vim.tbl_filter(function(cmd)
    return vim.fn.executable(cmd.program) == 1
  end, candidates)
end

-- Queries that fail unless the input method runs (fcitx5-remote exits 1 without fcitx5).
local PROBES = {
  ["fcitx5-remote"] = { "fcitx5-remote", "-n" },
  ["fcitx-remote"] = { "fcitx-remote" },
  ibus = { "ibus", "engine" },
}

-- Whether program's input method answers; nil when it cannot be asked.
function M.answers(program)
  local probe = PROBES[program]

  if not probe then
    return nil
  end

  local ok, res = pcall(function()
    return vim.system(probe, { text = true }):wait(2000)
  end)

  return ok and res.code == 0 and vim.trim(res.stdout or "") ~= ""
end

-- Prints a line when fcitx5 changes its tray icon, which it does on every input method switch. The match lets only
-- that signal through: it holds no typed text.
local FCITX5_SIGNALS = {
  "dbus-monitor",
  "--session",
  "type='signal',interface='org.kde.StatusNotifierItem',member='NewIcon'",
}

-- Prints "boolean true" with a tray. Without one, fcitx5 sends no such signal.
local HAS_TRAY = bus_query("NameHasOwner", "string:org.kde.StatusNotifierWatcher")

local CAPS_LED_GLOBS = {
  "input*::capslock/brightness",
  "*::capslock/brightness",
  "*capslock*/brightness",
}

function M.caps_led(leds_root)
  local root = leds_root or "/sys/class/leds"

  for _, pattern in ipairs(CAPS_LED_GLOBS) do
    for _, path in ipairs(vim.fn.glob(vim.fs.joinpath(root, pattern), true, true)) do
      local st = vim.uv.fs_stat(path)

      if st and st.type == "file" then
        return path
      end
    end
  end

  return nil
end

-- Whether the kernel keeps the LED's state itself, as it does for a keyboard's own (inputN). Another driver may have to
-- ask its hardware.
function M.answers_from_memory(caps_led)
  return caps_led:find("/input%d+::") ~= nil
end

-- What the statusline reads. Linux: Caps Lock from a sysfs LED node (caps), and the IME by asking
-- (im = { cmd, hangul(stdout), signals = a command that prints when to ask, has_tray = one that tells whether signals
-- come }) or from IBus' own bus (ibus = true).
-- Elsewhere both from one watcher printing <caps><ime>, a command of its own (watch_command) or Windows' helper (watch).
function M.indicators()
  if M.remote() then
    return {}
  end

  if vim.fn.has("mac") == 1 then
    return { watch_command = vim.fn.executable(OSASCRIPT) == 1 and jxa(MACOS_WATCH_JXA) or nil }
  end

  -- Windows: one windows_ime_helper prints Caps Lock and the IME's mode as two digits, at start and on every change.
  -- While it is still being built, the indicators are there and start when it lands.
  if vim.fn.has("win32") == 1 then
    local ime_helper = require("features.util.windows.ime_helper")

    return (ime_helper.path() or ime_helper.is_building()) and { watch = true } or {}
  end

  if use_wsl_host() then
    local wsl_bridge = require("features.editor.korean_input.wsl_bridge")

    if wsl_bridge.resolve({ probe = false }) or wsl_bridge.can_discover() then
      return { watch = "wsl" }
    end

    return {}
  end

  if vim.fn.has("linux") == 0 then
    return {}
  end

  local caps = M.caps_led()

  if is_ibus_session() then
    return { ibus = ibus.can_watch() or nil, caps = caps }
  end

  local im = nil

  if vim.fn.executable("fcitx5-remote") == 1 then
    im = {
      cmd = { "fcitx5-remote", "-n" },
      hangul = function(out)
        local name = vim.trim(out)

        -- fcitx5 names none while no window it serves has the focus.
        if name == "" then
          return nil
        end

        return name == "hangul"
      end,
    }

    if vim.fn.executable("dbus-monitor") == 1 then
      im.signals, im.has_tray = FCITX5_SIGNALS, HAS_TRAY
    end
  end

  return { im = im, caps = caps }
end

return M
