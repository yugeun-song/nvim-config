local M = {}

-- Over SSH these tools would act on the remote host's IME.
function M.remote()
  return (vim.env.SSH_CONNECTION or "") ~= "" or (vim.env.SSH_TTY or "") ~= ""
end

-- macOS needs no installed tool: its own osascript calls Text Input Sources, by its full path, since a program of the
-- same name could come first on PATH and macOS protects /usr/bin.
local OSASCRIPT = "/usr/bin/osascript"
local MACOS_PROBE_TIMEOUT_MS = 5000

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

-- Installed switch commands, preferred first. opts.build = false: never start the Windows helper's build.
function M.english_commands(opts)
  if M.remote() then
    return {}
  end

  local candidates

  if vim.fn.has("mac") == 1 then
    candidates = { jxa(MACOS_SWITCH_JXA) }
  elseif vim.fn.has("win32") == 1 then
    -- windows_ime_helper turns the IME to its English mode and keeps the keyboard layout; im-select.exe switches
    -- layouts.
    local ime_helper = require("features.util.windows.ime_helper").path(opts)

    candidates = { { "im-select.exe", "1033" } }
    if ime_helper then
      table.insert(candidates, 1, { ime_helper, "ime-english" })
    end
  elseif vim.fn.has("wsl") == 1 then
    if require("features.editor.korean_input.wsl_bridge").resolve() then
      return {}
    end

    candidates = { { "im-select.exe", "1033" } }
  else
    local fcitx = { { "fcitx5-remote", "-c" }, { "fcitx-remote", "-c" } }
    local ibus = { { "ibus", "engine", vim.g.ibus_english_engine or "xkb:us::eng" } }

    if (vim.env.XMODIFIERS or ""):find("ibus") then
      candidates = vim.list_extend(ibus, fcitx)
    else
      candidates = vim.list_extend(fcitx, ibus)
    end
  end

  return vim.tbl_filter(function(cmd)
    return vim.fn.executable(cmd[1]) == 1
  end, candidates)
end

-- Queries that fail unless the input method runs (fcitx5-remote exits 1 without fcitx5).
local PROBES = {
  ["fcitx5-remote"] = { "fcitx5-remote", "-n" },
  ["fcitx-remote"] = { "fcitx-remote" },
  ibus = { "ibus", "engine" },
}

-- Whether cmd's input method answers; nil when it cannot be asked.
function M.answers(cmd)
  local probe = PROBES[cmd[1]]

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

function M.caps_led()
  return vim.fn.glob("/sys/class/leds/input*::capslock/brightness", true, true)[1]
end

-- What the statusline reads: im = { cmd, hangul(stdout), signals = a command that prints when to ask } and Caps Lock as a sysfs LED node (caps); or both from one
-- watcher printing <caps><ime>, a command of its own (watch_command) or Windows' helper (watch).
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

  if vim.fn.has("wsl") == 1 and require("features.editor.korean_input.wsl_bridge").resolve() then
    return { watch = "wsl" }
  end

  if vim.fn.has("linux") == 0 then
    return {}
  end

  local im = nil

  if vim.fn.executable("fcitx5-remote") == 1 then
    im = {
      cmd = { "fcitx5-remote", "-n" },
      hangul = function(out)
        return vim.trim(out) == "hangul"
      end,
      signals = vim.fn.executable("dbus-monitor") == 1 and FCITX5_SIGNALS or nil,
    }
  end

  return { im = im, caps = M.caps_led() }
end

return M
