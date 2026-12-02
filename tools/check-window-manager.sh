#!/bin/sh
# Run after replaying atlas.lock. The restart check uses two headless Foot PTYs.
set -eu
cd "$(dirname "$0")/.."
nimony=${NIMONY:-nimony}
build=build/window-manager
mkdir -p "$build"
for source in tests/wm/t*.nim; do
  "$nimony" c -r --nimcache:"$build/cache" --outdir:"$build" "$source"
done
"$nimony" c -d:lameWindowManager --nimcache:"$build/cache" -o:"$build/headless" examples/headless.nim
"$nimony" c --nimcache:"$build/cache" -o:"$build/tiler" examples/tiler.nim
python3 -B tests/wm/restart.py "$build/headless" "$build/tiler"
