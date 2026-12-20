#!/bin/sh
# Start LAME from a console with Foot or an X11 window manager.
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
lame=$repo_dir/build/lame-standalone
if [ ! -x "$lame" ]; then
  printf 'Build %s first using docs/standalone.md.\n' "$lame" >&2
  exit 1
fi

mode=wayland
case ${1:-} in
  x11|wayland) mode=$1; shift ;;
  -*|"") ;;
  *) printf 'Usage: %s [x11|wayland] [--config FILE] [--x11-display NUMBER] [standalone options]\n' "$0" >&2
     exit 2 ;;
esac

config=${XDG_CONFIG_HOME:-$HOME/.config}/lame/window-managers.json
explicit_config=no
x11_display=
while [ "$#" -gt 0 ]; do
  case $1 in
    --config|--x11-display)
      if [ -z "${2:-}" ]; then
        printf 'Missing value after %s.\n' "$1" >&2
        exit 2
      fi
      if [ "$1" = --config ]; then
        config=$2
        explicit_config=yes
      else
        x11_display=$2
      fi
      shift 2 ;;
    *) break ;;
  esac
done

wm=
if [ "$explicit_config" = yes ] || [ -e "$config" ]; then
  if [ ! -f "$config" ] || [ ! -r "$config" ]; then
    printf 'Cannot read window manager configuration %s.\n' "$config" >&2
    exit 1
  fi
  wm=$("$lame" --print-window-manager "$mode" "$config")
fi

require_command() {
  if ! program=$(command -v "$1") || [ ! -f "$program" ] || [ ! -x "$program" ]; then
    printf 'Cannot find executable %s. Check your configuration and PATH.\n' "$1" >&2
    exit 1
  fi
}
require_command seatd-launch
if [ "$mode" = x11 ]; then
  wm=${LAME_X11_WM:-${wm:-fluxbox}}
  require_command xterm
  x11_display=${x11_display:-91}
else
  wm=${LAME_WAYLAND_WM:-${wm:-builtin}}
  case "$wm" in
    builtin) wm= ;;
    lame-tiler) wm=$repo_dir/build/lame-tiler ;;
  esac
  require_command foot
fi
if [ -n "$wm" ]; then
  require_command "$wm"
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
  mode=$1
  wm=$2
  number=$3
  shift 3
  runtime_dir=$(mktemp -d /tmp/lame.XXXXXX)
  export XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=lame-standalone
  unset WAYLAND_SOCKET
  socket=$runtime_dir/$WAYLAND_DISPLAY

  manager_socket=
  if [ "$mode" = wayland ] && [ -n "$wm" ]; then
    manager_socket=$runtime_dir/wm
    set -- "$@" --window-manager-socket "$manager_socket"
  fi
  "$@" --socket "$socket" &
  lame_pid=$!
  client_pid=
  cleanup() {
    # Stop the first xterm or external manager while the display is still live.
    for job in $(jobs -p); do
      if [ "$job" = "$client_pid" ]; then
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
    [ -z "$manager_socket" ] || [ -S "$manager_socket" ] || return 1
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

  if [ "$mode" = x11 ]; then
    # Prefer X11 for the desktop, but keep native Wayland clients available.
    export XDG_SESSION_TYPE=x11
    xterm -geometry 80x24+40+40 &
    client_pid=$!
    "$wm"
  else
    export XDG_SESSION_TYPE=wayland
    if [ -n "$manager_socket" ]; then
      "$wm" "$manager_socket" &
      client_pid=$!
    fi
    foot
  fi
' start-lame "$mode" "$wm" "$x11_display" "$lame" "$@"
