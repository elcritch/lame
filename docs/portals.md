# Screenshots and screen sharing

LAME's standalone host can answer Screenshot and ScreenCast requests from
desktop apps. Screenshot saves a PNG. ScreenCast shares live video of the
primary monitor with one app at a time. On a two-monitor desktop, Screenshot
also captures the primary monitor. The FigDraw consent panel appears there
when either portal asks you to share.

## Build the standalone host

Install the [DRM/KMS dependencies](standalone.md#build-and-start), GLib
(with GIO), and libpng. ScreenCast also needs the PipeWire development files.
This build enables both portals.

```sh
mkdir -p build
nimony c -d:release -d:lameScreenshotPortal -d:lameScreenCastPortal \
  --path:src --nimcache:build/portal-cache \
  --passC:"$(pkg-config --cflags libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor \
    gio-2.0 libpng libpipewire-0.3)" \
  --passL:"$(pkg-config --libs libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor \
    gio-2.0 libpng libpipewire-0.3)" \
  -o:build/lame-standalone examples/standalone.nim
```

For Screenshot alone, omit `-d:lameScreenCastPortal` and `libpipewire-0.3`.
For ScreenCast alone, omit `-d:lameScreenshotPortal`.

## Build the consent panel

The tested build uses FigDraw `3c7ad05` and Binny 0.14.1. Use Nim 2.4.2 with
compiler sources and matching `nifler` and `nifmake` tools. The build uses
FigDraw's `sharedlib` feature and Binny's generated Nimony bindings.
[FigDraw PR #122](https://github.com/elcritch/figdraw/pull/122) ·
[Binny PR #28](https://github.com/elcritch/binny/pull/28)

From the LAME checkout, point `figdraw_dir` at a FigDraw checkout with
that revision. Put Nim 2.4.2 on `PATH` for the Atlas step.

```sh
figdraw_dir=../figdraw
(cd "$figdraw_dir" && atlas --project:. install --features:siwin,sharedlib)
FIGDRAW_DIR="$figdraw_dir" sh tools/build-screenshot-panel.sh build/lame-screenshot-panel
```

Set `NIM` or `NIMONY` if you keep either compiler outside `PATH`. The
script uses the library and bindings already staged in FigDraw's `bin/`,
or runs `nim build_dynlib` to build them. Keep `lame-screenshot-panel`,
`liblame_figdraw_panel.so`, and `libfigdraw_native.so` together. Put them
next to `lame-standalone` or pass `--screenshot-panel-helper` with the
absolute path to the panel. Install HarfBuzz, FriBidi, and a sans-serif font
available through Fontconfig for shaped and bidirectional text.

ScreenCast and interactive screenshots need the panel. For approved
noninteractive screenshots, LAME can capture the output on its own.

## Configure the desktop portal

Install the descriptor for each portal you enable. On most Linux systems
the backend directory is `/usr/share/xdg-desktop-portal/portals`. On FreeBSD
it is usually `/usr/local/share/xdg-desktop-portal/portals`.
[Backend descriptor documentation](https://flatpak.github.io/xdg-desktop-portal/docs/writing-a-new-backend.html)

- Screenshot uses [lame.portal](../examples/portal/lame.portal).
- ScreenCast uses [lame-screencast.portal](../examples/portal/lame-screencast.portal).

Add the corresponding entries under `[preferred]` in the session's active
`portals.conf`. A per-user override normally lives in
`~/.config/xdg-desktop-portal/`. Keep the desktop's other preferences,
including a working Access backend for noninteractive screenshot permission.
[Portal configuration and lookup order](https://flatpak.github.io/xdg-desktop-portal/docs/portals.conf.html)

```ini
[preferred]
org.freedesktop.impl.portal.Screenshot=lame
org.freedesktop.impl.portal.ScreenCast=lame-screencast
```

Run LAME and `xdg-desktop-portal` on the same D-Bus session. LAME needs
`DBUS_SESSION_BUS_ADDRESS` and a user-owned `XDG_RUNTIME_DIR` with mode
`0700`. For ScreenCast, start PipeWire and its session manager, such as
WirePlumber. Start LAME before the portal frontend so the backends are
available when it loads. Pass only the launch options for the portals
you built.

```sh
build/lame-standalone --drm /dev/dri/card0 \
  --input /dev/input/eventN --input /dev/input/eventM \
  --screenshot-portal-native --screencast-portal
```

## Take a screenshot

For an interactive request, choose Region or Window if the app leaves the
target open. Drag a rectangle or click a mapped window, then click Capture
or press Enter. Click Cancel, right-click, or press Escape to decline.
An explicit Screen request opens a confirmation for the whole display.

A region screenshot shows the desktop inside the outline. A window
screenshot contains that window and its popups, clipped to the display
and with transparency preserved. Interactive captures exclude the cursor
and panel. Screenshot targets and their numeric values are in the
[Screenshot API reference](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Screenshot.html).

The frontend checks its permission store for noninteractive requests.
Native capture waits for a completed frame and excludes the cursor. To
use grim for this path, launch with `--screenshot-portal /usr/local/bin/grim`
instead of `--screenshot-portal-native`. Each approved request runs grim
over a fresh private Wayland connection. Use a build that supports
`ext-image-copy-capture-v1`, such as grim 1.5.0.

Each completed request returns a URI for a mode-`0600` PNG in a private
runtime directory. For sandboxed apps, the frontend hands it off through
the Documents portal. LAME removes incomplete images on failure or
cancellation and clears its screenshots at shutdown.

## Share your screen

Select screen sharing in the app. When the local panel appears, click Allow
or press and release Enter. Cancel and Escape decline. Both portals'
selectors need a local pointer and an output of at least 320 by 180
framebuffer pixels. ScreenCast asks again for every new session.

The app receives cursor-free video at the output's framebuffer resolution,
including on scaled displays. Sharing pauses while a portal consent panel
is active. Session close, desktop lock, an output loss, or a mode change
ends the stream. Those display changes also cancel pending screenshots.

See the [portal tests](testing.md#desktop-portals) to exercise both features
with an isolated frontend and a virtual display.
