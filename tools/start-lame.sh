#!/bin/sh
# Compatibility entry point for the Nim console launcher.
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
launcher=$repo_dir/build/startlame
if [ ! -x "$launcher" ]; then
  printf '%s\n' 'Build the launcher from the repository root.' \
    'nim c -d:release -o:build/startlame tools/startlame.nim' >&2
  exit 1
fi
exec "$launcher" "$@"
