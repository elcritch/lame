#!/bin/sh
# Optional VNC experiment. Default Nimony checks have no VNC dependencies.
set -eu

cd "$(dirname "$0")/.."
export LC_ALL=C
nimony=${NIMONY:-nimony}
cc=${CC:-cc}
python=${PYTHON:-python3}
build=build/vnc

vnc_cflags=$(pkg-config --cflags 'neatvnc >= 1.0' aml1 pixman-1 xkbcommon)
vnc_libs=$(pkg-config --libs 'neatvnc >= 1.0' aml1 pixman-1 xkbcommon)
viewer_cflags=$(pkg-config --cflags libvncclient)
viewer_libs=$(pkg-config --libs libvncclient)
mkdir -p "$build"

"$nimony" c --path:src --nimcache:"$build/cache" \
  --passC:"$vnc_cflags" --passL:"$vnc_libs" -o:"$build/tvnc" tests/vnc/tvnc.nim
"$nimony" c --path:src --nimcache:"$build/cache" \
  --passC:"$vnc_cflags" --passL:"$vnc_libs" -o:"$build/headless-vnc" examples/vnc/headless.nim
"$nimony" c --path:src --nimcache:"$build/cache" \
  --passC:"$vnc_cflags" --passL:"$vnc_libs" -o:"$build/seat-control" tests/vnc/seat_control.nim
"$nimony" c --path:src --nimcache:"$build/cache" \
  -o:"$build/wayland-app" tests/vnc/wayland_app.nim

# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror $viewer_cflags tests/vnc/viewer.c \
  $viewer_libs -o "$build/viewer"

"$python" -B tests/vnc/run.py "$build/headless-vnc" "$build/wayland-app" \
  "$build/tvnc" "$build/viewer"
"$python" -B tests/vnc/check_control.py "$build/seat-control"
