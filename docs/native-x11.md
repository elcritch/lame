# Native X11 in LAME

LAME's experimental X11 server runs local X11 clients alongside Wayland
surfaces. It supports concurrent Xlib connections and an X11 window manager.
`twm` can manage `xterm` and other clients that use the supported requests.

## Start from a FreeBSD console

Build `build/lame-standalone` with `-d:lameNativeX11` using the
[standalone build command](standalone.md#build-and-start). Pick an unused X11
display number. The standard socket directory `/tmp/.X11-unix` must already
exist and normally belongs to root with mode `1777`.

```sh
./tools/start-lame.sh --x11-display 91
```

In Foot, start the window manager and a terminal. The launcher sets `DISPLAY`
for the shell and its children. The compositor prints the assigned `DISPLAY`
for clients you start from elsewhere.

```sh
twm &
xterm &
```

For a different DRM or input configuration, put `--x11-display 91` first and
then supply your regular [standalone arguments](standalone.md#start-a-session-from-a-freebsd-text-console).
Close the first Foot terminal to stop LAME and disconnect its X11 clients.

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
| Core drawing | Pixmaps, graphics contexts, rectangular clipping (up to 64 rectangles), image upload and readback, pixel and line drawing, rectangle fills, basic TrueColor allocation, and the fixed 6×13 bitmap font. |
| RENDER | Direct picture formats, clipping, fill, composite, and alpha glyph sets. |
| MIT-SHM 1.1 | Same-user System V segments for 24-bit ZPixmap uploads and readbacks, with completion events. |

The server accepts little-endian connections. It bounds clients, resources,
and request sizes. Extensions such as GLX, RANDR, XKB, and XInput2 are currently
unavailable. Core clipping supports rectangles and clearing the mask. Pixmap
clip masks are unsupported. The RENDER subset has no gradients, transforms, or subpixel glyph
compositing. MIT-SHM has no shared pixmaps or file-descriptor requests.

X11 clients connect over a Unix socket and must have the compositor's effective
user ID. The listener claims the regular display lock and rejects occupied
socket names. It releases both on normal shutdown.

## Tests

Install a C compiler, Python 3, pkg-config, and the Xlib, Xext, and Xrender
development files. The integration test checks composed X11 and Wayland pixels,
a reparenting window manager, input and selections, the two image extensions,
and display cleanup.

```sh
NIMONY=/path/to/nimony sh tools/check-x11.sh
```

Protocol layouts follow the [X Window System Protocol](https://xorg.freedesktop.org/releases/current/doc/xproto/x11protocol.html).
