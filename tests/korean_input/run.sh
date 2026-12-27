#!/bin/sh
# The switch to English and the 한/EN mark (lua/features/editor/korean_input/) against real IBus and fcitx5, in rootless
# podman containers: the host's own input method is never touched. Linux on x86_64, the only one with an official Arch
# image. Nothing runs it by itself.
#
#   sh tests/korean_input/run.sh [--keep] [--rebuild] [--seed N] [CASE...]
#   sh tests/korean_input/run.sh --clean
#
# Cases (default: all, about a minute after the image is built):
#   ibus           the switch, the Hangul key after it, keyboard layouts, focus
#   ibus_settings  vim.g.ibus_english_engine, ibus-hangul's own settings, IBus or fcitx5
#   ibus_faults    the engine, the daemon or dbus-monitor dies or hangs: the mark must go, then come back
#   ibus_random    random keys, modes, focus changes and faults: the mark may be empty, never wrong (--seed repeats one)
#   fcitx5         the switch, and fcitx5 hanging or dying
#
# The image needs the network once; the cases run without it. When the run ends or is interrupted, the image goes, and
# so does the Arch image if this script pulled it. --keep keeps both for the next run, --rebuild builds afresh, and
# --clean removes them.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
LABEL="org.nvim-config.test=korean-input"
IMAGE=localhost/nvim-config-test/korean-input
BASE=docker.io/library/archlinux:latest
# On the image this script built: whether it pulled $BASE too, and what it was built from.
PULLED_LABEL=org.nvim-config.test.pulled-base
SOURCE_LABEL=org.nvim-config.test.source
ALL_CASES="ibus ibus_settings ibus_faults ibus_random fcitx5"
MEMORY=1g
CASE_LIMIT_S=150
BUILD_LIMIT_S=900

keep=0
rebuild=0
clean=0
seed=$(($(date +%s) % 32768))
cases=""

while [ $# -gt 0 ]; do
  case "$1" in
    --keep) keep=1 ;;
    --rebuild) rebuild=1 ;;
    --clean) clean=1 ;;
    --seed)
      case "${2:-}" in
        '' | *[!0-9]*)
          echo "--seed takes a number" >&2
          exit 2
          ;;
      esac
      seed=$2
      shift
      ;;
    -h | --help)
      awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
      exit 0
      ;;
    *)
      case " $ALL_CASES " in
        *" $1 "*) cases="$cases $1" ;;
        *)
          echo "unknown case or option: $1 (cases: $ALL_CASES)" >&2
          exit 2
          ;;
      esac
      ;;
  esac
  shift
done

[ -n "$cases" ] || cases=$ALL_CASES

if [ "$(uname -s)" != Linux ] || [ "$(uname -m)" != x86_64 ]; then
  echo "error: needs a Linux host on x86_64 (this is $(uname -s) on $(uname -m))" >&2
  exit 2
fi

if ! podman info >/dev/null 2>&1; then
  echo "error: podman is missing, or its rootless setup is not finished (podman info fails)" >&2
  exit 2
fi

label_of() {
  podman image inspect -f "{{ index .Config.Labels \"$2\" }}" "$1" 2>/dev/null
}

# Only an image with this script's label, and the Arch image only where that label says this script pulled it.
remove_image() {
  [ "$(label_of "$1" org.nvim-config.test)" = korean-input ] || return 0
  pulled=$(label_of "$1" "$PULLED_LABEL")
  podman rmi "$1" >/dev/null 2>&1
  # Without -f, podman refuses while anything else uses it.
  [ "$pulled" != 1 ] || podman rmi "$BASE" >/dev/null 2>&1
}

if [ "$clean" = 1 ]; then
  remove_image "$IMAGE:kept"
  exit 0
fi

RUN=$(date +%Y%m%d-%H%M%S)-$$
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nvim-korean-input.XXXXXX") || exit 2
image="$IMAGE:$RUN"
[ "$keep" = 0 ] || image="$IMAGE:kept"
had_base=1
build_pid=""

# shellcheck disable=SC2329 # the traps call it
finish() {
  trap - EXIT INT TERM
  [ -z "$build_pid" ] || { kill "$build_pid" && wait "$build_pid"; } 2>/dev/null
  ids=$(podman ps -aq --filter "label=org.nvim-config.test.run=$RUN")
  # shellcheck disable=SC2086 # one id per word
  [ -z "$ids" ] || podman rm -f -t 0 $ids >/dev/null 2>&1

  if [ "$keep" = 0 ]; then
    remove_image "$image"
    # A build that failed or was interrupted leaves no image of ours to tell that the base was pulled.
    [ "$had_base" = 1 ] || podman rmi "$BASE" >/dev/null 2>&1
  fi

  rm -rf "$WORK"
}

trap finish EXIT
trap 'finish; exit 130' INT TERM

source=$(sha256sum "$HERE/Containerfile" | cut -c1-16)

if [ "$keep" = 1 ] && [ "$rebuild" = 0 ] && [ "$(label_of "$image" "$SOURCE_LABEL")" = "$source" ]; then
  echo "== reuse $image"
else
  echo "== build the image (network)"
  pulled=0
  # A kept image that is replaced hands its record on.
  [ "$(label_of "$image" "$PULLED_LABEL")" != 1 ] || pulled=1
  podman image exists "$BASE" || {
    had_base=0
    pulled=1
  }

  # One layer, so that no intermediate image is left behind. In the background: a trap runs during wait, not during a
  # program in the foreground.
  timeout "$BUILD_LIMIT_S" podman build -q --layers=false --memory 3g --label "$LABEL" \
    --label "$PULLED_LABEL=$pulled" --label "$SOURCE_LABEL=$source" -t "$image" -f "$HERE/Containerfile" "$HERE" \
    >"$WORK/build.log" 2>&1 &
  build_pid=$!

  if ! wait "$build_pid"; then
    build_pid=""
    tail -n 20 "$WORK/build.log"
    echo "FAIL [build] the image could not be built"
    exit 1
  fi

  build_pid=""
fi

# The tests run on a copy as a user of the container's own, so neither the host's file modes nor an edit during the run
# matters.
# shellcheck disable=SC2016 # expanded inside the container
INSIDE='mkdir /cfg && cp -R /repo/lua /repo/tests /cfg/ && chmod -R a+rX /cfg &&
  exec setpriv --reuid tester --regid tester --init-groups --inh-caps=-all --no-new-privs \
    env HOME=/home/tester USER=tester LANG=C.UTF-8 dbus-run-session -- bash "/cfg/tests/korean_input/$1.sh" "$2"'

echo "== cases:$(printf ' %s' $cases) (seed $seed)"

for name in $cases; do
  {
    # label=disable: an SELinux host refuses the mount otherwise, and relabelling would change the user's files.
    # The empty tmpfs hides the host's keyboard lights: with its Caps Lock on, the mark would be EN instead of en. The
    # cases put lights of their own there.
    podman run --rm --init --network none --timeout "$CASE_LIMIT_S" --memory "$MEMORY" --memory-swap "$MEMORY" \
      --pids-limit 1024 --security-opt label=disable --tmpfs /sys/class/leds:rw,notmpcopyup,mode=1777 \
      --label "$LABEL" --label "org.nvim-config.test.run=$RUN" \
      --name "nvim-config-test-korean-input-$name-$RUN" -v "$REPO:/repo:ro" "$image" \
      sh -c "$INSIDE" sh "$name" "$seed" >"$WORK/$name.log" 2>&1
    echo $? >"$WORK/$name.code"
  } &
done

wait
passed=0
failed=0

for name in $cases; do
  log="$WORK/$name.log"
  code=$(cat "$WORK/$name.code")
  grep -aE '^(PASS|FAIL|INFO) ' "$log" | sed -E "s/^([A-Z]+) /\1 [$name] /"
  passed=$((passed + $(grep -acE '^PASS ' "$log")))
  case_failed=$(grep -acE '^FAIL ' "$log")

  # A case ends with DONE; without it, it stopped halfway.
  if ! grep -aqx DONE "$log"; then
    case_failed=$((case_failed + 1))
    echo "FAIL [$name] stopped before its end (exit code $code)"
  fi

  if [ "$case_failed" -gt 0 ]; then
    echo "--- the end of $name's output"
    grep -avE '^(PASS|FAIL|INFO|DONE)' "$log" | tail -n 25
  fi

  failed=$((failed + case_failed))
done

echo "== $passed passed, $failed failed"
[ "$failed" -eq 0 ] && [ "$passed" -gt 0 ]
