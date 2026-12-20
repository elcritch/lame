#!/bin/sh
# Start a standalone LAME session and its first terminal from a console.
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
lame=$repo_dir/build/lame-standalone
if [ ! -x "$lame" ]; then
  printf 'Build %s first using docs/standalone.md.\n' "$lame" >&2
  exit 1
fi
if ! command -v seatd-launch >/dev/null || ! command -v foot >/dev/null; then
  printf '%s\n' 'Install seatd and foot before starting LAME.' >&2
  exit 1
fi

x11_display=
if [ "${1:-}" = --x11-display ]; then
  if [ "$#" -lt 2 ] || [ -z "$2" ]; then
    printf '%s\n' 'Specify a display number after --x11-display.' >&2
    exit 1
  fi
  x11_display=$2
  shift 2
fi

if [ "$#" -eq 0 ]; then
  set -- --drm /dev/dri/card0 --connector Virtual-1 \
    --input /dev/input/event3 --input /dev/input/event4 --input /dev/input/event5
fi
if [ -n "$x11_display" ]; then
  export DISPLAY=":$x11_display"
  set -- --x11-display "$x11_display" "$@"
fi

export LIBSEAT_BACKEND=seatd
exec seatd-launch -- sh -eu -c '
  runtime_dir=$(mktemp -d /tmp/lame.XXXXXX)
  export XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=lame-standalone
  unset WAYLAND_SOCKET
  socket=$runtime_dir/$WAYLAND_DISPLAY

  "$@" --socket "$socket" &
  lame_pid=$!
  cleanup() {
    kill -TERM "$lame_pid" 2>/dev/null || :
    wait "$lame_pid" || :
    rm -rf -- "$runtime_dir"
  }
  trap cleanup EXIT
  trap "exit 129" HUP
  trap "exit 130" INT
  trap "exit 143" TERM

  until [ -S "$socket" ]; do
    if ! kill -0 "$lame_pid" 2>/dev/null; then
      wait "$lame_pid"
      printf "%s\n" "LAME exited before opening its Wayland socket." >&2
      exit 1
    fi
    sleep 0.1
  done
  foot
' start-lame "$lame" "$@"
