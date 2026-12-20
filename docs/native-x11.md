# Native X11 in LAME

LAME's experimental X11 server runs local X11 clients alongside Wayland
surfaces. It supports concurrent Xlib connections and an X11 window manager.
Fluxbox and `twm` can manage `xterm` and other clients that use the supported requests.

## Start from a FreeBSD console

Build `build/lame-standalone` with `-d:lameNativeX11` using the
[standalone build command](standalone.md#build-and-start). Pick an unused X11
display number. The standard socket directory `/tmp/.X11-unix` must already
exist and normally belongs to root with mode `1777`.

Install `seatd`, `fluxbox`, and `xterm`. From the text console, run

```sh
./tools/start-lame.sh x11
```

The launcher starts LAME on display `:91`, opens an xterm, and runs Fluxbox.
Exit Fluxbox to stop LAME and return to the console. Closing xterm alone
leaves the desktop running. Native Wayland clients such as `foot` can still
connect. Fluxbox manages only X11 windows.

The launcher disconnects the window manager and its menu commands from console
input and writes their output to `$XDG_RUNTIME_DIR/window-manager.log` for the
life of the session. Use `xterm -e` for menu entries that run terminal programs,
for example `[exec] (Easy Editor) {xterm -e ee}` in your Fluxbox menu.

Set the `x11` key in [window-managers.json](standalone.md#choose-a-window-manager)
to change the default manager. To try a different manager and display for
one session, run

```sh
LAME_X11_WM=twm ./tools/start-lame.sh x11 --x11-display 92
```

To start in Foot with X11 available and no external window manager, run
`./tools/start-lame.sh wayland --x11-display 91`. Exit that first Foot shell
to shut down. For either mode, put additional
[standalone arguments](standalone.md#start-a-session-from-a-freebsd-text-console)
after the mode and any display number.

## Headless and embedded hosts

The headless example accepts the same build flag and `--x11-display` option.
It can also be built with Nim 2.2.12 or later.

```sh
mkdir -p build
nimony c -d:lameNativeX11 --path:src -o:build/headless-x11 examples/headless.nim
runtime_dir=$(mktemp -d)
build/headless-x11 --xdg-shell --x11-display 91 "$runtime_dir/wayland"
```

Embedding hosts built with the same define can call `display.listenX11(91)`
after setting the renderer. Host events delivered through `sendInput` can
reach the X11 window under the pointer. The X11 listener follows the lifetime
of the `DisplayServer`.

## Protocol coverage

| Area | Supported behavior |
| --- | --- |
| Window management | Multiple clients and nested windows, event selection, map and configure redirection, reparenting, stacking, geometry, borders, and save sets. |
| Input | Pointer and keyboard events, focus, asynchronous grabs, and a core US keyboard map. Cursor resources use LAME's compositor cursor. |
| Inter-client communication | Atoms, window properties, X11 selections and conversion events, and synthetic core events. Selections stay within X11. |
| Core drawing | Pixmaps, tiled and parent-relative window backgrounds, root window backgrounds, graphics contexts, rectangular clipping (up to 64 rectangles), image upload and readback, pixel and line drawing, polygon and rectangle fills, basic TrueColor allocation, and the fixed 6×13 bitmap font. |
| RENDER | Direct picture formats, clipping, fill, composite, and alpha glyph sets. |
| MIT-SHM 1.1 | Same-user System V segments for 24-bit ZPixmap uploads and readbacks, with completion events. |
| Accelerated EGL and GLX | DRI3 render-node access and DMA-BUF pixmaps, copy-mode Present, shared-memory SYNC fences, and XFIXES damage regions. Direct GLX supports double-buffered TrueColor windows. |

With the standalone GPU renderer and `libxshmfence` installed, Mesa EGL
clients can render on the GPU and pass their buffers to the native X11
server. LAME copies their presented pixels into its X11 window backing
store. This path uses a GPU readback and a virtual 60 Hz Present clock.
Imported pixmaps are intended for Present and DMA-BUF exchange. Core X11
drawing still uses ordinary pixmaps. The direct GLX path supports apps such
as `glxgears` with a 24-bit TrueColor visual. From the X11 session's
terminal, run `glxgears -info` to see which driver Mesa selected.

The server accepts little-endian connections. It bounds clients, resources,
and request sizes. Fluxbox may warn about missing SHAPE, XINERAMA and RANDR
extensions. Indirect GLX, XKB and XInput2 are also unavailable. Only pixmaps support
temporary retention after a client disconnects. Core clipping supports
rectangles and clearing the mask. Pixmap clip masks are unsupported.
CopyArea and CopyPlane send the graphics exposure events used by xterm scrolling.
LAME processes short bursts of X11 drawing requests before publishing window
updates so menu repaints can share a single composition pass.
After pointer motion over an override-redirect popup, the standalone compositor
gives its owner a short opportunity to redraw the highlight in the cursor frame.
Embedding hosts can call `display.dispatchX11PopupRedraw()` once after dispatching
input and before composing a frame.
The RENDER subset has no gradients, transforms, or subpixel glyph compositing.
MIT-SHM has no shared pixmaps or file-descriptor requests.

X11 clients connect over a Unix socket and must have the compositor's effective
user ID. The listener claims the regular display lock and rejects occupied
socket names. It releases both on normal shutdown.

## Tests

Install a C compiler, Nim 2.2.12 or later, pkg-config, and the Xlib, Xext, and Xrender
development files. The integration test checks composed X11 and Wayland pixels,
a reparenting window manager, input and selections, the two image extensions,
and display cleanup.

```sh
NIMONY=/path/to/nimony sh tools/check-x11.sh
```

Run `sh tools/check-client-gpu.sh /dev/dri/card0` on a machine with a
hardware EGL driver to verify X11 and Wayland client rendering. This test
uses an offscreen display and leaves the current video mode alone.
With `glxgears` and `stdbuf` installed, it also checks that the gears
animate and report a hardware renderer.

Protocol layouts follow the [X Window System Protocol](https://xorg.freedesktop.org/releases/current/doc/xproto/x11protocol.html).
