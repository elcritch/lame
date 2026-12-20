# Test LAME

Run these commands from the repository root. See the [README](../README.md#local-development)
for the Nim unit tests and the local macOS display test.

## Linux and FreeBSD CI

Install Nimony 0.6.4, Nim 2.2.12 or later, Python 3, and the
[DRM/KMS development files](standalone.md#build-and-start). The launcher
test uses an isolated X11 display in the standard `/tmp/.X11-unix` directory.
Ensure the directory exists before running the suite. Replay the Atlas lock
first to include the external Wayland manager launch test.
The pseudoterminal tests check that a menu command cannot read or write the
console after a normal exit or a compositor crash. They also check that Ctrl+C
and hangup let the seat wrapper collect the desktop's exit status. With xterm
and the Xlib development files installed, the real-xterm test checks command
execution and prompt redraw after scrolling on mock DRM.
With GLib and libpng installed, the script builds the Screenshot fixtures.
Add the PipeWire development files to build the ScreenCast fixtures too.

```sh
sh tools/check-nimony.sh
```

Set `NIMONY` to an absolute compiler path if it lives outside `PATH`. The script
runs the headless suites and mock KMS tests, builds the examples, and checks
GLES capture readback where an offscreen context is available. The
[Nimony workflow](../.github/workflows/nimony.yml) lists the packages used
on Linux and FreeBSD.

For the tiler, install Foot and replay the Atlas lock. This runs the
protocol tests and checks that real terminals survive restarting the tiler
and unplugging a scaled output in the headless fixture.

```sh
atlas --project:. rep atlas.lock
sh tools/check-window-manager.sh
```

For RFB and viewer input, see the [VNC tests](../examples/vnc/README.md).

## Desktop portals

Run `sh tools/check-nimony.sh` with the portal development files installed
to build the fixtures below. Install `dbus-run-session`, Python with
PyGObject and GdkPixbuf, and the XDG desktop portal and permission store.
The tests use separate D-Bus sessions. Set `portal_libexec` to the directory
containing your installed frontend and permission store.

```sh
portal_libexec=/usr/local/libexec
python3 -B tests/portal/screenshot.py \
  --host build/nimony-ci/portal-host \
  --frontend "$portal_libexec/xdg-desktop-portal" \
  --store "$portal_libexec/xdg-permission-store"
```

This checks permission, cancellation, and exact PNG pixels. Add
`--interactive-window build/nimony-ci/portal-window --panel-helper build/lame-screenshot-panel`
to check region and window selection with the
[FigDraw panel](portals.md#build-the-consent-panel). Add
`--grim /usr/local/bin/grim` to test capture through the explicit helper.
Use `--panel-helper-failures` in a separate run to check cancellation when
the renderer stalls or crashes.

For ScreenCast, install PipeWire (including `pw-dump`) and WirePlumber and
build the FigDraw panel. The harness starts both on a private session and
reads the video through the file descriptor returned by the public portal.

```sh
python3 -B tests/portal/screencast.py \
  --host build/nimony-ci/portal-cast-host --client build/nimony-ci/portal-cast-client \
  --panel-helper build/lame-screenshot-panel \
  --frontend "$portal_libexec/xdg-desktop-portal" \
  --store "$portal_libexec/xdg-permission-store"
```

The test checks that sharing starts only after consent, follows desktop
updates at framebuffer resolution, pauses during Screenshot consent,
and ends on session close, lock, or output loss.

## Nested applications

The smoke harness starts a headless Sway session for each check. Run it as
an unprivileged user on Linux or FreeBSD with Python 3.8 or later,
`swaymsg`, and `xkbcli`. Install GTK 3 and Qt 6 Widgets development files,
the Qt 6 Wayland platform plugin, `pkg-config`, and C and C++17 compilers
for the popup tests. The other cases use Fuzzel, Foot, and Alacritty.

```sh
mkdir -p build
nimony c -d:release --path:src --nimcache:build/nimony-app-cache \
  -o:build/lame-nested examples/nested.nim
python3 -B tests/real-apps/smoke.py --nested build/lame-nested --logs build/real-app-smoke
```

Use a new log directory for each run. Repeat `--check` to select cases
from `gtk-popup`, `qt-popup`, `fuzzel`, and `clipboard`.
The harness checks menu selection and dismissal, launcher focus, and UTF-8
clipboard transfers between the two terminal PTYs. It writes the results,
app versions, compositor hash, and traces to the log directory.

For the browser check, pass your Chromium executable and a local
`chrome-devtools-mcp` executable. The harness opens a local HTML fixture in a
temporary browser profile, fills a form, and checks that the new title and
a buffer commit appear in the Wayland trace.

```sh
python3 -B tests/real-apps/browser.py --nested build/lame-nested \
  --browser chrome --mcp chrome-devtools-mcp --logs build/browser-smoke
```

## DRM/KMS

`tools/check-nimony.sh` runs the KMS lifecycle, damage, and lock tests with
mock DRM and seat interfaces. Its two-monitor test maps a fullscreen Wayland
window on each connector, checks the scanout colors, holds one page flip
during lock confirmation, and unplugs and reconnects the primary monitor.
It also builds a GPU renderer test for a host with a GBM/EGL render device.
The benchmark reports median and p95
4K redraw, shared-memory texture upload, and DMA-BUF copy times.

```sh
build/nimony-ci/test-gpu-renderer /dev/dri/card0 --benchmark-4k
```

### Capture on mock KMS

With libpng installed, `sh tools/check-nimony.sh` runs `tests/kms/tmcp.nim`
against the stdio adapter and a mock display. It checks the default-off
socket, MCP handshake, PNG dimensions, changing Wayland content, lock and
unlock behavior, and socket cleanup.

Use a grim build with `ext-image-copy-capture-v1` to check the private
screenshot path through completed mock page flips. A run checks capture
both with and without the cursor.

```sh
mkdir -p build/kms-capture
cc -std=gnu17 -Wall -Wextra -Werror -DLAME_MOCK_PRIVATE_TEST \
  $(pkg-config --cflags libseat libdrm gbm) -c tests/kms/mock_drm.c \
  -o build/kms-capture/mock_drm.o
nimony c --path:src --nimcache:build/kms-capture/client-cache \
  -o:build/kms-capture/simple-shm examples/simple_shm.nim
nimony c --path:src --nimcache:build/kms-capture/cache \
  --passC:"$(pkg-config --cflags libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)" \
  --passL:"$(pwd)/build/kms-capture/mock_drm.o -Wl,--wrap=connect $(pkg-config --libs libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)" \
  -o:build/kms-capture/mock-standalone examples/standalone.nim
python3 -B tests/kms/capture.py --mock-standalone build/kms-capture/mock-standalone \
  --simple-shm build/kms-capture/simple-shm --grim /usr/local/bin/grim
```

To test Screenshot on that host, add `-d:lameScreenshotPortal` to the
standalone build and `gio-2.0 libpng` to both `pkg-config` calls. Then run
`tests/portal/screenshot.py` with `--mock-standalone build/kms-capture/mock-standalone`
instead of `--host`. The native mode checks a held page flip, lock and unlock,
and output power-off and recovery.

### Physical output and terminals

Use a separate login as the user who owns the active Wayland session. The
harness needs Python 3.8 or later, seatd, `wayland-info`, Foot, Alacritty,
and working noninteractive `sudo` for console switching and the evdev helper.
Pick two unused VTs at a getty login prompt.

```sh
mkdir -p build/physical-tools
cc -Wall -Wextra -Werror tests/real-apps/evdev-input.c \
  -o build/physical-tools/evdev-input
cc -Wall -Wextra -Werror tests/real-apps/drm-output.c \
  $(pkg-config --cflags --libs libdrm) -o build/physical-tools/drm-output
cc -Wall -Wextra -Werror -fPIC -shared tests/real-apps/connector-loss.c \
  $(pkg-config --cflags --libs libdrm) -o build/physical-tools/connector-loss.so
```

Set the paths, connector, VTs, device names, and both modes for your machine.
Use the [standalone build](standalone.md#build-and-start) and
[`simple-shm` client](../README.md#run-the-headless-server).
This command checks that the desktop and devices are ready for a live run.

```sh
python3 -B tests/real-apps/physical.py \
  --standalone build/lame-standalone --simple-shm build/simple-shm \
  --kms-probe build/physical-tools/drm-output \
  --evdev-input build/physical-tools/evdev-input \
  --connector-loss build/physical-tools/connector-loss.so \
  --drm /dev/dri/card0 --connector "$connector" \
  --baseline-socket "$desktop_socket" --baseline-vt "$desktop_vt" \
  --vt "$test_vt" --away-vt "$away_vt" \
  --keyboard-device "$keyboard" --keyboard-name "$keyboard_name" \
  --pointer-device "$pointer" --pointer-name "$pointer_name" \
  --initial-mode 1920x1080@60 --alternate-mode 3840x2160@60 \
  --logs build/physical-smoke
```

Repeat with `--run` to switch VTs and test the display. The harness checks
mode changes, power cycling, simulated connector loss, and VT reactivation
while keeping both terminal PTYs open and comparing clipboard bytes.
A watchdog restores the original VT if the test stops responding.
On Linux the console defaults to `/dev/tty0`. Use `--consolekit` for a
ConsoleKit desktop and `--seatd-socket` when seatd uses a different path.

- Use `--grim /absolute/path/to/grim` to verify captured pixels at the alternate mode.
  On a build with `-d:lameLiveVnc`, use `--vnc-viewer /absolute/path/to/viewer`
  to check the mirror and session-lock blackout with the viewer from
  `tools/check-vnc.sh`.
- Use `--soak-seconds 28800 --soak-interval 300` for a workday run with
  repeated checks. Choose a new log directory for every live run.
- Use `--flip-trace PATH` with `--simple-shm` to record idle and active
  page flips at the alternate mode.

LAME has driven 1080p and 4K on a FreeBSD Radeon 780M through these display
transitions while keeping Foot and Alacritty connected. The Linux smoke test
in a VirtIO guest exercised changing frames and evdev input.

### Measure page-flip pacing

Build the tracer and run it on a spare VT. It records kernel timestamps and
vblank sequence numbers for completed flips. Use one output and mode for
the portion of the trace you analyze.

```sh
mkdir -p build
cc -std=gnu17 -fPIC -shared $(pkg-config --cflags libdrm) \
  tests/kms/flip_trace.c -o build/flip-trace.so -ldl
```

Use `--flip-trace "$PWD/build/flip-trace.so"` with the physical harness, or
set `LD_PRELOAD` to that library and `LAME_FLIP_TRACE` to an absolute output
path in the standalone process's environment. Analyze the samples with
`python3 tests/kms/flip_pacing.py path/to/flips.tsv`.
