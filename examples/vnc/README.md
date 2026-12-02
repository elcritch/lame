# Headless VNC desktop

The optional Nimony executable runs a software Wayland desktop with a local, view-only RFB socket. Viewer connections come and go independently of Wayland applications. The compositor keeps running and processing frame callbacks while detached. A fresh viewer receives the most recent composed frame when it requests a full update.

## Build and run

The prototype was verified on FreeBSD amd64 with Nimony 0.6.4, Neat VNC 1.0.4, and AML 1.0.0. The optional VNC check also uses LibVNCClient 0.9.15 and Python 3.

```sh
mkdir -p build/vnc
vnc_cflags="$(pkg-config --cflags neatvnc aml1 pixman-1)"
vnc_libs="$(pkg-config --libs neatvnc aml1 pixman-1)"
nimony c -d:release --path:src --nimcache:build/vnc/cache \
  --passC:"$vnc_cflags" --passL:"$vnc_libs" \
  -o:build/vnc/headless-vnc examples/vnc/headless.nim

runtime_dir="$(mktemp -d /tmp/lame-vnc.XXXXXX)"
build/vnc/headless-vnc --size 1280x720 "$runtime_dir"
```

In another terminal, use the same directory for `XDG_RUNTIME_DIR` and set `WAYLAND_DISPLAY=wayland-lame` when launching Wayland apps. The server prints the RFB socket path for a local Unix-socket-capable viewer. Run `build/vnc/headless-vnc --help` for the supported options. The runtime directory must be owned by the current user with mode 0700. RFB uses the directory's access permissions and the runtime is view-only. Ctrl+C or SIGTERM shuts down the desktop and removes both sockets. The advisory Wayland lock file stays in the directory.

```sh
NIMONY=/path/to/nimony tools/check-vnc.sh
```

The check uses an independent LibVNCClient viewer with RFB 3.8, requesting Raw and ZRLE. It verifies all RGB pixels of an 800 × 400 desktop, disconnects, changes a Wayland toplevel while detached, and verifies the fresh viewer's full update. The same viewer then receives a partial update and verifies the changed pixels and the retained background. The check also exercises the CLI and runtime directory permissions. The viewer connects its Unix socket directly because LibVNCClient 0.9.15 calculates an address length that omits the BSD `sun_len` byte. [LibVNCClient socket implementation](https://github.com/LibVNC/libvncserver/blob/LibVNCServer-0.9.15/src/libvncclient/sockets.c#L441-L469)

An independent FreeBSD check ran Foot against this headless host. Its original PTY stayed live across a viewer disconnect, a terminal color change, and an RFB reconnect. The reconnect verified 26,460 changed pixels. The Wayland seat and data-device manager are available to apps such as Foot.

On the 800 × 400 fixture, a Raw full refresh carried 1,280,000 pixel bytes. The next update, for a 4 × 4 change inside an 8 × 4 toplevel, carried 4,096 pixel bytes. Neat VNC 1.0.4 encodes the affected 32 × 32 tile. With full-frame damage supplied to the same library and scene, this first incremental update after reconnect carried 1,280,000 pixel bytes. [Neat VNC damage refinery](https://github.com/any1/neatvnc/blob/v1.0.4/src/damage-refinery.c)

## Design and second output

- The headless loop runs Wayland and AML on one thread. It bounds the Wayland poll by the 60 Hz frame clock, dispatches pending AML events after each step, and composes when the visible scene revision changes. The test also exercises AML's pollable loop descriptor, which a combined compositor and presentation loop could monitor. Neat VNC's event handlers use AML's process-wide default and encode through its workers. [AML interface](https://github.com/any1/aml/blob/v1.0.0/include/aml.h), [Neat VNC server implementation](https://github.com/any1/neatvnc/blob/v1.0.4/src/server.c)
- The adapter copies the packed LAME frame into Neat VNC's XRGB8888 allocation. Each feed transfers a retained reference to the library while the compositor releases its reference immediately. The current frame and any encoder references therefore outlive the LAME snapshot. The headless host supplies LAME's damage bounds in framebuffer pixels. The adapter uses full damage for the first frame and on size changes. Neat VNC expands a fresh viewer's non-incremental request to a full refresh. Composition and the copy still cover the whole framebuffer, about 32 MiB per 3840 × 2160 update. [Neat VNC frame implementation](https://github.com/any1/neatvnc/blob/v1.0.4/src/frame.c), [Neat VNC display implementation](https://github.com/any1/neatvnc/blob/v1.0.4/src/display.c), [Neat VNC update requests](https://github.com/any1/neatvnc/blob/v1.0.4/src/server.c#L1172-L1200)
- The mirror fixture attaches a background surface to a second software output, samples that output on submission, and publishes after a simulated flip. It checks Wayland presentation feedback and both full and changed frames in a single RFB viewer session. For an actual KMS mirror, the presenter needs to retain or read back the pixels tied to the completed flip. Hardware cursor content, GPU readback, output loss, mode changes, and session lock handling still need a native implementation and validation.
- The direct Nimony bindings need Neat VNC, AML, and Pixman at runtime. The FreeBSD Neat VNC package brings additional encoding and crypto libraries. Direct bindings keep LAME's compositor and frame management in Nimony. A C bridge would help if later code needs C macros, callbacks, or ABI-sensitive structures, and would retain the same runtime dependencies. A pure Nimony RFB implementation gives control over dependencies and event integration, and takes ownership of protocol negotiation, encoding, backpressure, authentication, and interoperability. [Neat VNC API](https://github.com/any1/neatvnc/blob/v1.0.4/include/neatvnc.h)

## macOS viewers

Apple Screen Sharing documents standard VNC over TCP/IP. TigerVNC ships a native macOS viewer and documents Raw, ZRLE, and several authentication and encryption schemes. RealVNC Viewer is also available on macOS. Compatibility with LAME's eventual access settings needs testing on macOS. The prototype uses a local Unix socket while transport, authentication, TLS, and remote input decisions remain open. [Apple Screen Sharing](https://support.apple.com/guide/mac-help/mh11848/mac), [TigerVNC macOS package](https://sourceforge.net/projects/tigervnc/files/stable/1.16.0/), [TigerVNC viewer options](https://tigervnc.org/doc/vncviewer.html), [RealVNC Viewer on macOS](https://help.realvnc.com/hc/en-us/articles/360002253218-Starting-and-Stopping-RealVNC-Connect)
