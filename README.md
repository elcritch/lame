# Lame

LAME is a Wayland compositor written in Nim with nested Wayland and standalone DRM/KMS examples built with Nimony. It handles shared-memory windows, xdg-shell toplevels and popups, clipboard selections, drag and drop, and live output changes. Core globals include `wl_compositor` v6, `wl_subcompositor` v1, `wl_shm` v2, and `wl_output` v4.

Embedders can observe attachments through `newDisplayServer(socketPath, onCommit = ...)` and drive the display with `step(timeoutMs)`. Each callback receives the client ID, surface ID, attach offset, and a packed CPU frame, or `none` on detach. Set `enableInput = true` to expose a virtual `wl_seat` v5 and `wl_data_device_manager` v3 for clipboard and drag-and-drop support. [Implementation plan](PLAN.md)

## Wayland client protocols

| Protocol | Behavior |
| --- | --- |
| xdg-shell v6 | Nested popup grabs, repositioning after acknowledgment and commit, and reactive placement as the parent or output changes. |
| xdg-decoration v1, xdg-dialog v1, and xdg-foreign v2 | Client-side decoration negotiation, modal transient windows, and parenting across client connections. |
| wlr-layer-shell v5 | Panels, launchers, and wallpapers with anchors, reserved work area, keyboard focus policy, and xdg popups. |
| xdg-activation v1 | Short-lived, one-use focus transfer tokens authorized by recent seat input. |
| Primary selection v1 | Selection and middle-click paste on input displays, with its own source and offers. |
| Keyboard shortcuts inhibition v1 | A focused window can receive Alt+Tab. Alt+Shift+Tab remains available to switch windows. |
| xdg-output v3 | Logical geometry, output name, and mode updates. |
| Viewporter, fractional scale, single-pixel buffer, and alpha modifier v1 | Committed crops, scaling, and opacity on CPU and GPU. The current output prefers 1× scale. |
| Relative pointer v1 and pointer constraints v1 | Accelerated and unaccelerated deltas on standalone and compatible nested hosts. Standalone also supports pointer lock and confinement. |
| Pointer gestures v3 | Swipe, pinch, and hold events from libinput on standalone. Nested LAME forwards the gestures supported by the host. |
| Cursor shape v2 | Standalone loads the first frame of each libXcursor theme image. Nested LAME forwards named shapes to compatible hosts. Both draw client cursor surfaces. |
| Text input v3 | Nested LAME forwards field state, cursor geometry, and input method edits while the host grants text input focus. |
| Presentation time v2 | Completed DRM page-flip timestamps on standalone with a supported presentation clock. |
| Idle notify v2 and idle inhibition v1 | Input and idle timers with resumptions. Standalone honors visible surface inhibitors, and nested LAME also forwards them to compatible hosts. |

## Run the window demo on macOS

Build with Nimony 0.6.4 and the Apple command-line tools. The demo opens an AppKit window and presents the composited framebuffer from a built-in Wayland client with overlapping popup surfaces. Close the window to stop the server.

```sh
nimony c --opt:speed --path:src --nimcache:build/nimony-cache -o:build/lame-window examples/window.nim
build/lame-window
```

## Local development

Install Nim 2.2.12 or later and Atlas. On macOS, the display test also needs the Apple command-line tools and a logged-in graphical session with a Metal device.

```sh
atlas install
nim test
nim testLocal
```

`nim test` exercises the codecs, Unix socket transport, shared-memory reader, and display server. On macOS, `nim testLocal` sends a four-color buffer from a Wayland client over a local socket, presents it in a Siwin window using MetalX, and compares the drawable's GPU readback with the submitted pixels.

Use `nim testAll` to run the suites under ARC, ORC, and atomicArc. To reproduce the pinned macOS dependency versions, run `atlas rep atlas.lock`. The server builds offline from the checked-in protocol bindings. [Protocol sources and regeneration](protocols/README.md)

## Build with Nimony

The library and headless server also build with the [Nimony 0.6.4 toolchain](https://nimony.org/download.html) and its C backend. With Nim 2 and Nimony on `PATH`, run the headless suites and build the server:

```sh
nim testNimony
nimony c --path:src --nimcache:build/nimony-cache -o:build/lame-headless examples/headless.nim
```

The Nimony build has been tested on Apple silicon macOS and FreeBSD amd64. `LameError`, `WireError`, `LameOsError`, `LameIoError`, and `ShmError` are available from `import lame` under both compilers. Use Nim 2 for protocol XML regeneration and the Siwin/MetalX display test.

On Linux and FreeBSD amd64, `tools/check-nimony.sh` runs the protocol tests and seeded
decoding and resource-lifetime tests, builds the Unix examples, and runs the mock
KMS lifecycle test. The CI workflow pins Nimony 0.6.4 and runs this script on both
platforms.

## Run the headless server

Pass an absolute path inside a private runtime directory. Lame prints the socket path that clients can use as `WAYLAND_DISPLAY`.

```sh
runtime_dir="$(mktemp -d)"
nim r --outdir:build examples/headless.nim "$runtime_dir/wayland-lame"
```

With no argument, the example uses `$XDG_RUNTIME_DIR/wayland-nim-test`. Ctrl+C removes the socket and releases the advisory lock. The reusable `.lock` file stays in the runtime directory.

## Run the Nimony simple-shm client

The port of Weston's sample draws an animated shared-memory pattern and waits for each compositor frame callback. It connects to `WAYLAND_DISPLAY` in `XDG_RUNTIME_DIR` and uses `wayland-0` by default. Pass a frame count to exit after that many callbacks.

```sh
nimony c --path:src --nimcache:build/nimony-cache -o:build/simple-shm examples/simple_shm.nim
build/simple-shm 60
```

## Run LAME inside a Wayland session

Build the nested example and `simple-shm`, then start LAME from a terminal in the host Wayland session. It opens a resizable host window and prints the socket for its own clients.

```sh
nimony c --path:src --nimcache:build/nimony-cache -o:build/lame-nested examples/nested.nim
build/lame-nested
```

From another terminal, point the demo client at the nested socket.

```sh
WAYLAND_DISPLAY="$XDG_RUNTIME_DIR/lame-nested" build/simple-shm
WAYLAND_DISPLAY="$XDG_RUNTIME_DIR/lame-nested" LIBGL_ALWAYS_SOFTWARE=1 alacritty
WAYLAND_DISPLAY="$XDG_RUNTIME_DIR/lame-nested" foot
```

LAME cascades new windows and raises the window you click. The active window receives keyboard input. Clients can request interactive moves and edge resizes from a pointer press, maximize and restore, enter and exit fullscreen, or minimize. Use Alt+Tab to switch windows and bring a minimized window back. Popup menus can take keyboard focus and dismiss on an outside click. LAME scales the composed output and pointer coordinates to the host window and uses host frame callbacks to pace its clients.

Use each terminal's copy and paste shortcuts to transfer text between windows. LAME
offers the active clipboard selection to the focused client and passes the transfer
descriptor to the source process so it can write the requested MIME type. Clipboard
contents remain available while their source stays connected. Drag and drop negotiates
copy, move, or ask with the receiving client and can display a client-supplied drag icon.

Alacritty and `simple-shm` were tested together under Sway 1.12 on FreeBSD. Their test checked stacking, typing, scrolling, and focus changes. A separate Wayland client verified move and resize with Sway pointer input.
GTK 3 and Qt 6 menu tests verified nested keyboard grabs, submenu selection,
Escape and outside-click dismissal, focus restoration, maximize, and restore
on the same host. An independent libwayland client verified reposition event
ordering and the geometry change on acknowledgment and commit. GTK and Qt
also exchanged exact binary MIME payloads in both drag-and-drop directions.
Waybar, swaybg, and Fuzzel mapped layer surfaces on FreeBSD, and Fuzzel
received exclusive keyboard focus to select an item in a nested Sway session.

### Repeat the native application checks

Run the smoke harness as an unprivileged user on FreeBSD or Linux. It starts a
headless Sway session with a software renderer and a temporary Wayland socket
for each check. Install Python 3.8 or later, Sway with `swaymsg`, and `xkbcli`.
The popup checks also need `pkg-config`, a C compiler, a C++17 compiler, the
GTK 3 and Qt 6 Widgets development files, and Qt 6's Wayland platform plugin.
Install Fuzzel for the launcher check, and Foot and Alacritty for the clipboard
check.

```sh
mkdir -p build
nimony c -d:release --path:src --nimcache:build/nimony-app-cache \
  -o:build/lame-nested examples/nested.nim
python3 -B tests/real-apps/smoke.py --nested build/lame-nested \
  --logs build/real-app-smoke
```

Both toolkits take turns opening a grabbed menu. The harness selects an item
with the keyboard, dismisses the menu with Escape and an outside click, checks
focus restoration, and maximizes and restores the toplevel. Fuzzel must map a
layer surface, receive keyboard focus, and return the second item after Down
and Enter. The clipboard check copies in both directions between Foot and
Alacritty and verifies the exact UTF-8 bytes arriving at each terminal PTY.
Select individual cases with `--check gtk-popup`, `--check qt-popup`,
`--check fuzzel`, or `--check clipboard`. Choose a new `--logs` directory for each run. Its
`checkpoints.json` records check results, application versions, and the SHA-256
of the tested compositor. Each case keeps Sway, LAME, and client logs.

Run the browser check with a local Chromium executable and the
`chrome-devtools-mcp` executable on a host that can run both. This was tested
with Chromium 158 and Chrome DevTools MCP 1.14 on FreeBSD.

```sh
python3 -B tests/real-apps/browser.py --nested build/lame-nested \
  --browser chrome --mcp chrome-devtools-mcp --logs build/browser-smoke
```

The harness launches Chromium in the private nested session with a temporary
profile and a loopback DevTools endpoint. Chrome DevTools MCP fills and submits
a local HTML fixture and verifies its edited title and visible text. The
Wayland trace must show the updated toplevel title and a buffer committed to
the corresponding surface. The log directory records the browser and MCP
versions, the compositor hash, and the Wayland trace.

## Run on a DRM/KMS output

The standalone example runs a single-output compositor from an active seat on Linux or FreeBSD. Build it with Nimony and the development files for libseat, libdrm, libinput, xkbcommon, GBM, EGL, GLESv2, and libXcursor.

```sh
nimony c --path:src --nimcache:build/nimony-kms-cache \
  --passC:"$(pkg-config --cflags libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)" \
  --passL:"$(pkg-config --libs libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)" \
  -o:build/lame-standalone examples/standalone.nim
```

From a seat with an available DRM card and connected output, pass the card and the evdev paths for the pointer and keyboard. Repeat `--input` for each device. LAME uses libseat for device access, reopens configured input paths as devices appear, and prints its client socket on startup.

```sh
build/lame-standalone --drm /dev/dri/card0 \
  --input /dev/input/eventN --input /dev/input/eventM
WAYLAND_DISPLAY="$XDG_RUNTIME_DIR/lame-standalone" build/simple-shm
```

Pass `--connector` to select a specific connected output, such as `DP-3`. LAME keeps the mode already active on that connector when it starts. Use `--mode NAME[@HZ]` to select an advertised mode explicitly. On FreeBSD, the text console can be using a different mode from the desktop on another virtual terminal.

```sh
LIBSEAT_BACKEND=seatd build/lame-standalone --drm /dev/dri/card0 \
  --connector DP-3 --mode 1920x1080@60 \
  --input /dev/input/eventN --input /dev/input/eventM
```

The backend logs the selected mode and CRTC, page flips, and the restoration result. When the seat is deactivated, LAME keeps client connections open and reopens the display and input devices on return.

LAME keeps windows and client connections when the connector disconnects. Frame callbacks
and input pause while the output is unavailable. On reconnect LAME restores its last mode
when the monitor still advertises it, then resumes presenting.

To control the output while LAME is running, start it with a control file and signal
the process after changing the file. The file accepts a mode name, `off`, or `on`.

```sh
control="$XDG_RUNTIME_DIR/lame-output"
LIBSEAT_BACKEND=seatd build/lame-standalone --drm /dev/dri/card0 \
  --connector DP-3 --mode 1920x1080@60 --output-control "$control" &
lame_pid=$!
# After LAME prints its Wayland socket path
printf '%s\n' 3840x2160@60 > "$control"
kill -HUP "$lame_pid"
```

Changing the mode updates the existing `wl_output` and keeps mapped windows. An
unsupported mode leaves the current mode in use. `off` blanks the output and `on`
restores it at the selected mode.

On supported hardware, standalone composites window textures with GLES onto GBM
buffers for DRM scanout. It advertises `zwp_linux_dmabuf_v1` v5 when the renderer can
import client buffers. It selects CPU rendering if GPU initialization fails at
startup. The output presents when the scene, cursor, or KMS configuration changes
and can deliver frame callbacks to idle clients without forcing a page flip.

In a Linux guest with a VirtIO GPU, the standalone compositor presented changing
frames at 1280×800 and delivered evdev pointer motion and key events to a client.
On FreeBSD with a physical AMD Radeon 780M, Foot and Alacritty kept their original
processes and PTYs through 1080p and 4K mode changes, DRM output off/on, a simulated
DisplayPort disconnect, and a VT switch. Both clipboard directions delivered exact
UTF-8 text. Selections copied before output power cycling, connector loss, and VT
deactivation could still be pasted after recovery.

The KMS lifecycle test uses mock DRM and seat interfaces. It covers rejected modes,
pending page flips, power, connector loss, and VT reactivation without a physical display.

```sh
mkdir -p build
cc -std=gnu17 -Wall -Wextra -Werror $(pkg-config --cflags libseat libdrm libinput xkbcommon) \
  -Iexamples/kms examples/kms/output.c examples/kms/session.c \
  tests/kms/mock_drm.c tests/kms/test_live_output.c \
  $(pkg-config --libs libseat libdrm libinput xkbcommon) -o build/test-kms-output
build/test-kms-output
```

### Repeat the physical display and terminal checks

On FreeBSD or Linux, run the harness from a separate login as the user who owns the active
Wayland desktop. It needs Python 3.8 or later, seatd, `wayland-info`, Foot,
Alacritty, and working noninteractive `sudo` for the console and controlled
evdev helper. Select two unused VTs with getty at the login prompt. The harness
uses the second spare VT to force a seat deactivation and reactivation.

```sh
mkdir -p build/physical-tools
cc -Wall -Wextra -Werror tests/real-apps/evdev-input.c \
  -o build/physical-tools/evdev-input
cc -Wall -Wextra -Werror tests/real-apps/drm-output.c \
  $(pkg-config --cflags --libs libdrm) -o build/physical-tools/drm-output
cc -Wall -Wextra -Werror -fPIC -shared tests/real-apps/connector-loss.c \
  $(pkg-config --cflags --libs libdrm) -o build/physical-tools/connector-loss.so
```

Substitute the card, connector, desktop socket and VT, spare VTs, two available
modes, and the identified evdev devices for your machine. Add `--consolekit` if
ConsoleKit manages the desktop. Repeat `--desktop-process` with any desktop
processes whose PIDs you want the harness to verify after restoration.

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

On Linux the console defaults to `/dev/tty0`. Use VTs with an idle getty
and select the seatd socket and evdev paths on that machine. The recorded
physical runs below used FreeBSD. The Linux helper was cross-compiled for amd64.

The command above checks the current desktop, spare VTs, and named devices.
Repeat it with `--run` to hand off the display to LAME. The harness tests mode
changes, power cycling, simulated connector loss, and VT reactivation. It keeps
both terminal PTYs open and compares exact Wayland clipboard bytes across
these transitions. An independent watchdog restores the original VT if the
controller stops responding. A successful run verifies the original desktop's
Wayland roundtrip and physical scanout dimensions and refresh, and records the
compositor hash, PTY identities, and output and clipboard checkpoints.

Use `--soak-seconds 28800 --soak-interval 300` to keep the two terminals open
for a workday and repeat the mode, power, VT, and clipboard checks. Use
`--flip-trace PATH` with `--simple-shm` to record five seconds of idle behavior
and capture kernel completion timestamps while the alternate mode renders 180
frame callbacks. With 3840×2160 as the alternate mode, `4k-flips.tsv` contains
the measured samples. Choose a new `--logs` directory for each live run.

## Try experimental xdg-shell

Pass `--xdg-shell` to the headless executable to enable the toplevel configure and acknowledgement handshake. The headless loop drives frame callbacks for mapped windows from a 60 Hz monotonic clock.

```sh
runtime_dir="$(mktemp -d)"
nimony c --path:src --nimcache:build/nimony-cache -o:build/lame-headless examples/headless.nim
build/lame-headless --xdg-shell "$runtime_dir/wayland-lame"
```

Embedders can pass `experimentalXdgShell = true` to `newDisplayServer` and call `repaint(timeMs)` from their repaint loop. Call `compose()` to retrieve an independent premultiplied ARGB snapshot. Set `enableInput = true` and `manageWindows = true` to feed seat events and enable cascading, click-to-raise, and pointer-driven moves and resizes. Each popup stays above its parent within the same stacking group. The prototype supports non-grabbing popups and positioner constraints.
