# Lame

LAME is a Wayland compositor written in Nim with nested Wayland and standalone DRM/KMS examples built with Nimony. It handles shared-memory windows, xdg-shell toplevels and popups, clipboard selections, drag and drop, and live output changes. Core globals include `wl_compositor` v6, `wl_subcompositor` v1, `wl_shm` v2, and `wl_output` v4.

Embedders can observe attachments through `newDisplayServer(socketPath, onCommit = ...)` and drive the display with `step(timeoutMs)`. Each callback receives the client ID, surface ID, attach offset, and a packed CPU frame, or `none` on detach. Set `enableInput = true` to expose a virtual `wl_seat` v5 and `wl_data_device_manager` v3 for clipboard and drag-and-drop support. [Implementation plan](PLAN.md)

A host using `setRenderer` keeps its backend context alive until `display.close()`
returns. Closing disconnects clients, retires outstanding DMA-BUF copy fences,
and releases the display's surface and cursor textures. Replacing a renderer
before accepting clients releases the cursor theme uploaded to the previous
backend. Install the theme after setting the renderer.

## Host window management

After a display step, a host can enumerate `display.managedWindows()` to get
mapped xdg toplevels, their display-local IDs, parent IDs, titles, app IDs,
current logical bounds, and client size limits. Use `display.placeWindow(id,
bounds)` to request a position and size. The window moves when the client
acknowledges the configure and commits its surface. A child popup follows its
parent. Superseding a pending placement prevents an older acknowledgment
from moving the window back. While the session is locked the inventory is
empty and placement requests return false.

Run `atlas --project:. rep atlas.lock` to fetch the pinned Nimony-compatible cborious and Thetos
revisions. A host can `import lame/windowcbor` and call
`encodeWindowInventory(display.managedWindows())`.
`decodeWindowInventory(data)` reads the resulting array of canonical CBOR maps.
Run `nimony c -r --outdir:build tests/wm/twindowcbor.nim` to check the round-trip.

### Run the external tiler

LAME can serve a private window manager socket alongside its Wayland socket.
Build `examples/headless.nim` or `examples/standalone.nim` with
`-d:lameWindowManager` and pass `--window-manager-socket` with an absolute path
in a user-owned directory with mode `0700`. The manager socket has mode `0600`.
One manager connects at a time. The host keeps the windows, their placements,
and the Wayland connections alive when the manager exits.

```sh
atlas --project:. rep atlas.lock
mkdir -p build
nimony c -d:lameWindowManager -o:build/lame-headless examples/headless.nim
nimony c -o:build/lame-tiler examples/tiler.nim
runtime=$(mktemp -d /tmp/lame-wm.XXXXXX)
printf 'Runtime directory is %s\n' "$runtime"
build/lame-headless --window-manager-socket "$runtime/wm" "$runtime/wayland"
```

In another terminal, set `runtime` to the printed directory and run
`build/lame-tiler "$runtime/wm"`. Launch Wayland apps with
`XDG_RUNTIME_DIR="$runtime" WAYLAND_DISPLAY=wayland`. On each output, the tiler
arranges up to the three oldest mapped windows without parents. A single window
gets the full logical work area. Two or three windows share it in equal columns,
oldest on the left. The tiler respects client size limits and panel reservations.
It assigns a window to the output with the largest overlap with its committed
bounds. Ties go to the first matching output in the snapshot, with the primary
output first. Opening or closing a window, changing a work area, or unplugging
an output updates the layout. You can restart the tiler while the apps keep running.

Embedders can `import lame/windowmanager`, call `openWindowManager(path)`, and
call `manager.step(display)` after each `display.step()` with a short timeout.
Close the endpoint with `manager.close()`. External managers connect with
`connectWindowManager(path)`. Use `snapshotOutputs()` for an immediate snapshot,
`waitForOutputs(revision)` to wait for changes, and `place(revision, id, bounds)`
to position a window. Passing zero to a wait returns the current state immediately.
Intermediate changes may coalesce. The original `snapshot()` and `waitForChange()`
methods provide the primary work area.

Nimony policies can import `lame/windowindex` to build a Thetos persistent
sorted map of mapped windows. Keys are stable window IDs. Updating an index
shares unchanged entries and preserves previous versions for layout comparisons.
The sample tiler uses the ascending ID order to select its oldest root windows.
The wire representation is ordinary CBOR and works with other languages.

```nim
var windows = default(WindowIndex)
var revision = 0'u64
while true:
  let state = manager.waitForOutputs(revision)
  windows = windows.indexedWindows(state)
  # Apply the layout policy using state.outputs and windows.values.
  revision = state.revision
```

### Private window manager protocol v1

Messages travel over a Unix stream socket. Each frame consists of an unsigned
32-bit big-endian payload length and one definite-length CBOR array. Requests
are limited to 128 bytes and replies to 4 MiB. Send one request at a time and
read its reply before sending another. Each message starts with the version and
opcode. A wait with zero, a stale revision, or a revision never issued on this
connection returns current state immediately. A wait on the current revision
completes on changes to window metadata, mapping, committed bounds, work area,
or lock state. Unrelated repaints leave the wait pending. After a disconnect,
a replacement manager can acquire the socket and request a fresh snapshot.

| Direction | CBOR array | Meaning |
| --- | --- | --- |
| Manager to host | `[1, 0]` | Request a snapshot. |
| Manager to host | `[1, 2, revision]` | Wait for a change to the last snapshot on this connection. The reply uses opcode 0. |
| Host to manager | `[1, 0, revision, locked, workArea, windows]` | Current snapshot. `workArea` is `[x, y, width, height]` in global logical coordinates. `windows` is the canonical CBOR inventory described above. |
| Manager to host | `[1, 3]` | Request a snapshot with all active outputs. |
| Manager to host | `[1, 4, revision]` | Wait for a change to the window or output inventory. The reply uses opcode 3. |
| Host to manager | `[1, 3, revision, locked, outputs, windows]` | Each output is `[id, bounds, workArea]`, primary first. Both rectangles are `[x, y, width, height]` in global logical coordinates. The ID is stable until the host removes the output. |
| Manager to host | `[1, 1, revision, windowId, [x, y, width, height]]` | Request one placement using a revision from this connection. |
| Host to manager | `[1, 1, status]` | `0` accepted, `1` stale revision, `2` unavailable window or geometry, `3` locked. |

Each window map contains unsigned `id` and `parentId`, text `title` and `appId`,
an integer `bounds` map with `x`, `y`, `width` and `height`, and integer
`minWidth`, `minHeight`, `maxWidth` and `maxHeight` size limits. A `parentId` of
zero means no mapped parent. A zero size limit means the client left it unset.

Both snapshot types track window changes, the primary work area, and lock
transitions. The all-output snapshot also tracks output additions and removals
and changes to any output's logical bounds or work area. Switching snapshot
types returns the requested state immediately. Placement
requires the last revision returned to the manager to still be current. The
compositor evaluates each placement independently. An accepted placement takes
effect when the client acknowledges its configure and commits its surface.
While locked, window and output inventories are empty and the primary work area is zero.
Malformed frames and unsupported versions close the manager connection.

After replaying the Atlas lock, install Foot and run `sh tools/check-window-manager.sh`
to run the protocol, lock, and Foot tests. These check live retiling, PTY
survival across a tiler restart, and independent layouts on two headless
outputs. The two-output test unplugs a scaled output and verifies that the
same terminals retile on the survivor.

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
| Text input v3 | Nested LAME bridges field state and edits to the host. A trusted local input method on standalone can compose text for the active field. |
| Presentation time v2 | Completed DRM page-flip timestamps on standalone with a supported presentation clock. |
| Idle notify v2 and idle inhibition v1 | Input and idle timers with resumptions. Standalone honors visible surface inhibitors, and nested LAME also forwards them to compatible hosts. |
| Session lock v1 | Trusted clients on a private connection can lock the embedded display. |

### Session locking in an embedded display

Give the locker one end of a Unix socket pair and pass the server end to
`attachSessionLocker`. Only explicitly attached clients receive the lock manager.
The locker authenticates the user. If it disconnects, the display stays locked
and the host can attach a trusted replacement.

Record `sessionLockFrame()` alongside each output submission and call
`confirmSessionLock(outputId, frame)` after that submission reaches scanout.
The display covers the desktop with opaque black immediately on accepting a
lock request. The locker gets its `locked` event after every active output has
presented a frame with the current token. The request stays pending when there
are no active outputs. Output additions, removals, and geometry changes
invalidate a pending token. Hosts call `invalidateSessionLockPresentation(outputId)`
when a scanout epoch changes without a new output mode or identity.

After confirmation, each configured lock surface can replace black on its own
output. An output with no usable lock surface stays black. Hosts using
`drawTextures` must clear the full output to opaque black before the first
locked draw and make sure resume or modesetting cannot restore an unlocked
framebuffer while `sessionLocked()` is true.

The standalone KMS host waits for a page-flip completion for the current lock
frame on its active output. While locked, it activates new, resumed, and
reconnected scanout with a black framebuffer. It blanks the output when releasing
the DRM device during a VT switch.

Pass `--lock-idle-seconds 300` to blank a confirmed standalone lock after five
minutes without seat input. A visible locker idle inhibitor holds the output on.
Keyboard, pointer, or gesture activity wakes it through the locked modeset path.
Explicit output power-off stays in effect until an output-control `on` request.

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

The experimental [headless VNC desktop](examples/vnc/README.md) keeps Wayland apps running between viewer sessions. The optional Nimony build uses a private Unix socket for local RFB viewers.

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

An embedder can attach a trusted clipboard manager with
`attachClipboardManager(server, fd)` on a display with input enabled. Pass the
other end of a private Unix socket pair to the manager with `WAYLAND_SOCKET`.
The manager can use `ext-data-control-v1` to take over the regular and primary
selections and keep their contents after the original owner exits. Clients on
the display socket keep the standard focus-based clipboard behavior. Session
lock suspends new data-control transfers until unlock.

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

To view this output over a private Unix socket, enable the optional
[standalone VNC mirror](examples/vnc/README.md#standalone-kms-mirror).

Pass `--clipboard-manager` with the absolute path to a foreground clipboard
manager that supports `ext-data-control-v1`. Each `--clipboard-arg` supplies one
argument. For example, with `wl-clip-persist` 0.5.0 installed at this path, add
`--clipboard-manager /usr/local/bin/wl-clip-persist --clipboard-arg --clipboard --clipboard-arg both`
to keep both selections available after their original sources exit.
LAME gives the manager a private Wayland connection with selection access
independent of focus. [wl-clip-persist](https://github.com/Linus789/wl-clip-persist/tree/v0.5.0)

Pass `--session-locker` with the absolute path to a foreground
`ext-session-lock-v1` locker that authenticates the user. Each `--locker-arg`
supplies one argument. Signal the compositor with `kill -USR1 "$lame_pid"`
to launch the locker or to replace an exited locker after a crash. Add
`--lock-on-start` to launch it during startup. The compositor locks once it
accepts the locker’s request and acknowledges the lock after safe presentation.
The private connection grants this process permission to unlock the session.

Pass `--input-method` with the absolute path to a foreground Wayland input
method that supports `zwp_input_method_v2` and `zwp_virtual_keyboard_v1`.
Repeat `--input-method-arg` to supply arguments. LAME sends the trusted helper
the active field's text state and accepts preedit, commit, and delete requests.
The helper can grab hardware keyboard events while that field is active and
forward keys through a virtual keyboard using the seat's current keymap.
LAME ends the grab when the field deactivates or the session locks. Candidate
popup placement is still pending.

An embedder can grant the same capability with `attachInputMethod(server, fd)`
on an input-enabled display by passing the server end of a private Unix socket
pair. Give the other end only to the input method that should receive field
state and keyboard events.

The helper executables receive their private connections through `WAYLAND_SOCKET`.
This requires a native FreeBSD build or Linux with glibc 2.34 or later.
LAME stops and reaps any configured helpers when it shuts down.

Pass `--connector` to select a specific connected output, such as `DP-3`. LAME keeps the mode already active on that connector when it starts. Use `--mode NAME[@HZ]` to select an advertised mode explicitly. On FreeBSD, the text console can be using a different mode from the desktop on another virtual terminal.

```sh
LIBSEAT_BACKEND=seatd build/lame-standalone --drm /dev/dri/card0 \
  --connector DP-3 --mode 1920x1080@60 \
  --input /dev/input/eventN --input /dev/input/eventM
```

Set `--scale 1.5` for fractional display scaling or `--scale 2` for integer scaling.
For example, `--mode 3840x2160@60 --scale 1.5` keeps the 3840×2160 scanout and gives
clients a 2560×1440 logical desktop. Clients using the fractional scale protocol
receive the selected factor. Clients using integer buffer scaling receive the
next whole factor when the configured scale is fractional. The default scale is 1.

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

Standalone retains an imported DMA-BUF while an EGL fence tracks the copy into
compositor-owned storage. It sends `wl_buffer.release` when all reads of that
buffer complete. Backends without fences and copies above the in-flight budget
use a synchronous copy.

On supported hardware, standalone composites window textures with GLES onto GBM
buffers for DRM scanout. It advertises `zwp_linux_dmabuf_v1` v5 when the renderer can
import client buffers. It selects CPU rendering if GPU initialization fails at
startup. The output presents when the scene, cursor, or KMS configuration changes
and can deliver frame callbacks to idle clients without forcing a page flip.
The GPU backend tracks surface and cursor damage for each scanout buffer. It
redraws only the affected area for content updates and cursor motion. Changes to
scene geometry, stacking, and output configuration trigger a full redraw.

In a Linux guest with a VirtIO GPU, the standalone compositor presented changing
frames at 1280×800 and delivered evdev pointer motion and key events to a client.
On FreeBSD with a physical AMD Radeon 780M, Foot and Alacritty kept their original
processes and PTYs through 1080p and 4K mode changes, DRM output off/on, a simulated
DisplayPort disconnect, and a VT switch. Both clipboard directions delivered exact
UTF-8 text. Selections copied before output power cycling, connector loss, and VT
deactivation could still be pasted after recovery.

To measure physical page-flip pacing, build the test tracer and load it into the
standalone process on a spare VT. It records the vblank sequence and timestamp
in microseconds supplied by the kernel on each completed flip. Select a portion
of the trace with one active CRTC, one mode and a running client workload.

```sh
cc -std=gnu17 -fPIC -shared $(pkg-config --cflags libdrm) tests/kms/flip_trace.c -o build/flip-trace.so -ldl
# Set these in the environment of the standalone process
# LD_PRELOAD=/absolute/path/to/build/flip-trace.so LAME_FLIP_TRACE=/absolute/path/to/flips.tsv
python3 tests/kms/flip_pacing.py build/4k-flips.tsv
```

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

On a host with a GBM/EGL render device, the GPU regression test can also measure
4K redraw, SHM texture upload and DMA-BUF snapshot times without changing
the display mode. It alternates two scanout targets and reports median and
p95 rendering times. The SHM timings cover the GPU upload after the pixels
have been read from the client pool.

The standalone GLES backend updates a retained SHM texture from the clipped
damage rectangle when buffer size, pixel format and surface geometry permit.
This limits both the pool read and the texture upload. Initial attachments,
geometry changes, scaling, transforms and viewports use a full copy.

```sh
mkdir -p build
cc -std=gnu17 -O2 -Wall -Wextra -Werror $(pkg-config --cflags libdrm gbm egl glesv2) \
  -Iexamples examples/kms/renderer.c tests/kms/test_gpu_renderer.c \
  $(pkg-config --libs libdrm gbm egl glesv2) -o build/test-gpu-renderer
build/test-gpu-renderer /dev/dri/card0 --benchmark-4k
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

Pass `--grim /absolute/path/to/grim` to capture a uniquely colored terminal
background through the private screenshot connection at the alternate mode. On a
standalone build with `-d:lameLiveVnc`, also pass `--vnc-viewer /absolute/path/to/viewer`
(the LibVNCClient binary built by `tools/check-vnc.sh`). The harness checks the
current terminal pixels on the mirror after modesets, reconnect, power-on and VT
return, and verifies a black mirror while a private test locker holds the lock.
The JSON report records dimensions and hashes. The captured images live only in
the private test runtime directory.

## Take a standalone screenshot

Start the standalone KMS host with `--capture-helper` to authorize an executable
on a private Wayland connection. Use a `grim` build with
`ext-image-copy-capture-v1` support, such as grim 1.5.0. Pass each argument with
`--capture-arg` and add `--capture-arg -c` to include the cursor.

```sh
build/lame-standalone --drm /dev/dri/card0 \
  --capture-helper /usr/local/bin/grim \
  --capture-arg -t --capture-arg png --capture-arg "$XDG_RUNTIME_DIR/screenshot.png"
```

The host launches the helper once at startup. The screenshot contains the
requested output pixels from a completed DRM page flip. Capture follows the
actual scanout mode and needs a usable DRM presentation clock. Locking, output
power-off, connector changes, and VT release revoke existing capture sessions.

The mock KMS test uses a private Wayland socket and `simple_shm`. Build the
example client and link the standalone host against the mock before running the
test.

```sh
mkdir -p build/kms-capture
kms_packages='libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor'
nimony c --path:src --nimcache:build/kms-capture/cache \
  -o:build/kms-capture/simple-shm examples/simple_shm.nim
cc $(pkg-config --cflags libseat libdrm) -c tests/kms/mock_drm.c \
  -o build/kms-capture/mock_drm.o
nimony c --path:src --nimcache:build/kms-capture/cache \
  --passC:"$(pkg-config --cflags $kms_packages)" \
  --passL:"$(pkg-config --libs $kms_packages) $(pwd)/build/kms-capture/mock_drm.o" \
  -o:build/kms-capture/mock-standalone examples/standalone.nim
python3 tests/kms/capture.py --mock-standalone build/kms-capture/mock-standalone \
  --simple-shm build/kms-capture/simple-shm --grim /usr/local/bin/grim
```

## Embed private output capture

`attachOutputCapturePeer(fd)` takes ownership of a connected Unix stream and
gives that peer access to `ext-image-capture-source-v1` and
`ext-image-copy-capture-v1`. Give the other end only to a process authorized to
read the output. Each session selects a published output and offers framebuffer-sized ARGB8888 and XRGB8888 SHM
buffers, with the option to include the cursor in the image. Each completed
capture reports full-frame damage.

Call `setOutputCaptureAvailable(true)` once the host can report realized
frames. Take a `prepareOutputCapture()` token alongside each submission and use
`token.captures()` and `token.captures(true)` to check whether to keep pixels
without or with the cursor. A software presenter can use `compose()` and
`compose(includeCursor = true)` for those snapshots. Pass the corresponding
pixels and system monotonic presentation timestamp to `finishOutputCapture`
when the submitted frame is realized. Call `setOutputCaptureAvailable(false)`
on output loss or power-off. A mode change, output loss, or session lock stops
existing sessions and invalidates their pending submissions. Hosts with several outputs
pass the output ID to both availability and preparation calls. An output change
revokes captures for that output, and session lock revokes them across all outputs.

## Serve the Screenshot portal

The standalone KMS host can serve screen, region, and window PNGs through the
desktop session's XDG Screenshot portal. Build with Nimony,
`-d:lameScreenshotPortal`, Gio, and libpng. Interactive selection also uses
the `lame-screenshot-panel` FigDraw helper.
Enable it with `--screenshot-portal-native`. The host needs
`DBUS_SESSION_BUS_ADDRESS` and a user-owned, mode-0700 `XDG_RUNTIME_DIR`.

For interactive capture, enable the shared library in the FigDraw checkout.
Use Nim 2.4.2 with its compiler sources,
`nifler`, and `nifmake`. The tested FigDraw revision is `ca49e8a` with
Binny `ac5b74d`. [FigDraw PR #122](https://github.com/elcritch/figdraw/pull/122) ·
[Binny's Nimony bindings](https://github.com/elcritch/binny/pull/28)

```sh
(cd ../figdraw && atlas install --features:siwin,sharedlib)
```

From the LAME checkout, build the host and panel with Nimony. The panel build
also uses the same Nim 2 compiler as the native library. It reuses FigDraw's
staged library and bindings from `bin/` or runs `nim build_dynlib` to create
them. Set `NIM` and `NIMONY` to the compiler paths if needed.

```sh
kms_packages='libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor'
portal_packages='gio-2.0 libpng'
nimony c -d:lameScreenshotPortal --path:src --nimcache:build/nimony-cache \
  --passC:"$(pkg-config --cflags $kms_packages $portal_packages)" \
  --passL:"$(pkg-config --libs $kms_packages $portal_packages)" \
  -o:build/lame-standalone examples/standalone.nim
FIGDRAW_DIR=../figdraw sh tools/build-screenshot-panel.sh build/lame-screenshot-panel
build/lame-standalone --drm /dev/dri/card0 --input /dev/input/eventN \
  --screenshot-portal-native
```

Install `lame-screenshot-panel`, `liblame_figdraw_panel.so`, and
`libfigdraw_native.so` together (the libraries use `.dylib` on macOS).
The helper imports Binny's generated Nimony bindings. Its Nim 2 adapter calls
`figdraw/dynlib` for font discovery, text layout, and glyph rasterization.
For HarfBuzz shaping and bidirectional text on Linux or FreeBSD, install
HarfBuzz, FriBidi, and a sans-serif font discoverable by Fontconfig. Place the bundle beside
the compositor executable or pass the helper's absolute path with
`--screenshot-panel-helper`. The helper receives dimensions and labels and
writes one RGBA frame to a pipe. LAME owns input, presentation, the capture
decision, and screenshot pixels. Whole-screen noninteractive capture uses the
compositor alone.

Make `examples/portal/lame.portal` available in the frontend's backend directory
and add `org.freedesktop.impl.portal.Screenshot=lame` under `[preferred]` in the
session's active `portals.conf`. Keep a working
`org.freedesktop.impl.portal.Access` backend configured so the frontend can ask
the user to grant screenshot permission. Start Lame before the frontend.
`examples/portal/lame-portals.conf` shows the Screenshot mapping.

Other Nimony hosts can import `examples/portal/screenshotportal.nim` and call
`portal.start()` after opening the display. Call `portal.step(display)` regularly
on the display thread, outside `display.step`, and `portal.close()` on exit.
Call `display.setOutputCaptureAvailable(true)` when the presenter can report
realized frames. Take a nonzero `portal.screenCaptureRequest()` alongside a frame
submitted to the primary output. After presentation, pass the matching
`completedScreen` request and the `withoutCursor` pixels to `portal.step`.
Supply `available = false` and call `display.setOutputCaptureAvailable(false)`
when the output is unavailable or has been replaced. Discard outstanding
submissions for that output.

For interactive capture, pass `interactive = true` to `start`, forward local
input to `selector.observe` after
`display.sendInput`, and present `selector.paint` or `selector.draw` as a host
overlay while `selector.active()` is true. Redraw when its `revision` changes and
report each realized `prompt` with `selector.markPresented`. Defer output capture
copies while presenting the overlay. See `examples/standalone.nim` for both the
CPU and GPU presenters.

Pass `--input` for each local mouse and keyboard device for the selector.
For an interactive request without a target, choose Region or Window. Drag to
outline a region or click a mapped window to select it. Then click Capture or
press Enter to share the selected pixels. Click Cancel, right-click, or press
Escape to abort. An explicit Screen (`target=1`) request with `interactive=true`
asks for permission to capture the whole output. Explicit Window (`target=2`)
and Area (`target=4`) requests open the corresponding selector. Window images
contain the selected window group clipped to the output, including any
transparent pixels, and exclude overlapping windows. Region images contain the
composited desktop within the outline. Interactive capture uses the primary
output and a local pointer on outputs of at least 320 by 180 framebuffer pixels.
The resulting PNG excludes the cursor and the selector.

The frontend checks its permission store for noninteractive screen requests.
Native capture waits for the next completed frame and excludes the cursor.
To use the explicit helper mode, pass `--screenshot-portal /usr/local/bin/grim`
or call `portal.start(grimPath, socketPath)` in an embedding host. Each approved
request then gives a fresh `grim` process a private Wayland connection. Use a
trusted build with `ext-image-copy-capture-v1` support, such as grim 1.5.0.
An embedding host using the helper reports frames through the private output
capture API above.

Session lock, output loss, and mode changes cancel active requests and block
capture until the output is available again. The backend handles one active
request at a time and removes incomplete images on cancellation or failure.
It returns a file URI for a mode-0600 PNG in a private runtime subdirectory. The XDG frontend exports the file through the Documents
portal for sandboxed clients. The host removes its PNGs at shutdown.

To test with a deterministic virtual output on a separate D-Bus session, use
`dbus-run-session`, Python with PyGObject and GdkPixbuf, and the installed XDG
desktop portal and permission store binaries. The test uses a deny-only Access
fixture and sets an explicit permission in the isolated store for capture.

```sh
mkdir -p build/portal
portal_packages='gio-2.0 libpng'
nimony c --path:src --nimcache:build/portal/cache \
  --passC:"$(pkg-config --cflags $portal_packages)" \
  --passL:"$(pkg-config --libs $portal_packages)" \
  -o:build/portal/host tests/portal/host.nim
python3 tests/portal/screenshot.py --host build/portal/host \
  --frontend /usr/local/libexec/xdg-desktop-portal \
  --store /usr/local/libexec/xdg-permission-store
```

Add `--grim /usr/local/bin/grim` to test the explicit helper mode.

To exercise the region and window selector through the same frontend, build the
fixture app and add `--interactive-window build/portal/window` and
`--panel-helper build/lame-screenshot-panel` to the Python command.
The fixture uses overlapping Wayland windows and local input on a
private headless host.

```sh
nimony c --path:src --nimcache:build/portal/cache \
  -o:build/portal/window tests/portal/window.nim
```

To test the standalone entry point, use the mock KMS build above, adding
`-d:lameScreenshotPortal` to the build flags and `gio-2.0 libpng` to the package list.
Pass `--mock-standalone build/kms-capture/mock-standalone` in place of `--host`
to the same test. Native capture also checks the pixels of a held page flip
after the scene changes, cancellation on session lock, and capture after
unlocking. Both modes check denial while the mock output is powered off and
capture after power-on.

## Share the primary display through PipeWire

The standalone host can provide the XDG ScreenCast portal to video calling and
recording applications. Each session shares one live primary monitor. A local
FigDraw panel shows the requester and asks for approval. The selector requires a
local pointer and a framebuffer of at least 320 by 180 pixels. Click Allow or
press and release Enter on the displayed panel. Cancel or Escape declines.
Every new session requires a fresh decision.

Build the host with Gio, libpng, PipeWire, and the same FigDraw panel bundle
used by the Screenshot portal. Start PipeWire and its session manager on the
desktop session, then start LAME before the XDG portal frontend.

```sh
kms_packages='libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor'
portal_packages='gio-2.0 libpng libpipewire-0.3'
nimony c -d:lameScreenCastPortal --path:src --nimcache:build/screencast-cache \
  --passC:"$(pkg-config --cflags $kms_packages $portal_packages)" \
  --passL:"$(pkg-config --libs $kms_packages $portal_packages)" \
  -o:build/lame-standalone examples/standalone.nim
FIGDRAW_DIR=../figdraw sh tools/build-screenshot-panel.sh build/lame-screenshot-panel
build/lame-standalone --drm /dev/dri/card0 --input /dev/input/eventN --screencast-portal
```

Install `examples/portal/lame-screencast.portal` in the frontend's backend
directory and set `org.freedesktop.impl.portal.ScreenCast=lame-screencast`
under `[preferred]` in the session's active `portals.conf`. To serve Screenshot
alongside ScreenCast, also build with `-d:lameScreenshotPortal`, install its
descriptor, and pass `--screenshot-portal-native`. Both interfaces use the same
backend name and local input grab.

The application receives a PipeWire node through the public portal after
approval. The stream carries cursor-free video from completed presentations
at framebuffer resolution, including on scaled outputs.
Sharing pauses while a portal consent panel is visible. Session close, desktop
lock, output loss, and display mode changes end the stream. This version
supports one session at a time and video only.

To exercise the complete path on a virtual output, run `sh tools/check-nimony.sh`
with the PipeWire development files installed, then run the test below. It uses
Python with PyGObject and GdkPixbuf, `dbus-run-session`, `pw-dump`, WirePlumber,
and the real FigDraw panel. It starts private D-Bus and PipeWire servers.
Adjust the two libexec paths for your installation.

```sh
python3 -B tests/portal/screencast.py --host build/nimony-ci/portal-cast-host \
  --client build/nimony-ci/portal-cast-client --panel-helper build/lame-screenshot-panel \
  --frontend /usr/local/libexec/xdg-desktop-portal --store /usr/local/libexec/xdg-permission-store
```

## Try experimental xdg-shell

Pass `--xdg-shell` to the headless executable to enable the toplevel configure and acknowledgement handshake. The headless loop drives frame callbacks for mapped windows from a 60 Hz monotonic clock.

```sh
runtime_dir="$(mktemp -d)"
nimony c --path:src --nimcache:build/nimony-cache -o:build/lame-headless examples/headless.nim
build/lame-headless --xdg-shell "$runtime_dir/wayland-lame"
```

Embedders can pass `experimentalXdgShell = true` to `newDisplayServer` and call `repaint(timeMs)` from their repaint loop. Call `compose()` to retrieve an independent premultiplied ARGB snapshot. Set `enableInput = true` and `manageWindows = true` to feed seat events and enable cascading, click-to-raise, and pointer-driven moves and resizes. Each popup stays above its parent within the same stacking group. The prototype supports non-grabbing popups and positioner constraints.

The dimensions passed to `newDisplayServer` and `setOutputMode` are framebuffer
pixels. Use `outputScale = 180` or `setOutputScale(180)` for 1.5× scaling.
`outputGeometry()` reports the physical mode and logical size. Feed pointer
positions to `sendInput` in logical coordinates and use the physical pixel
dimensions for `compose()`, `composeCursor()`, and texture render targets.

A host that detects outputs dynamically can pass `enableOutput = false` and
publish each detected output with `addOutput`. The returned ID identifies that
output until `removeOutput` withdraws it. `configureOutput` changes its pixel
mode, scale and position in the logical layout. Surface entry and preferred
scale follow the outputs a surface intersects. The no-argument rendering and
presentation APIs use the primary output. Pass an output ID to `compose`,
`composeCursor`, or `drawTextures` for its framebuffer. An output ID also
identifies each submission and completion through `submitPresentation` and
`finishPresentation`.

Each output has its own layer-shell reservations and work area. Fullscreen
requests can select an output explicitly, maximized windows use the work area
where they are placed, and popups are constrained to their parent's output.
