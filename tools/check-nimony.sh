#!/bin/sh
# Compile and verify the compositor without a graphical session or DRM devices.
set -eu

cd "$(dirname "$0")/.."
export LC_ALL=C
nimony=${NIMONY:-nimony}
cc=${CC:-cc}
build=build/nimony-ci
mkdir -p "$build"

"$nimony" --version
for source in tests/t*.nim; do
  printf '\nRunning %s\n' "$source"
  "$nimony" c -r --path:src --nimcache:"$build/cache" --outdir:"$build" "$source"
done

for example in headless nested simple_shm; do
  printf '\nBuilding %s\n' "$example"
  "$nimony" c -d:release --path:src --nimcache:"$build/cache" \
    -o:"$build/$example" "examples/$example.nim"
done

kms_cflags=$(pkg-config --cflags libseat libdrm libinput xkbcommon)
kms_libs=$(pkg-config --libs libseat libdrm libinput xkbcommon)
printf '\nBuilding standalone\n'
"$nimony" c -d:release --path:src --nimcache:"$build/cache" \
  --passC:"$kms_cflags" --passL:"$kms_libs" \
  -o:"$build/standalone" examples/standalone.nim

printf '\nRunning the KMS lifecycle test\n'
# pkg-config emits separate compiler and linker arguments.
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror $kms_cflags -Iexamples/kms \
  examples/kms/output.c examples/kms/session.c \
  tests/kms/mock_drm.c tests/kms/test_live_output.c \
  $kms_libs -o "$build/test-kms-output"
"$build/test-kms-output"
