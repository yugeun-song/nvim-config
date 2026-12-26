#!/bin/bash
# $1: the seed. After each round of random events the mark must be the mode, or empty where it cannot be known.
. /cfg/tests/korean_input/common.sh
RANDOM=$1
DURATION_S=45
EVENTS_PER_ROUND=3
# A fault is noticed within two checks of a second each and the answer's time limit.
SETTLE_S=3.2
start_ibus
start_neovim

random_event() {
  case $((RANDOM % 12)) in
    0 | 1 | 2) event=hangul-key && press Hangul ;;
    3) event="type" && press g k s ;;
    4 | 5) event=insert-leave && type_keys 'i<Esc>' ;;
    6) event=hangul-in-insert && type_keys i && press Hangul && type_keys '<Esc>' ;;
    7) event=focus && focus Lost && press Hangul && focus Gained ;;
    8) event=engine-dies && pkill -KILL -f ibus-engine-hangul && sleep 0.1 && set_engine hangul ;;
    9) event=monitor-hangs && pkill -STOP -x dbus-monitor ;;
    10) event=daemon-hangs && pkill -STOP -x ibus-daemon && sleep "0.$((RANDOM % 9))" && pkill -CONT -x ibus-daemon ;;
    11) event=layout && set_engine xkb:us::eng && press Hangul && set_engine hangul ;;
  esac
  events="$events $event"
  sleep "0.0$((RANDOM % 9))"
}

actual_mode() {
  case $(engine) in
    "") ;;
    hangul) truth ;;
    *) echo en ;;
  esac
}

rounds=0
right=0
empty=0
wrong=0
end=$((SECONDS + DURATION_S))

while [ "$SECONDS" -lt "$end" ]; do
  events=""
  for _ in $(seq "$EVENTS_PER_ROUND"); do random_event; done
  sleep "$SETTLE_S"
  rounds=$((rounds + 1))
  mode=$(actual_mode)
  mark=$(last_mark)

  if [ "$mark" = "$mode" ]; then
    right=$((right + 1))
  elif [ -z "$mark" ]; then
    empty=$((empty + 1))
  else
    wrong=$((wrong + 1))
    fail "seed $1, round $rounds ($events ): the mark is '$mark', the mode '$mode'"
  fi
done

echo "INFO seed $1: $rounds rounds, $right right, $empty empty, $wrong wrong"
check "no wrong mark in $rounds rounds" test "$wrong" = 0

# A mark that stays empty would never be wrong either.
set_engine hangul
check "the mark follows the key after all that" wait_until 36 mark_follows_key
check "one dbus-monitor watches" has_one_monitor
check "Neovim answers" answers
quit_neovim
check "nothing is left after Neovim" wait_until 2 has_no_monitor
echo DONE
