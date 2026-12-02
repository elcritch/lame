#!/bin/sh
# Build the optional Nim 2 helper in the FigDraw Atlas workspace.
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
figdraw_dir=${FIGDRAW_DIR:-"$root/../figdraw"}
output=${1:-"$root/build/lame-screenshot-panel"}
case "$output" in
  /*) ;;
  *) output="$PWD/$output" ;;
esac
if [ "$#" -gt 1 ] || [ ! -f "$figdraw_dir/figdraw.nimble" ]; then
  echo "Usage: FIGDRAW_DIR=/path/to/figdraw $0 [output-path]" >&2
  exit 1
fi

mkdir -p "$(dirname "$output")" "$root/build/figdraw-panel-cache"
cd "$figdraw_dir"
# For stdin projects Nim loads nim.cfg from the current directory. This uses
# FigDraw's Atlas paths while keeping its dependencies out of LAME's nim.cfg.
exec "${NIM:-nim}" c -d:release --mm:arc -d:figdrawTextBackend=harfbuzzy \
  -d:chronicles_enabled=off --path:src --nimcache:"$root/build/figdraw-panel-cache" \
  -o:"$output" - < "$root/examples/portal/figdraw/panel.nim"
