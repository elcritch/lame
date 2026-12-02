#!/bin/sh
# Exercise the standalone mirror with a mock KMS seat and real local RFB peers.
set -eu

cd "$(dirname "$0")/.."
export LC_ALL=C
nimony=${NIMONY:-nimony}
cc=${CC:-cc}
python=${PYTHON:-python3}
build=build/kms-vnc

kms_packages='libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor'
cflags=$(pkg-config --cflags $kms_packages 'neatvnc >= 1.0' aml1 pixman-1)
libs=$(pkg-config --libs $kms_packages 'neatvnc >= 1.0' aml1 pixman-1)
viewer_cflags=$(pkg-config --cflags libvncclient)
viewer_libs=$(pkg-config --libs libvncclient)
mkdir -p "$build"

# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror -DLAME_MOCK_PRIVATE_TEST $cflags \
  -c tests/kms/mock_drm.c -o "$build/mock_drm.o"
"$nimony" c -d:release -d:lameLiveVnc --path:src --nimcache:"$build/cache" \
  --passC:"$cflags" --passL:"$(pwd)/$build/mock_drm.o $libs -Wl,--wrap=connect" \
  -o:"$build/standalone" examples/standalone.nim
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror $viewer_cflags tests/vnc/viewer.c \
  $viewer_libs -o "$build/viewer"

"$python" -B tests/vnc/kms_mirror.py "$build/standalone" "$build/viewer"
