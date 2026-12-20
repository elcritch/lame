#!/bin/sh
# Start LAME from a console with Foot or an X11 window manager.
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
lame=$repo_dir/build/lame-standalone
if [ ! -x "$lame" ]; then
  printf 'Build %s first using docs/standalone.md.\n' "$lame" >&2
  exit 1
fi

wm=
case ${1:-} in
  x11) wm=${LAME_X11_WM:-fluxbox}; shift ;;
  wayland) shift ;;
  -*|"") ;;
  *) printf 'Usage: %s [x11|wayland] [--x11-display NUMBER] [standalone options]\n' "$0" >&2
     exit 2 ;;
esac

x11_display=
if [ "${1:-}" = --x11-display ]; then
  if [ -z "${2:-}" ]; then
    printf '%s\n' 'Specify a display number after --x11-display.' >&2
    exit 1
  fi
  x11_display=$2
  shift 2
fi

require_command() {
  if ! command -v "$1" >/dev/null; then
    printf 'Cannot find %s. Install it before starting LAME.\n' "$1" >&2
    exit 1
  fi
}
require_command seatd-launch
if [ -n "$wm" ]; then
  require_command "$wm"
  require_command xterm
  x11_display=${x11_display:-91}
else
  require_command foot
fi

if [ "$#" -eq 0 ]; then
  set -- --drm /dev/dri/card0 --connector Virtual-1 \
    --input /dev/input/event3 --input /dev/input/event4 --input /dev/input/event5
fi
if [ -n "$x11_display" ]; then
  case $x11_display in
    *[!0-9]*|0?*|??????*)
      printf '%s\n' 'Specify a decimal X11 display number from 0 to 65535 without leading zeros.' >&2
      exit 1 ;;
  esac
  export DISPLAY=":$x11_display"
  set -- --x11-display "$x11_display" "$@"
else
  unset DISPLAY
fi

export LIBSEAT_BACKEND=seatd
exec seatd-launch -- sh -eu -c '
  wm=$1
  number=$2
  shift 2
  runtime_dir=$(mktemp -d /tmp/lame.XXXXXX)
  export XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=lame-standalone
  unset WAYLAND_SOCKET
  socket=$runtime_dir/$WAYLAND_DISPLAY

  "$@" --socket "$socket" &
  lame_pid=$!
  cleanup() {
    # Give the first xterm a chance to close while the display is still live.
    for job in $(jobs -p); do
      if [ "$job" = "${term_pid:-}" ]; then
        kill -TERM "$job" 2>/dev/null || :
        wait "$job" || :
      fi
    done
    kill -TERM "$lame_pid" 2>/dev/null || :
    wait "$lame_pid" || :
    rm -rf -- "$runtime_dir"
  }
  trap cleanup EXIT
  trap "exit 129" HUP
  trap "exit 130" INT
  trap "exit 143" TERM

  ready() {
    [ -S "$socket" ] || return 1
    [ -n "$number" ] || return 0
    # The Wayland socket opens first. Do not start clients on another X server.
    [ -S "/tmp/.X11-unix/X$number" ] &&
      [ -f "/tmp/.X$number-lock" ] &&
      read -r owner < "/tmp/.X$number-lock" &&
      [ "$owner" = "$lame_pid" ]
  }
  until ready; do
    if ! kill -0 "$lame_pid" 2>/dev/null; then
      wait "$lame_pid" || :
      printf "%s\n" "LAME exited before the display was ready." >&2
      exit 1
    fi
    sleep 0.1
  done

  if [ -n "$wm" ]; then
    # Prefer X11 for the desktop, but keep native Wayland clients available.
    export XDG_SESSION_TYPE=x11
    xterm -geometry 80x24+40+40 &
    term_pid=$!
    "$wm"
  else
    export XDG_SESSION_TYPE=wayland
    foot
  fi
' start-lame "$wm" "$x11_display" "$lame" "$@"
