# VNC desktops

## Standalone KMS mirror

Build the standalone compositor with `-d:lameLiveVnc` and zlib alongside the usual KMS dependencies.

```sh
mkdir -p build
kms_packages='libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor zlib'
nimony c -d:release -d:lameLiveVnc --path:src --nimcache:build/nimony-kms-vnc-cache \
  --passC:"$(pkg-config --cflags $kms_packages)" \
  --passL:"$(pkg-config --libs $kms_packages)" \
  -o:build/lame-standalone examples/standalone.nim

build/lame-standalone --drm /dev/dri/card0 \
  --vnc-socket "$XDG_RUNTIME_DIR/lame-desktop.rfb"
```

`--vnc-socket` enables the view-only mirror on a filesystem Unix socket. Use a
fresh absolute path in an existing directory owned by your user with mode
0700. The socket uses mode 0600. The compositor prints its path as
`RFB_SOCKET` and removes the socket on shutdown.

Connect a local Unix-socket-capable VNC client. For example, TigerVNC accepts
the socket path directly. [TigerVNC viewer manual](https://tigervnc.org/doc/vncviewer.html)

```sh
vncviewer -ViewOnly -Shared "$XDG_RUNTIME_DIR/lame-desktop.rfb"
```

The mirror reads completed DRM page flips at the physical output resolution,
including the cursor drawn into the CPU or GPU scanout. It skips mirror
readback when no viewers are connected. A first viewer may receive black
while waiting for a completed flip. The mirror displays black while the output
is off, disconnected, or unavailable for capture. The desktop returns after
a completed flip, and viewers that support desktop resizing follow mode changes.
The mirror requires a monotonic DRM presentation clock for capture.

Accepting a session lock disconnects existing viewers to stop queued updates
and clears the cached desktop. Viewers can reconnect to black while the lock
is pending or confirmed. The first completed unlocked flip restores the
desktop.

```sh
NIMONY=/path/to/nimony tools/check-kms-vnc.sh
```

The check uses mock DRM and local Raw and ZRLE viewers to verify completed
flips, live resize, output power and connector recovery, reconnects, and
blackout during pending and confirmed locks. It also checks a ZRLE PPM snapshot
through LibVNCClient.

## Headless VNC desktop

The optional Nimony executable runs a software Wayland desktop with a local RFB socket. The default is view-only. Viewer connections come and go independently of Wayland applications. The compositor keeps running and processing frame callbacks while detached. A fresh viewer receives the most recent composed frame when it requests a full update.

### Build and run

The headless host uses Nimony, xkbcommon for keyboard mapping, and zlib for DEFLATE. The viewer checks also require LibVNCClient and Python 3.

```sh
mkdir -p build/vnc
vnc_cflags="$(pkg-config --cflags xkbcommon zlib)"
vnc_libs="$(pkg-config --libs xkbcommon zlib)"
nimony c -d:release --path:src --nimcache:build/vnc/cache \
  ${vnc_cflags:+--passC:"$vnc_cflags"} --passL:"$vnc_libs" \
  -o:build/vnc/headless-vnc examples/vnc/headless.nim

runtime_dir="$(mktemp -d /tmp/lame-vnc.XXXXXX)"
build/vnc/headless-vnc --size 1280x720 "$runtime_dir"
```

In another terminal, use the same directory for `XDG_RUNTIME_DIR` and set `WAYLAND_DISPLAY=wayland-lame` when launching Wayland apps. The server prints the RFB socket path for a local Unix-socket-capable viewer. Run `build/vnc/headless-vnc --help` for the supported options. The runtime directory must be owned by the current user with mode 0700. RFB uses the directory's access permissions. Ctrl+C or SIGTERM shuts down the desktop and removes both sockets. The advisory Wayland lock file stays in the directory.

### Enable local viewer input

Pass `--control` to enable a virtual Wayland keyboard and pointer on the same private socket. The first viewer to send pointer input or a key press becomes the controller. Other viewers can keep watching. On disconnect the host releases the controller's keys and buttons. A viewer can then claim control by sending input. The adapter blocks viewer input while the LAME session is locked.

Keys use the host's xkbcommon rules and layout. The adapter maps symbols into Wayland keycodes and publishes the keyboard map before key events. The viewer sends modifier press and release events along with shifted keys. The adapter ignores symbols it cannot map in the active layout. [Wayland keyboard protocol](https://wayland.freedesktop.org/docs/html/apa.html)

```sh
NIMONY=/path/to/nimony tools/check-vnc.sh
```

The check uses an independent LibVNCClient viewer with RFB 3.8, requesting Raw and ZRLE. It verifies all RGB pixels of an 800 × 400 desktop, disconnects, changes a Wayland toplevel while detached, and verifies the fresh viewer's full update. The same viewer then receives a partial update and verifies the changed pixels and the retained background. The check also exercises the CLI and runtime directory permissions. The viewer connects its Unix socket directly because LibVNCClient 0.9.15 calculates an address length that omits the BSD `sun_len` byte. [LibVNCClient socket implementation](https://github.com/LibVNC/libvncserver/blob/LibVNCServer-0.9.15/src/libvncclient/sockets.c#L441-L469)

An independent FreeBSD check ran Foot against this headless host. Its original PTY stayed live across a viewer disconnect, a terminal color change, and an RFB reconnect. The reconnect verified 26,460 changed pixels. The Wayland seat and data-device manager are available to apps such as Foot.

The seat test verifies pointer motion, button and key order, exclusive control, disconnect releases, and input suppression with an active session lock. With Foot installed, run the real-application regression to type through two viewer sessions into one PTY.

```sh
python3 -B tests/vnc/foot_control.py build/vnc/headless-vnc
```

On the 800 × 400 fixture, a complete Raw refresh carries 1,280,000 pixel bytes. After the test app changes part of its 8 × 4 surface, the native server sends that surface's damage bounds in 128 pixel bytes.

### RFB implementation

LAME implements the RFB handshake, true-color pixel negotiation, Raw and ZRLE framebuffer updates, desktop resize announcements, and viewer input. Each ZRLE connection has its own persistent zlib stream. The encoder divides rectangles into 64 × 64 tiles and selects solid, packed-palette, or raw tile data before compression. [RFB protocol](https://www.rfc-editor.org/rfc/rfc6143#section-7.7.6)

The host listens on a private Unix socket and accepts up to eight connections. A kernel event queue wakes the compositor for viewer I/O. Each viewer keeps its own damage rectangles and requests. A pending update retains its frame while the compositor continues to publish newer frames. The server encodes and writes in bounded strips so a slow reader can catch up independently. A newly connected viewer can request a complete frame.

The second-output fixture samples a software output at submission and forwards it after a simulated page flip. It checks Wayland presentation feedback and verifies both frames in a single RFB viewer session.

## macOS viewers

Apple Screen Sharing documents standard VNC over TCP/IP. TigerVNC ships a native macOS viewer and documents Raw, ZRLE, and several authentication and encryption schemes. RealVNC Viewer is also available on macOS. Compatibility with LAME's eventual access settings needs testing on macOS. The prototype uses a local Unix socket while transport, authentication, and TLS decisions remain open. [Apple Screen Sharing](https://support.apple.com/guide/mac-help/mh11848/mac), [TigerVNC macOS package](https://sourceforge.net/projects/tigervnc/files/stable/1.16.0/), [TigerVNC viewer options](https://tigervnc.org/doc/vncviewer.html), [RealVNC Viewer on macOS](https://help.realvnc.com/hc/en-us/articles/360002253218-Starting-and-Stopping-RealVNC-Connect)
