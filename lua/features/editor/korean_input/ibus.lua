-- IBus on Linux: the switch to English, and the 한/EN mark. ibus-hangul keeps Hangul and English as two modes inside
-- one engine, and `ibus engine` names the engine only.
local M = {}

-- The hangul engine is set again rather than replaced by an English one: that starts it anew in its English mode, and
-- the Hangul key, which only this engine knows, still works. A hangul engine set to start in Hangul, or one without an
-- English mode, is left for the English engine, as is any other input method. A keyboard layout (xkb:...) already types
-- English. $1 is vim.g.ibus_english_engine, used whenever it is set.
-- `ibus engine NAME` also fails when only its setxkbmap did (on Wayland, say), so the engine is read back.
local SWITCH_SCRIPT = [[
chosen=$1
schema=org.freedesktop.ibus.engine.hangul
engine=$(ibus engine) || exit 1

if [ -z "$chosen" ]; then
  case $engine in
    xkb:*) exit 0 ;;
    hangul)
      if command -v dbus-send >/dev/null &&
        [ "$(gsettings get $schema initial-input-mode)" != "'hangul'" ] &&
        [ "$(gsettings get $schema disable-latin-mode)" != true ]; then
        exec dbus-send --address="$(ibus address)" --print-reply --dest=org.freedesktop.IBus \
          /org/freedesktop/IBus org.freedesktop.IBus.SetGlobalEngine string:hangul
      fi
      ;;
  esac
fi

english=${chosen:-xkb:us::eng}
[ "$engine" = "$english" ] && exit 0
ibus engine "$english"
[ "$(ibus engine)" = "$english" ]
]]

-- Prints the daemon's address and the engine (nothing after the word before the first one is set), then what dbus-monitor
-- shows. IBus' own bus also carries every key typed: these matches let only messages through that hold none, namely the
-- engine's and its mode's signals, and the question of ENGINE_QUERY.
local WATCH_SCRIPT = [[
address=$(ibus address)
echo "address $address"
echo "engine $(ibus engine)"
exec dbus-monitor --address "$address" \
  "type='signal',interface='org.freedesktop.IBus',member='GlobalEngineChanged'" \
  "type='signal',interface='org.freedesktop.IBus.Engine',member='RegisterProperties'" \
  "type='signal',interface='org.freedesktop.IBus.Engine',member='UpdateProperty'" \
  "type='method_call',path='/org/freedesktop/IBus',interface='org.freedesktop.DBus.Properties',member='Get'"
]]

local ENGINE_QUERY = {
  "--print-reply",
  "--dest=org.freedesktop.IBus",
  "/org/freedesktop/IBus",
  "org.freedesktop.DBus.Properties.Get",
  "string:org.freedesktop.IBus",
  "string:GlobalEngine",
}

local HANGUL_ENGINE = "hangul"
local CHECK_INTERVAL_MS = 1000
local CHECK_TIMEOUT_MS = 1000
-- Doubled each time until a check succeeds: IBus may be installed and never run.
local RESTART_DELAY_MS = 2000
local MAX_RESTART_DELAY_MS = 32000
-- One check may find its predecessor's echo unread: after a long command in Neovim timers run before pipes are read.
local MAX_MISSED_CHECKS = 2

function M.switch_command()
  return { "sh", "-c", SWITCH_SCRIPT, "ibus-english", vim.g.ibus_english_engine or "" }
end

function M.can_watch()
  return vim.fn.executable("dbus-monitor") == 1 and vim.fn.executable("dbus-send") == 1
end

-- Reads the watch script's output line by line. handlers: address(text), engine(name), mode(is_hangul), and echo() for a
-- question of ENGINE_QUERY that passed the bus.
function M.new_reader(handlers)
  local pending = ""
  local is_engine_next = false
  -- Inside the InputMode property: its fields' indentation, and how many numbers are left up to its state (its type
  -- comes first).
  local indent, numbers_left

  local function on_line(line)
    local word, value = line:match("^(%l+) (.*)$")

    if word == "address" or word == "engine" then
      handlers[word](value)

      return
    end

    -- A message's first line; the lines of its content are indented.
    if word then
      is_engine_next = line:find("member=GlobalEngineChanged", 1, true) ~= nil
      indent = nil
      if line:find("member=Get", 1, true) then
        handlers.echo()
      end

      return
    end

    local spaces, text = line:match('^(%s+)string "(.*)"$')

    if text and is_engine_next then
      is_engine_next = false
      handlers.engine(text)
    elseif text == "InputMode" then
      indent, numbers_left = spaces, 2
    elseif indent then
      local number = line:match("^" .. indent .. "uint32 (%d+)$")

      if number then
        numbers_left = numbers_left - 1
        if numbers_left == 0 then
          indent = nil
          handlers.mode(number == "1")
        end
      end
    end
  end

  return function(data)
    pending = pending .. data

    while true do
      local line, rest = pending:match("^([^\n]*)\n(.*)$")

      if not line then
        return
      end

      pending = rest
      on_line(line)
    end
  end
end

-- Follows the mode between start() and stop(): on_mode(true) for Hangul, on_mode(false) for English, on_mode(nil) while
-- it is not known (the hangul engine tells its mode only when it changes or gets the focus).
-- A signal shows a change at once, but none comes when the engine dies, the daemon hangs or dbus-monitor stops. So the
-- engine is asked every second, and dbus-monitor must show that question: this proves every part that a signal passes.
-- When one fails, the mode is unknown and all of it starts anew.
function M.new_watcher(on_mode)
  local watcher = {}
  local timer = assert(vim.uv.new_timer())
  local is_wanted = false
  local restart_delay = RESTART_DELAY_MS
  -- The running dbus-monitor and what is known of it. What a former one still says is dropped.
  local current = nil

  local function close(session)
    current = nil
    timer:stop()
    if session.process then
      -- A stopped process ignores SIGTERM until it goes on.
      pcall(session.process.kill, session.process, "sigkill")
    end
  end

  local function fail(session)
    if current ~= session then
      return
    end

    close(session)
    on_mode(nil)
    vim.defer_fn(function()
      if is_wanted then
        watcher.start()
      end
    end, restart_delay)

    restart_delay = math.min(restart_delay * 2, MAX_RESTART_DELAY_MS)
  end

  local function set_mode(session, is_hangul)
    session.is_mode_known = is_hangul ~= nil
    on_mode(is_hangul)
  end

  local function on_engine(session, name)
    local former = session.engine

    session.engine = name
    if name == "" then
      set_mode(session, nil)
    elseif name ~= HANGUL_ENGINE then
      set_mode(session, false)
    elseif not session.is_mode_known or (former and former ~= HANGUL_ENGINE) then
      set_mode(session, nil)
    end
  end

  local function check(session)
    if session.is_echo_due then
      session.missed = session.missed + 1
      if session.missed >= MAX_MISSED_CHECKS then
        return fail(session)
      end
    end

    session.is_echo_due = true
    if not session.address or session.is_asking then
      return
    end

    session.is_asking = true
    local signals_before = session.signals
    local command = vim.list_extend({ "dbus-send", "--address=" .. session.address }, ENGINE_QUERY)

    local function on_exit(res)
      session.is_asking = false
      if current ~= session then
        return
      end

      -- A signal that came meanwhile is newer than this answer, or as new.
      local is_outdated = session.signals ~= signals_before

      if res.code == 0 and is_outdated then
        return
      elseif res.code == 0 then
        -- The engine's description: its type's name, then its own.
        on_engine(session, res.stdout:match('string "IBusEngineDesc".-string "([^"]*)"') or "")
      elseif res.stderr:find("No global engine", 1, true) then
        on_engine(session, "")
      else
        fail(session)
      end
    end

    local ok = pcall(vim.system, command, { text = true, timeout = CHECK_TIMEOUT_MS }, vim.schedule_wrap(on_exit))

    if not ok then
      fail(session)
    end
  end

  function watcher.start()
    is_wanted = true
    if current then
      return
    end

    local session = { missed = 0, signals = 0, is_echo_due = false, is_asking = false, is_mode_known = false }

    current = session

    local read = M.new_reader({
      address = function(address)
        session.address = address
        check(session)
      end,
      engine = function(name)
        session.signals = session.signals + 1
        on_engine(session, name)
      end,
      mode = function(is_hangul)
        session.signals = session.signals + 1
        -- Other engines have an InputMode of their own.
        if not session.engine or session.engine == HANGUL_ENGINE then
          set_mode(session, is_hangul)
        end
      end,
      echo = function()
        restart_delay = RESTART_DELAY_MS
        session.missed = 0
        session.is_echo_due = false
      end,
    })

    local on_output = vim.schedule_wrap(function(data)
      if current == session then
        read(data)
      end
    end)

    local ok, process = pcall(
      vim.system,
      { "sh", "-c", WATCH_SCRIPT },
      {
        stdout = function(_, data)
          if data then
            on_output(data)
          end
        end,
      },
      vim.schedule_wrap(function()
        fail(session)
      end)
    )

    if not ok then
      return fail(session)
    end

    session.process = process
    timer:start(
      CHECK_INTERVAL_MS,
      CHECK_INTERVAL_MS,
      vim.schedule_wrap(function()
        if current == session then
          check(session)
        end
      end)
    )
  end

  function watcher.stop()
    is_wanted = false
    if current then
      close(current)
    end
  end

  -- The switch to English succeeded. On FocusGained it may end before dbus-monitor listens; without a watcher nothing
  -- would correct the mark later, so it stays empty.
  function watcher.switched_to_english()
    if current then
      current.signals = current.signals + 1
      set_mode(current, false)
    end
  end

  return watcher
end

return M
