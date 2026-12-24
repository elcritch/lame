# LAME

LAME is a Wayland compositor and a Nim library for embedding one. Run it in
a window inside an existing Wayland session, on a DRM/KMS display, or headless.
It handles xdg-shell windows and popups, clipboard selections, drag and drop,
and scaled outputs.

## Run the headless server

Install Nimony 0.6.4 and a C compiler. The
[CI installer](tools/install-ci-nimony.sh) sets up the pinned compiler on
Linux or FreeBSD amd64. From the repository root, build the server and the
animated `simple-shm` client.

```sh
mkdir -p build
nimony c --path:src --nimcache:build/nimony-cache \
  -o:build/lame-headless examples/headless.nim
nimony c --path:src --nimcache:build/nimony-cache \
  -o:build/simple-shm examples/simple_shm.nim

runtime_dir=$(mktemp -d /tmp/lame.XXXXXX)
build/lame-headless --xdg-shell "$runtime_dir/wayland-lame"
```

In a second terminal, use the socket path printed after `WAYLAND_DISPLAY=`.
The client exits after 60 frame callbacks.

```sh
WAYLAND_DISPLAY=/tmp/lame.XXXXXX/wayland-lame build/simple-shm 60
```

Pass `--xdg-shell` to accept ordinary Wayland windows. If you leave out the
socket path, the server listens at `$XDG_RUNTIME_DIR/wayland-nim-test`.
Ctrl+C shuts it down and removes the socket. The reusable `.lock` file stays
in the runtime directory.

LAME can also serve local X11 apps and a window manager on the same display.
See the [experimental native X11 setup](docs/native-x11.md).

You can also build the headless server with Nim 2.2.12 or later.

```sh
nim c -o:build/lame-headless examples/headless.nim
```

## Run LAME inside a Wayland session

Start the nested example from a terminal in your Wayland session. It opens a
resizable window and prints the socket for apps you want to run inside it.

```sh
nimony c --path:src --nimcache:build/nimony-cache \
  -o:build/lame-nested examples/nested.nim
build/lame-nested
```

In another terminal, launch the `simple-shm` client from the headless example
or a terminal such as Foot. Use the printed socket if you chose a custom path.

```sh
WAYLAND_DISPLAY="$XDG_RUNTIME_DIR/lame-nested" build/simple-shm
WAYLAND_DISPLAY="$XDG_RUNTIME_DIR/lame-nested" foot
```

Click a window to raise it and give it keyboard focus. Alt+Tab switches windows,
including minimized ones. Copy and paste with each app's own shortcuts.
See the [application tests](docs/testing.md#nested-applications) for the GTK,
Qt, terminal, and browser checks.

## Run on a DRM/KMS output

The standalone example runs from an active seat on Linux or FreeBSD. It uses
libseat to open the DRM card and the evdev devices you select. To use two
monitors side by side, pass `--connector` once for each. See the
[standalone guide](docs/standalone.md) for the build command, input devices,
scaling, and changing the mode while LAME is running.

From a [FreeBSD text console](docs/standalone.md#start-a-session-from-a-freebsd-text-console),
run `./tools/start-lame.sh wayland` for Foot or `./tools/start-lame.sh x11`
for Fluxbox and xterm. The X11 mode requires a build with `-d:lameNativeX11`.
[Choose the window manager](docs/standalone.md#choose-a-window-manager)
for each mode in `~/.config/lame/window-managers.json`.

- [Screenshots and screen sharing](docs/portals.md) covers the XDG Screenshot
  and ScreenCast portals, the FigDraw consent panel, and PipeWire setup.
- [Take a screenshot with grim](docs/standalone.md#take-a-screenshot-with-grim)
  runs a capture helper directly from the compositor.
- [MCP screenshots](docs/standalone.md#take-a-screenshot-over-mcp) lets local
  tools capture the primary display in an opted-in X11 or Wayland session.
- [VNC desktops](examples/vnc/README.md) covers the local KMS mirror and a
  separate headless desktop that stays up between viewer connections.

## Run the external tiler

The example tiler arranges up to three top-level windows per output. It gives
one window the full work area and divides the area into columns as more
windows open. The policy respects panel reservations and client size limits.

```sh
atlas --project:. rep atlas.lock
mkdir -p build
nimony c -d:lameWindowManager -o:build/lame-headless examples/headless.nim
nimony c -o:build/lame-tiler examples/tiler.nim

runtime_dir=$(mktemp -d /tmp/lame-wm.XXXXXX)
build/lame-headless --window-manager-socket "$runtime_dir/wm" "$runtime_dir/wayland"
```

Set `runtime_dir` to the same directory in another terminal. Run
`build/lame-tiler "$runtime_dir/wm"` there and point Wayland apps at
`WAYLAND_DISPLAY="$runtime_dir/wayland"`. Restarting the tiler leaves the
windows and their apps running. The standalone host accepts the same
build flag and option. See the [window manager protocol and API](docs/embedding.md#window-management).

Window managers written for River's protocol also work. Pass one with
`--river-window-manager /usr/bin/nimdow-wl` to the headless or standalone
host. See [River window managers](docs/embedding.md#river-window-managers).


## Run the window demo on macOS

Build with Nimony 0.6.4 and the Apple command-line tools. The demo shows a
built-in Wayland client with overlapping popups in an AppKit window. Close the
window to stop it.

```sh
mkdir -p build
nimony c --opt:speed --path:src --nimcache:build/nimony-cache \
  -o:build/lame-window examples/window.nim
build/lame-window
```

## Embed LAME

Import `lame` with Nim or Nimony. Open a display with `newDisplayServer` and
call `step` to serve clients. The [embedding guide](docs/embedding.md) covers
frame callbacks, renderer ownership, input, window placement, session lock,
and output capture.

## Local development

Use Nim 2.2.12 or later and Atlas. Atlas installs packages in `deps/` and
updates the compiler's paths in `nim.cfg`. To reproduce the pinned dependency
versions, use `atlas --project:. rep atlas.lock`.

```sh
atlas install
nim test
```

| Command | What it runs |
| --- | --- |
| `nim r --outdir:build tests/twire.nim` | One suite |
| `nim testAll` | The unit suites with ARC, ORC, and atomicArc |
| `nim testThreadsOff` | The unit suites with threads disabled |
| `nim testNimony` | The headless suites with Nimony on `PATH` |
| `nim testLocal` | The Siwin/MetalX display test on macOS, in a graphical session |

See the [test guide](docs/testing.md) for the Linux and FreeBSD CI command,
portal tests, and tests that use real apps or a physical display. The checked-in
bindings let regular builds run without fetching protocol XML. See
[protocol sources and regeneration](protocols/README.md) to update the bindings,
and [design notes](PLAN.md) for the reasoning behind the server's architecture.
