#!/bin/sh
# Build the Nimony helper and stage its matching FigDraw libraries beside it.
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

case $(uname -s) in
  Darwin)
    suffix=dylib
    loader='@loader_path/'
    rpath='-Wl,-rpath,@loader_path'
    nim2_rpath=$rpath
    ;;
  FreeBSD)
    suffix=so
    # FreeBSD expands $ORIGIN in dlopen paths. Select the matching sibling
    # even when the compiler's default library search path includes ".".
    loader='$ORIGIN/'
    rpath='-Wl,-z,origin'
    nim2_rpath=$rpath
    ;;
  *)
    suffix=so
    loader=''
    rpath='-Wl,-z,origin,-rpath,$ORIGIN'
    # Nim 2 passes this flag through a shell. Nimony passes the argument directly.
    nim2_rpath="-Wl,-z,origin,-rpath,'\$ORIGIN'"
    ;;
esac
native=libfigdraw_native.$suffix
adapter=liblame_figdraw_panel.$suffix
nim=${NIM:-nim}

outdir=$(dirname "$output")
mkdir -p "$outdir"
stage=$(mktemp -d "$outdir/.lame-panel.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cd "$figdraw_dir"
if [ ! -f "bin/$native" ] || [ ! -f bin/figdraw_native_abi.nim ]; then
  "$nim" build_dynlib
fi
# Stdin projects use the FigDraw checkout's Atlas configuration and dependencies.
"$nim" c --app:lib --mm:arc -d:useMalloc --exceptions:goto -d:release \
  --nimMainPrefix:lamePanel_ -d:useNativeDynlib --path:src --path:bin \
  --passL:"$nim2_rpath" -d:nativeLibrary:"$loader$native" -d:panelLibrary:"$loader$adapter" \
  -d:panelBindings:"$stage/figdraw_panel.nim" --nimcache:"$stage/nim2" \
  -o:"$stage/$adapter" - < "$root/examples/portal/figdraw/panelrenderer.nim"
cp "bin/$native" "$stage/$native"
cd "$root"
"${NIMONY:-nimony}" c -d:release --path:"$stage" --passL:"$rpath" \
  --nimcache:"$stage/nimony" -o:"$stage/panel" examples/portal/figdraw/panel.nim
mv -f "$stage/$native" "$outdir/$native"
mv -f "$stage/$adapter" "$outdir/$adapter"
mv -f "$stage/panel" "$output"
