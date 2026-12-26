#!/bin/bash
. /cfg/tests/korean_input/common.sh
start_ibus
start_neovim
check "the mark follows the Hangul key" wait_until 8 mark_follows_key
press Hangul
expect_mark en 1 "the Hangul key shows en"
press Hangul
expect_mark 한 1 "the Hangul key shows 한"
press g k s
keep_mark 한 1 "typing keeps it"

type_keys i
type_keys '<Esc>'
expect_mark en 1 "leaving Insert shows en"
check "ibus-hangul itself is in English" wait_until 1 truth_is en
check "the engine is still hangul" engine_is hangul
press Hangul
expect_mark 한 1 "the Hangul key still works after the switch"

set_engine xkb:fr::fra
expect_mark en 2 "a keyboard layout shows en"
leave_insert
sleep 0.5
check "leaving Insert keeps the user's layout" engine_is xkb:fr::fra

set_engine hangul
turn_hangul_on
expect_mark 한 3 "back on hangul, the key shows 한"
focus Lost
check "nothing is watched without the focus" wait_until 2 has_no_monitor
turn_hangul_on
focus Gained
expect_mark en 2 "regaining the focus with Hangul on shows en"
check "regaining the focus switched ibus-hangul to English" wait_until 1 truth_is en
check "one dbus-monitor watches" wait_until 2 has_one_monitor
press Hangul
expect_mark 한 2 "and the mark follows the key again"

for _ in 1 2 3 4 5 6; do type_keys 'i<Esc>'; done
expect_mark en 2 "quick changes between Insert and Normal end in en"
check "and ibus-hangul in English" wait_until 1 truth_is en

check "no warning" test ! -s "$TEST_MESSAGES"
quit_neovim
check "nothing is left after Neovim" wait_until 2 has_no_monitor
echo DONE
