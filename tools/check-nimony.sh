#!/bin/sh
# Compile and verify the compositor without a graphical session or DRM devices.
set -eu

cd "$(dirname "$0")/.."
export LC_ALL=C
nimony=${NIMONY:-nimony}
nim=${NIM:-nim}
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

portal_packages='gio-2.0 libpng'
if pkg-config --exists $portal_packages; then
  portal_cflags=$(pkg-config --cflags $portal_packages)
  portal_libs=$(pkg-config --libs $portal_packages)
  printf '\nTesting Screenshot selector helper protocol and PNG output\n'
  # shellcheck disable=SC2086
  "$cc" -std=gnu17 -Wall -Wextra -Werror $portal_cflags -Iexamples/portal \
    examples/portal/screenshotui.c tests/portal/tscreenshotui.c \
    $portal_libs -o "$build/test-screenshot-ui"
  (cd "$build" && ./test-screenshot-ui)

  printf '\nBuilding the virtual Screenshot portal host and window fixture\n'
  "$nimony" c --path:src --nimcache:"$build/cache" \
    --passC:"$portal_cflags" \
    --passL:"$portal_libs" \
    -o:"$build/portal-host" tests/portal/host.nim
  "$nimony" c --path:src --nimcache:"$build/cache" \
    -o:"$build/portal-window" tests/portal/window.nim
fi

kms_cflags=$(pkg-config --cflags libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)
kms_libs=$(pkg-config --libs libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)
printf '\nBuilding standalone\n'
"$nimony" c -d:release --path:src --nimcache:"$build/cache" \
  --passC:"$kms_cflags" --passL:"$kms_libs" \
  -o:"$build/standalone" examples/standalone.nim

printf '\nTesting standalone on two mock DRM outputs\n'
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror -DLAME_MOCK_PRIVATE_TEST $kms_cflags \
  -c tests/kms/mock_drm.c -o "$build/mock-drm.o"
# The optional management protocol uses the Atlas-pinned CBOR codec.
wm_flag=
if [ -d deps/cborious/src ]; then wm_flag=-d:lameWindowManager; fi
"$nimony" c -d:release -d:lameNativeX11 -d:lameDevControl ${wm_flag:+"$wm_flag"} --path:src --nimcache:"$build/cache" \
  --passC:"$kms_cflags" --passL:"$PWD/$build/mock-drm.o -Wl,--wrap=connect $kms_libs" \
  -o:"$build/mock-standalone" examples/standalone.nim
"${PYTHON:-python3}" -B tests/kms/dual_output.py "$build/mock-standalone"
"$nim" c --outdir:"$build" tests/kms/tstart_lame.nim
"$nim" c -d:release -o:"$build/startlame" tools/startlame.nim
"$build/tstart_lame" "$build/mock-standalone" "$build/startlame"
"$build/tstart_lame" "$build/mock-standalone" "$build/startlame" x11
if [ -n "$wm_flag" ]; then
  "$build/tstart_lame" "$build/mock-standalone" "$build/startlame" external
fi

if command -v xterm >/dev/null 2>&1 && pkg-config --exists x11; then
  printf '\nTesting xterm command input and scrolling on mock DRM\n'
  x11_cflags=$(pkg-config --cflags x11)
  x11_libs=$(pkg-config --libs x11)
  # shellcheck disable=SC2086
  "$cc" -std=c17 -Wall -Wextra -Werror $x11_cflags tests/x11/xterm.c \
    $x11_libs -o "$build/xterm-client"
  "$nim" c --outdir:"$build" tests/kms/txterm.nim
  "$build/txterm" "$build/mock-standalone" "$build/xterm-client"
fi

if pkg-config --exists libpng; then
  printf '\nTesting MCP screenshots against mock DRM\n'
  "$nim" c -d:release --passC:"$(pkg-config --cflags libpng)" \
    --passL:"$(pkg-config --libs libpng)" -o:"$build/lame-mcp" tools/lame_mcp.nim
  "$nim" c --outdir:"$build" tests/kms/tmcp.nim
  "$build/tmcp" "$build/mock-standalone" "$build/lame-mcp" "$build/simple_shm"
fi

if pkg-config --exists $portal_packages; then
  printf '\nBuilding standalone with Screenshot portal support\n'
  "$nimony" c -d:release -d:lameScreenshotPortal --path:src --nimcache:"$build/cache" \
    --passC:"$kms_cflags $portal_cflags" \
    --passL:"$kms_libs $portal_libs" \
    -o:"$build/standalone-portal" examples/standalone.nim

  printf '\nChecking Screenshot portal library dependencies\n'
  portal_dependencies=$(ldd "$build/portal-host" "$build/standalone-portal")
  case "$portal_dependencies" in
    *libcairo* | *libpixman* | *libpango*)
      printf '%s\n' "$portal_dependencies" >&2
      exit 1
      ;;
  esac
fi

if pkg-config --exists $portal_packages libpipewire-0.3; then
  cast_cflags=$(pkg-config --cflags $portal_packages libpipewire-0.3)
  cast_libs=$(pkg-config --libs $portal_packages libpipewire-0.3)
  printf '\nBuilding standalone with both desktop portals and a PipeWire client fixture\n'
  "$nimony" c -d:release -d:lameScreenshotPortal -d:lameScreenCastPortal \
    --path:src --nimcache:"$build/cast-cache" --passC:"$kms_cflags $cast_cflags" \
    --passL:"$kms_libs $cast_libs" -o:"$build/standalone-screencast" examples/standalone.nim
  "$nimony" c -d:lameScreenCastPortal --path:src --nimcache:"$build/cast-host-cache" \
    --passC:"$cast_cflags" --passL:"$cast_libs" \
    -o:"$build/portal-cast-host" tests/portal/host.nim
  # shellcheck disable=SC2086
  "$cc" -std=gnu17 -Wall -Wextra -Werror $cast_cflags tests/portal/tscreencast.c \
    $cast_libs -o "$build/portal-cast-client"
fi

printf '\nLoading cursor theme fixtures\n'
"$nimony" c -r --path:src --nimcache:"$build/cache" --outdir:"$build" \
  --passC:"$kms_cflags" --passL:"$kms_libs" tests/kms/tcursortheme.nim
printf '\nLoading cursor theme fixtures without libXcursor\n'
"$nimony" c -r -d:lameNoXcursor --path:src --nimcache:"$build/cache-noxcursor" --outdir:"$build/noxcursor" \
  tests/kms/tcursortheme.nim

printf '\nRunning the KMS lifecycle test\n'
# pkg-config emits separate compiler and linker arguments.
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror $kms_cflags -Iexamples/kms \
  examples/kms/output.c examples/kms/session.c examples/kms/renderer.c \
  tests/kms/mock_drm.c tests/kms/test_live_output.c \
  $kms_libs -o "$build/test-kms-output"
"$build/test-kms-output"
LAME_MOCK_REALTIME_TIMESTAMP=1 "$build/test-kms-output"

printf '\nTesting GPU scanout damage across rotating buffers\n'
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror -DLAME_GPU $kms_cflags -Iexamples/kms \
  examples/kms/output.c tests/kms/mock_drm.c tests/kms/test_gpu_damage.c \
  $kms_libs -o "$build/test-kms-gpu-damage"
"$build/test-kms-gpu-damage"

printf '\nRunning the KMS session lock test\n'
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror $kms_cflags -Iexamples/kms \
  examples/kms/output.c examples/kms/session.c \
  tests/kms/mock_drm.c tests/kms/test_lock_output.c \
  $kms_libs -o "$build/test-kms-session-lock"
"$build/test-kms-session-lock"

printf '\nTesting offscreen GLES capture readback\n'
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror $kms_cflags -Iexamples \
  tests/kms/test_gpu_capture.c $kms_libs -o "$build/test-gpu-capture"
if LIBGL_ALWAYS_SOFTWARE=1 "$build/test-gpu-capture"; then
  :
else
  status=$?
  if [ "$status" -ne 77 ]; then
    exit "$status"
  fi
fi

printf '\nBuilding the GPU renderer test\n'
# Running this test requires access to a DRM device with a GBM/EGL renderer.
# shellcheck disable=SC2086
"$cc" -std=gnu17 -Wall -Wextra -Werror $kms_cflags -Iexamples \
  examples/kms/renderer.c tests/kms/test_gpu_renderer.c \
  $kms_libs -o "$build/test-gpu-renderer"
