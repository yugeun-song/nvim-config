#!/bin/bash
. /cfg/tests/korean_input/common.sh
SCHEMA=org.freedesktop.ibus.engine.hangul
start_ibus

# expect_engine_after_insert WHAT: leaving Insert must replace the hangul engine by the English layout.
expect_engine_after_insert() {
  # The engine reads its settings when they change.
  sleep 0.3
  set_engine hangul
  start_neovim
  leave_insert
  check "$1: the English layout replaces hangul" wait_until 2 engine_is xkb:us::eng
  expect_mark en 2 "$1: en"
  quit_neovim
}

# fcitx5 is installed too, and does not run.
expect_choice ibus "only IBus runs, no setting"
expect_choice ibus "GTK_IM_MODULE names IBus" GTK_IM_MODULE=ibus
expect_choice fcitx5-remote "XMODIFIERS names fcitx while IBus runs" XMODIFIERS=@im=fcitx
expect_choice fcitx5-remote "XMODIFIERS goes before GTK_IM_MODULE" XMODIFIERS=@im=fcitx GTK_IM_MODULE=ibus
unset XMODIFIERS
start_neovim
check "without XMODIFIERS: IBus is found, and the mark follows it" wait_until 8 mark_follows_key
leave_insert
expect_mark en 2 "without XMODIFIERS: leaving Insert shows en"
check "without XMODIFIERS: fcitx5 is not started" is_fcitx5_off
quit_neovim
export XMODIFIERS=@im=ibus

export TEST_ENGLISH_ENGINE=xkb:us::eng
expect_engine_after_insert "vim.g.ibus_english_engine set"
unset TEST_ENGLISH_ENGINE

gsettings set "$SCHEMA" initial-input-mode hangul
expect_engine_after_insert "hangul starts in Hangul"
gsettings reset "$SCHEMA" initial-input-mode

gsettings set "$SCHEMA" disable-latin-mode true
expect_engine_after_insert "hangul has no English mode"
gsettings reset "$SCHEMA" disable-latin-mode

echo DONE
