#!/bin/bash
. /cfg/tests/korean_input/common.sh
# IBus is installed too. No setting names an input method until the end.
unset XMODIFIERS
export DISPLAY=:9
LIGHTS=/sys/class/leds

method() { timeout 1 fcitx5-remote -n 2>/dev/null; }
method_is() { [ "$(method)" = "$1" ]; }

start_fcitx5() {
  fcitx5 -d >/dev/null 2>&1
  wait_until 10 timeout 1 fcitx5-remote >/dev/null 2>&1 || stop "fcitx5 did not start"
}

open_window() {
  python "$HERE/fcitx5_window.py" &
  window=$!
  wait_until 5 method_is keyboard-us || stop "fcitx5 gave the window no focus"
}

hangul_on() {
  /usr/bin/fcitx5-remote -o
  expect_mark 한 "$1" "$2"
}

# From here on, every fcitx5-remote that Neovim starts leaves a line in $WORK/queries.
count_queries() {
  mkdir "$WORK/bin"
  printf '#!/bin/sh\necho asked >>"%s"\nexec /usr/bin/fcitx5-remote "$@"\n' "$WORK/queries" >"$WORK/bin/fcitx5-remote"
  chmod +x "$WORK/bin/fcitx5-remote"
  export PATH="$WORK/bin:$PATH"
}

# From here on, dbus-monitor starts to listen SECONDS later. Needs count_queries before.
slow_monitor() {
  printf '#!/bin/sh\nsleep %s\nexec /usr/bin/dbus-monitor "$@"\n' "$1" >"$WORK/bin/dbus-monitor"
  chmod +x "$WORK/bin/dbus-monitor"
}

queries_in_two_seconds() {
  local before
  sleep 0.5
  before=$(wc -l <"$WORK/queries")
  sleep 2
  echo $(($(wc -l <"$WORK/queries") - before))
}

# About twenty times.
asks_often() { [ "$(queries_in_two_seconds)" -ge 10 ]; }

# About twice: not twenty times, and not never.
asks_seldom() {
  local asked
  asked=$(queries_in_two_seconds)
  [ "$asked" -ge 1 ] && [ "$asked" -le 4 ]
}

# light NAME BRIGHTNESS: a Caps Lock light, in place of the kernel's.
light() {
  mkdir -p "$LIGHTS/$1"
  echo "$2" >"$LIGHTS/$1/brightness"
}

Xvfb "$DISPLAY" >/dev/null 2>&1 &
mkdir -p ~/.config/fcitx5
cat >~/.config/fcitx5/profile <<'PROFILE'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=hangul

[Groups/0/Items/0]
Name=keyboard-us

[Groups/0/Items/1]
Name=hangul

[GroupOrder]
0=Default
PROFILE

expect_choice fcitx5-remote "neither runs, no setting"
start_fcitx5
expect_choice fcitx5-remote "fcitx5 runs, no setting"
expect_choice fcitx5-remote "GLFW_IM_MODULE says nothing" GLFW_IM_MODULE=ibus
expect_choice ibus "XMODIFIERS names IBus" XMODIFIERS=@im=ibus
open_window
count_queries
light input3::capslock 0
start_neovim

expect_mark en 2 "English shows en"
check "without a tray it asks often from the start" asks_often
hangul_on 1 "Hangul shows 한"
leave_insert
expect_mark en 1 "leaving Insert shows en"
check "fcitx5 itself is in English" method_is keyboard-us
hangul_on 1 "Hangul again"
focus Lost
focus Gained
expect_mark en 2 "regaining the focus shows en"
check "and switched fcitx5" method_is keyboard-us

light input3::capslock 1
expect_mark EN 1 "Caps Lock on shows EN"
light input3::capslock 0
expect_mark en 1 "Caps Lock off shows en"
rm -r "$LIGHTS/input3::capslock"
light input7::capslock 1
expect_mark EN 3 "a keyboard plugged in again has another light: EN"
rm -r "$LIGHTS/input7::capslock"
expect_mark en 3 "without a light: en"
light platform::capslock 255
expect_mark EN 3 "another driver's light, 255 when on: EN"
light platform::capslock 0
expect_mark en 1 "and off: en"
hangul_on 2 "Hangul before the faults"

pkill -STOP -x fcitx5
expect_mark "" 3 "fcitx5 hangs: no mark"
leave_insert
check "the failed switch is told" wait_until 3 has_one_warning
leave_insert
sleep 2
check "only once" has_one_warning
check "Neovim answers meanwhile" answers
keep_mark "" 1 "a failed switch shows no en"
pkill -CONT -x fcitx5
hangul_on 3 "fcitx5 goes on: the mark is back"

pkill -KILL -x fcitx5
kill "$window"
expect_mark "" 3 "fcitx5 dies: no mark"
start_fcitx5
keep_mark "" 2 "fcitx5 without a focused window names no method: no mark"
open_window
expect_mark en 3 "a window has the focus: the mark is back"
hangul_on 2 "and follows Hangul"

quit_neovim
export XMODIFIERS=@im=fcitx
start_neovim
hangul_on 2 "the same with XMODIFIERS naming fcitx"
leave_insert
expect_mark en 1 "and leaving Insert shows en"
quit_neovim

# With a tray, fcitx5 signals each switch, and asking it once a second is enough.
pkill -KILL -x fcitx5
kill "$window"
python "$HERE/fcitx5_tray.py" "$WORK/has_icon" &
start_fcitx5
wait_until 5 test -e "$WORK/has_icon" || stop "fcitx5 did not find the tray"
open_window
start_neovim
expect_mark en 2 "with a tray: English shows en"
check "it asks seldom from the start" asks_seldom

for round in 1 2 3 4; do
  hangul_on 1 "round $round: Hangul shows 한"
  leave_insert
  expect_mark en 1 "leaving Insert shows en"
  check "and it still asks seldom" asks_seldom
  hangul_on 1 "Hangul before the focus goes"
  focus Lost
  focus Gained
  expect_mark en 1 "regaining the focus shows en"
  check "and it still asks seldom" asks_seldom
done

# It then misses the signal of the switch that regaining the focus starts.
slow_monitor 0.3
hangul_on 1 "Hangul before the focus goes"
focus Lost
focus Gained
expect_mark en 1 "dbus-monitor listens late: regaining the focus shows en"
check "and it still asks seldom" asks_seldom

quit_neovim
check "nothing is left after Neovim" wait_until 2 has_no_monitor
echo DONE
