#!/bin/sh
# Exercise real Mesa EGL clients without taking over a display.
set -eu
cd "$(dirname "$0")/.."
build=build/client-gpu
nimony=${NIMONY:-nimony}
cc=${CC:-cc}
python=${PYTHON:-python3}
card=${1:-/dev/dri/card0}
mkdir -p "$build"
protocol="${WAYLAND_PROTOCOLS_DIR:-$(pkg-config --variable=pkgdatadir wayland-protocols)}"
if [ -z "$protocol" ]; then
  protocol=/usr/local/share/wayland-protocols
fi
wayland-scanner client-header "$protocol/stable/xdg-shell/xdg-shell.xml" "$build/xdg-shell-client.h"
wayland-scanner private-code "$protocol/stable/xdg-shell/xdg-shell.xml" "$build/xdg-shell.c"

client_deps='egl glesv2 wayland-client wayland-egl x11'
# shellcheck disable=SC2046
"$cc" -std=c17 -Wall -Wextra -Werror -I"$build" $(pkg-config --cflags $client_deps) \
  tests/gpu/client.c "$build/xdg-shell.c" $(pkg-config --libs $client_deps) -o "$build/client"
renderer_deps='libdrm gbm egl glesv2'
"$nimony" c -d:lameNativeX11 --path:src --nimcache:"$build/cache" \
  --passC:"-I$PWD/examples $(pkg-config --cflags $renderer_deps)" \
  --passL:"$(pkg-config --libs $renderer_deps)" -o:"$build/host" tests/gpu/host.nim
"$python" -B tests/gpu/run.py "$build/host" "$build/client" "$card"
