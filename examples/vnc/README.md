# VNC desktops

LAME has a view-only mirror for its DRM/KMS output and a separate headless
desktop with optional viewer input. Both listen on local Unix sockets.

## Standalone KMS mirror

Add zlib to the [standalone build](../../docs/standalone.md#build-and-start)
and compile with `-d:lameLiveVnc`.

```sh
mkdir -p build
nimony c -d:release -d:lameLiveVnc --path:src --nimcache:build/nimony-kms-vnc-cache \
  --passC:"$(pkg-config --cflags libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor zlib)" \
  --passL:"$(pkg-config --libs libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor zlib)" \
  -o:build/lame-standalone examples/standalone.nim

build/lame-standalone --drm /dev/dri/card0 \
  --vnc-socket "$XDG_RUNTIME_DIR/lame-desktop.rfb"
```

Choose an unused absolute socket path in a directory you own with mode
`0700`. LAME creates the socket with mode `0600` and prints it as
`RFB_SOCKET`. Connect with a viewer that supports Unix sockets.
[TigerVNC viewer manual](https://tigervnc.org/doc/vncviewer.html)

```sh
vncviewer -ViewOnly -Shared "$XDG_RUNTIME_DIR/lame-desktop.rfb"
```

The mirror reads completed DRM page flips from the primary output at its
physical resolution, including the cursor. It needs a monotonic presentation
clock and reads frames only while viewers are connected. A viewer may see black while
waiting for a flip or when the output is unavailable. Viewers that support
desktop resizing follow mode changes.

At session lock, LAME disconnects viewers and clears the cached desktop.
A viewer can reconnect to a black frame while locked. The first completed
unlocked flip restores the desktop.

## Headless VNC desktop

The headless example keeps Wayland apps running between viewer connections.
A new viewer can request a complete frame. Build with Nimony, xkbcommon,
and zlib.

```sh
mkdir -p build/vnc
vnc_cflags=$(pkg-config --cflags xkbcommon zlib)
vnc_libs=$(pkg-config --libs xkbcommon zlib)
nimony c -d:release --path:src --nimcache:build/vnc/cache \
  ${vnc_cflags:+--passC:"$vnc_cflags"} --passL:"$vnc_libs" \
  -o:build/vnc/headless-vnc examples/vnc/headless.nim

runtime_dir=$(mktemp -d /tmp/lame-vnc.XXXXXX)
build/vnc/headless-vnc --size 1280x720 "$runtime_dir"
```

In another terminal, launch apps with the printed `WAYLAND_DISPLAY` path and
connect the viewer to the printed `RFB_SOCKET` path. The runtime directory
must be yours and have mode `0700`. Ctrl+C or SIGTERM removes both sockets
when the desktop shuts down.

### Enable local viewer input

Add `--control` to enable a virtual Wayland keyboard and pointer. The first
viewer to send a key press or pointer event takes control. LAME releases held
keys and buttons when that viewer disconnects. Another viewer can take over.
LAME blocks viewer input while the session is locked and maps keys through
the host's xkbcommon layout.

## Tests

Install Python 3 and the LibVNCClient development files alongside the
dependencies for the host you're testing. Set `NIMONY` if the compiler
is outside `PATH`.

```sh
sh tools/check-vnc.sh
sh tools/check-kms-vnc.sh
```

The headless check uses an independent Raw and ZRLE viewer to compare
full frames and partial updates across reconnects. It also checks socket
permissions and viewer input. With Foot installed, you can verify that the
same terminal PTY keeps receiving input across two viewer connections.

```sh
python3 -B tests/vnc/foot_control.py build/vnc/headless-vnc
```

The KMS check covers completed flips, resize, output loss and recovery,
and black frames during session lock. It runs with mock DRM and local
viewers.

## RFB implementation

LAME handles true-color negotiation, Raw and ZRLE updates, and desktop
resize announcements. A ZRLE connection keeps its own zlib stream and
encodes 64×64 tiles as solid, packed-palette, or raw data.
[RFB specification](https://www.rfc-editor.org/rfc/rfc6143#section-7.7.6)

The server can serve up to eight viewers. Each viewer keeps its own damage
and pending updates. The server writes updates in bounded strips so one
slow viewer can catch up while others keep receiving frames.
