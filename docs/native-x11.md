# Experimental native X11 listener

LAME can accept a local Xlib connection and composite a single X window
alongside Wayland surfaces. The same display event loop reads X11 requests
and uploads the window's pixels into an ordinary scene layer. No Xwayland
process or X11 server library is required.

## Try it

Build the headless example with Nimony and choose an unused local display
number. The standard X socket directory `/tmp/.X11-unix` must already exist.
On multi-user systems it normally belongs to root and has mode 1777.

```sh
mkdir -p build
nimony c -d:lameNativeX11 --path:src -o:build/headless-x11 examples/headless.nim
runtime_dir=$(mktemp -d)
build/headless-x11 --xdg-shell --x11-display 91 "$runtime_dir/wayland"
```

Connect an Xlib client implementing the subset below with `DISPLAY=:91`.
The example has no physical output. For a test client that draws and checks
the composed output over a mapped Wayland window, run the integration test.
It needs a C compiler, Python
3, pkg-config, and the Xlib development files.

```sh
NIMONY=/path/to/nimony sh tools/check-x11.sh
```

The headless example also builds with Nim 2.2.12 using
`nim c -d:lameNativeX11 -o:build/headless-x11 examples/headless.nim`.

Embedding hosts built with the same define can call
`display.listenX11(91)` after renderer setup. The existing `step`, `compose`,
and `close` methods service, render, and clean up the X display. Without
the call or the headless command-line option, LAME starts only its Wayland
listener.

## Protocol coverage

The listener accepts one little-endian X11 11.0 client at a time and
advertises one 24-bit TrueColor visual. The screen size comes from the
primary logical output at connection time.

| Core requests | Supported behavior |
| --- | --- |
| CreateWindow, ChangeWindowAttributes | One borderless InputOutput child of the root. Background pixel and ExposureMask are supported. A border pixel is accepted for the zero-width border. |
| MapWindow, UnmapWindow, DestroyWindow | Map or hide the scene layer, send a selected Expose event at map, release the layer on destruction or disconnect. |
| CreateGC, ChangeGC, FreeGC | Eight graphics contexts, including Xlib's default GC. Foreground and background pixel values are accepted. Drawing uses the foreground with solid GXcopy. |
| PolyFillRectangle | Clip solid fills to the window. |
| PutImage | Clip depth-24 ZPixmap uploads using little-endian 32-bit pixels. |
| QueryExtension, GetProperty, GetInputFocus, NoOperation | Return absent extensions, absent properties, and PointerRoot focus. GetInputFocus also serves XSync round trips. |

Windows are limited to 1024 × 1024 and requests to 16 KiB. A fill can
contain up to 16 rectangles and cover up to 1,048,576 pixels counting overlap.
Each dispatch yields after one raster or window allocation request. Most
desktop applications require more core requests, fonts, pixmaps, input
events, selections, window manager conventions, or extensions such as
RENDER and MIT-SHM. Those features are outside this experiment.

The listener accepts connections only on the filesystem socket and checks
the peer's effective user ID. On Linux it also reserves the matching abstract
socket name so Xlib reliably reaches the filesystem listener. This is same-user access, without Xauthority cookie authentication
or TCP. LAME claims the conventional display PID lock before binding and
refuses occupied paths. Normal shutdown removes its socket and lock. After
an unclean exit, choose a free display number or check the old files before
removing them.

The wire layouts follow the [X Window System Protocol](https://xorg.freedesktop.org/releases/current/doc/xproto/x11protocol.html).
