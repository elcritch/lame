# Lame

Lame is a Wayland display server written in Nim. The headless server listens on a Unix socket, handles registry discovery and round trips, and advertises version 1 of `wl_compositor`, `wl_shm`, and a virtual `wl_output`. A client can attach an ARGB8888 or XRGB8888 shared-memory buffer, destroy the pool, and commit the surface. Lame copies the pixels and releases the buffer.

Embedders can observe attachments through `newDisplayServer(socketPath, onCommit = ...)` and drive the display with `step(timeoutMs)`. Each callback receives the client ID, surface ID, attach offset, and a packed CPU frame, or `none` on detach. This works for inspecting roleless surfaces. Input dispatch is planned. [Implementation plan](PLAN.md)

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
```

LAME cascades new windows and raises the window you click. The active window receives keyboard input. Clients can request interactive moves and edge resizes from a pointer press. LAME scales the composed output and pointer coordinates to the host window and uses host frame callbacks to pace its clients.

Alacritty and `simple-shm` were tested together under Sway 1.12 on FreeBSD. Their test checked stacking, typing, scrolling, and focus changes. A separate Wayland client verified move and resize with Sway pointer input.

## Run on a DRM/KMS output

The standalone example runs a single-output compositor from an active seat on Linux or FreeBSD. Build it with Nimony and the development files for libseat, libdrm, libinput, and xkbcommon.

```sh
nimony c --path:src --nimcache:build/nimony-kms-cache \
  --passC:"$(pkg-config --cflags libseat libdrm libinput xkbcommon)" \
  --passL:"$(pkg-config --libs libseat libdrm libinput xkbcommon)" \
  -o:build/lame-standalone examples/standalone.nim
```

From a seat with an available DRM card and connected output, pass the card and the evdev paths for the pointer and keyboard. Repeat `--input` for each device. LAME uses libseat for device access and prints its client socket on startup.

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

In a Linux guest with a VirtIO GPU, the standalone compositor presented changing
frames at 1280×800 and delivered evdev pointer motion and key events to a client.
On FreeBSD, physical scanout was verified on an AMD Radeon 780M using `amdgpu`,
including keyboard and pointer delivery and an away-and-back VT switch.

## Try experimental xdg-shell

Pass `--xdg-shell` to the headless executable to enable the toplevel configure and acknowledgement handshake. The headless loop drives frame callbacks for mapped windows from a 60 Hz monotonic clock.

```sh
runtime_dir="$(mktemp -d)"
nimony c --path:src --nimcache:build/nimony-cache -o:build/lame-headless examples/headless.nim
build/lame-headless --xdg-shell "$runtime_dir/wayland-lame"
```

Embedders can pass `experimentalXdgShell = true` to `newDisplayServer` and call `repaint(timeMs)` from their repaint loop. Call `compose()` to retrieve an independent premultiplied ARGB snapshot. Set `enableInput = true` and `manageWindows = true` to feed seat events and enable cascading, click-to-raise, and pointer-driven moves and resizes. Each popup stays above its parent within the same stacking group. The prototype supports non-grabbing popups and positioner constraints.
