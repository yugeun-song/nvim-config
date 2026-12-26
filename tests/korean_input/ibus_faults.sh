#!/bin/bash
# Nothing announces most of these faults, so the mark must not go on showing its last value.
. /cfg/tests/korean_input/common.sh
start_ibus
start_neovim
leave_insert
expect_mark en 2 "a switch that works"

# hangul_on SECONDS WHAT
hangul_on() { check "$2" wait_until "$1" mark_follows_key; }

hangul_on 8 "Hangul is on"
pkill -KILL -f ibus-engine-hangul
expect_mark "" 4 "the engine dies: no mark"
set_engine hangul
hangul_on 8 "the engine is back"

pkill -STOP -x dbus-monitor
expect_mark "" 4 "dbus-monitor hangs: no mark"
check "it is replaced" wait_until 8 has_one_monitor
hangul_on 8 "and the mark is back"

pkill -KILL -x dbus-monitor
expect_mark "" 2 "dbus-monitor dies: no mark"
check "it is started again" wait_until 8 has_one_monitor
hangul_on 8 "and the mark is back"

expression "execute('sleep 4')" >/dev/null
keep_mark 한 3 "Neovim busy for 4 s is no fault"

pkill -STOP -x ibus-daemon
expect_mark "" 4 "the daemon hangs: no mark"
leave_insert
check "the failed switch is told" wait_until 3 has_one_warning
leave_insert
sleep 2
check "only once" has_one_warning
check "Neovim answers meanwhile" answers
keep_mark "" 1 "a failed switch shows no en"
check "fcitx5, which is installed too, is not started: it would end IBus" is_fcitx5_off
pkill -CONT -x ibus-daemon
wait_until 5 engine_is hangul
hangul_on 34 "the daemon goes on: the mark is back"

ibus exit
expect_mark "" 4 "the daemon ends: no mark"
start_daemon
# The window's connection ended with the daemon: a layout tells whether the watcher found the new one.
set_engine xkb:us::eng
expect_mark en 34 "a new daemon is found"
check "one dbus-monitor watches" has_one_monitor

quit_neovim
check "nothing is left after Neovim" wait_until 2 has_no_monitor
echo DONE
