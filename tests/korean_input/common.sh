# shellcheck shell=bash
# What the cases share. A state is waited for up to a limit rather than after a fixed pause.
HERE=/cfg/tests/korean_input
WORK=$(mktemp -d)
export TEST_MARKS=$WORK/marks TEST_MESSAGES=$WORK/messages TEST_TRUTH=$WORK/truth
SOCKET=$WORK/nvim.sock
KEYS=$WORK/keys
: >"$TEST_MARKS"
: >"$TEST_MESSAGES"
: >"$TEST_TRUTH"

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; }

# A setup step that fails leaves nothing to test.
stop() {
  echo "FAIL $1"
  exit 1
}

# wait_until SECONDS COMMAND...: whether COMMAND succeeds in that time.
wait_until() {
  local end=$((${EPOCHREALTIME/./} + $1 * 1000000))
  shift

  until "$@"; do
    [ "${EPOCHREALTIME/./}" -lt "$end" ] || return 1
    sleep 0.03
  done
}

check() {
  local what=$1
  shift
  if "$@"; then pass "$what"; else fail "$what"; fi
}

last_mark() { tail -n 1 "$TEST_MARKS"; }
mark_is() { [ "$(last_mark)" = "$1" ]; }

# expect_mark MARK SECONDS WHAT
expect_mark() {
  if wait_until "$2" mark_is "$1"; then
    pass "$3"
  else
    fail "$3: the mark is '$(last_mark)', not '$1', after $2 s"
  fi
}

# keep_mark MARK SECONDS WHAT: the mark stays for all that time.
keep_mark() {
  if wait_until "$2" mark_is_not "$1"; then
    fail "$3: the mark became '$(last_mark)'"
  else
    pass "$3"
  fi
}

mark_is_not() { ! mark_is "$1"; }

has_no_monitor() { ! pgrep -x dbus-monitor >/dev/null; }
has_one_monitor() { [ "$(pgrep -cx dbus-monitor)" = 1 ]; }

warnings() { grep -c 'was not switched to English' "$TEST_MESSAGES"; }
has_one_warning() { [ "$(warnings)" = 1 ]; }

expression() { timeout 5 nvim --clean --headless --server "$SOCKET" --remote-expr "$1" 2>/dev/null; }
type_keys() { timeout 5 nvim --clean --headless --server "$SOCKET" --remote-send "$1" >/dev/null 2>&1; }
focus() { expression "execute('doautocmd Focus$1')" >/dev/null; }
answers() { [ "$(expression 1)" = 1 ]; }

start_neovim() {
  # A terminal of its own, whose input stays open and silent.
  (sleep infinity | TERM=xterm script -qfc "nvim --clean -u $HERE/init.lua --listen $SOCKET" /dev/null) \
    >/dev/null 2>&1 &
  wait_until 10 answers || stop "Neovim did not start"
}

leave_insert() {
  type_keys i
  type_keys '<Esc>'
}

is_neovim_gone() { ! pgrep -f "listen $SOCKET" >/dev/null; }

quit_neovim() {
  type_keys ':qa!<CR>'
  wait_until 5 is_neovim_gone || stop "Neovim did not quit"
}

has_ibus() { timeout 1 ibus address 2>/dev/null | grep -q unix; }
engine() { timeout 2 ibus engine 2>/dev/null; }
engine_is() { [ "$(engine)" = "$1" ]; }

# `ibus engine NAME` ends with an error after a switch that worked, as setxkbmap has no display here.
set_engine() {
  ibus engine "$1" >/dev/null 2>&1
  wait_until 3 engine_is "$1"
}

start_daemon() {
  ibus-daemon -d --panel disable 2>/dev/null
  wait_until 10 has_ibus || stop "ibus-daemon did not start"
}

truth() { cat "$TEST_TRUTH"; }
truth_is() { [ "$(truth)" = "$1" ]; }

start_ibus() {
  # Keys are answered in the order they are sent.
  export IBUS_ENABLE_SYNC_MODE=1 XMODIFIERS=@im=ibus
  gsettings set org.freedesktop.ibus.general preload-engines "['xkb:us::eng', 'hangul']"
  start_daemon
  mkfifo "$KEYS"
  python "$HERE/ibus_window.py" <"$KEYS" &
  exec 9>"$KEYS"
  wait_until 5 set_engine hangul || stop "ibus-hangul did not start"
  wait_until 5 truth_is en || stop "ibus-hangul told its client no mode"
}

is_fcitx5_off() { ! pgrep -x fcitx5 >/dev/null; }

# expect_choice PROGRAM WHAT [VARIABLE=VALUE...]: what switches to English first, with only these settings.
expect_choice() {
  local program=$1 what=$2 chosen
  shift 2
  chosen=$(env -u XMODIFIERS -u GTK_IM_MODULE -u QT_IM_MODULE "$@" nvim --clean --headless \
    --cmd 'set runtimepath^=/cfg' -c 'lua io.stdout:write(
      require("features.editor.korean_input.backends").english_commands()[1].program)' -c 'qa!' 2>/dev/null)
  if [ "$chosen" = "$program" ]; then pass "$what: $program"; else fail "$what: $chosen, not $program"; fi
}

press() { echo "$*" >&9; }

# Turns Hangul on as the user does, whatever the mode is now.
turn_hangul_on() {
  truth_is 한 && press Hangul && wait_until 2 truth_is en
  press Hangul
  wait_until 2 truth_is 한
}

# While a watcher starts, a change goes unseen and the mark stays empty until the next one: a user presses the key again.
mark_follows_key() {
  turn_hangul_on
  wait_until 1 mark_is 한
}
