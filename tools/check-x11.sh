#!/bin/sh
# Exercise LAME's opt-in X11 frontend with an independent libX11 client.
set -eu
cd "$(dirname "$0")/.."
build=build/x11
nimony=${NIMONY:-nimony}
nim=${NIM:-nim}
cc=${CC:-cc}
mkdir -p "$build"
for target in examples/headless tests/x11/host; do
  "$nimony" c -d:lameNativeX11 --path:src --nimcache:"$build/cache" \
    -o:"$build/${target##*/}" "$target.nim"
done
cflags=$(pkg-config --cflags x11 xext xrender)
libs=$(pkg-config --libs x11 xext xrender)
# shellcheck disable=SC2086
"$cc" -std=c17 -Wall -Wextra -Werror $cflags tests/x11/client.c $libs -o "$build/client"
# shellcheck disable=SC2086
"$cc" -std=c17 -Wall -Wextra -Werror $cflags tests/x11/features.c $libs -o "$build/features"
"$nim" c --outdir:"$build" tests/x11/tx11driver.nim
"$build/tx11driver" "$build/host" "$build/client" "$build/features"
