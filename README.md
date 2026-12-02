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
| Text input v3 | Nested LAME bridges field state and edits to the host. A trusted local input method on standalone can compose text for the active field. |
| Presentation time v2 | Completed DRM page-flip timestamps on standalone with a supported presentation clock. |
| Idle notify v2 and idle inhibition v1 | Input and idle timers with resumptions. Standalone honors visible surface inhibitors, and nested LAME also forwards them to compatible hosts. |
| Session lock v1 | Trusted clients on a private connection can lock the embedded display. |

### Session locking in an embedded display

Give the locker one end of a Unix socket pair and pass the server end to
`attachSessionLocker`. Only explicitly attached clients receive the lock manager.
The locker authenticates the user. If it disconnects, the display stays locked
and the host can attach a trusted replacement.

Record `sessionLockFrame()` alongside each output submission and pass it to
`confirmSessionLock(frame)` after that submission reaches scanout. The display
covers the desktop with opaque black immediately on accepting a lock request.
Once the host confirms presentation, a configured lock surface can replace the
black frame. Hosts using `drawTextures` must clear the full output to opaque
black before the first locked draw and make sure resume or modesetting cannot
restore any unlocked framebuffer while `sessionLocked()` is true.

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

## Embed private output capture

`attachOutputCapturePeer(fd)` takes ownership of a connected Unix stream and
gives that peer access to `ext-image-capture-source-v1` and
`ext-image-copy-capture-v1`. Give the other end only to a process authorized to
read the output. The session offers single-output ARGB8888 and XRGB8888 SHM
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
existing sessions and invalidates their pending submissions.

## Try experimental xdg-shell

Pass `--xdg-shell` to the headless executable to enable the toplevel configure and acknowledgement handshake. The headless loop drives frame callbacks for mapped windows from a 60 Hz monotonic clock.

```sh
runtime_dir="$(mktemp -d)"
nimony c --path:src --nimcache:build/nimony-cache -o:build/lame-headless examples/headless.nim
build/lame-headless --xdg-shell "$runtime_dir/wayland-lame"
```

Embedders can pass `experimentalXdgShell = true` to `newDisplayServer` and call `repaint(timeMs)` from their repaint loop. Call `compose()` to retrieve an independent premultiplied ARGB snapshot. Set `enableInput = true` and `manageWindows = true` to feed seat events and enable cascading, click-to-raise, and pointer-driven moves and resizes. Each popup stays above its parent within the same stacking group. The prototype supports non-grabbing popups and positioner constraints.
