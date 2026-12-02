# LAME design notes

LAME began as a Wayland server that could copy a client's shared-memory
buffer and present it in a macOS window. The Siwin/MetalX test still checks
that path. The same server now drives the headless, nested Wayland, and
DRM/KMS hosts. See the [README](README.md) for running them and the
[embedding guide](docs/embedding.md) for the public API.

## Protocol and transport

The [scanner](tools/waylandscan.nim) reads the vendored XML and emits the
Nim wire codecs checked into `src/lame/protocol/generated.nim`. Its XML
reader follows panno8M's MIT-licensed scanner. The generated code handles
Wayland messages directly in Nim. [Scanner source](https://github.com/panno8M/wayland-nim/blob/c58e58bd6fd6c646cf78f4bf586c655d9f7419d7/src/wayland/scanner.nim) ·
[License](protocols/wayland-nim-LICENSE)

Each client has its own object table and negotiated interface versions.
`transport.nim` queues bytes and passed file descriptors separately. It
dispatches a request once both its message and the descriptors in its
signature have arrived. Writes resume from the event loop with each
descriptor sent once. The tests cover split messages, descriptor lifetime,
and a slow client sharing the server with a responsive one.

The early client references included RetroUI's Unix socket transport,
Nayland's libwayland window example, and Windy's shared-memory buffer
lifetime. Weston's `simple-shm` provided an independent client, and its
drawing loop is the basis for the Nimony sample in this repo.
[RetroUI transport](https://github.com/foxoman/retroui/blob/f66c6d4f1484ba9bb8afef56088e10c29b4e0615/src/retroui/uirelays/drivers/wlwire.nim) ·
[Nayland example](https://github.com/nim-windowing/nayland/blob/842f75db057bea768d471e82bce2f6b79dda7aa4/examples/basic_window.nim) ·
[Windy buffers](https://github.com/treeform/windy/blob/ace4e077734e4228d2be4644b9d736473686ee90/src/windy/platforms/linux/wayland/sharedBuffer.nim) ·
[Weston client](https://github.com/wayland-mirror/weston/blob/14.0.2/clients/simple-shm.c)

## Buffer ownership

A Wayland client supplies an open descriptor, an offset, and a stride.
The backing file can already be unlinked, and buffers can outlive their
pool object. LAME keeps its own descriptor and uses `fstat` and `pread`
to validate and copy pixel rows into compositor-owned storage. A short
read fails the copy if the client truncates the file. The host can keep
a copied frame after the client reuses or destroys the buffer.

An early macOS probe also read the same unlinked file via `cligen/mfile`.
That mapping takes ownership of the descriptor, and a future mapped path
would need backing that cannot shrink during a read. Named shared-memory
queues define their own layouts. Wayland already defines the layout of its
pixel buffers. [FD-based mapping](https://github.com/c-blake/cligen/blob/bdce5ed5ae8b222321945648b30c39fbc2bed272/cligen/mfile.nim#L96)

Thetos is used for the external tiler's persistent window index. Its
ordinary heap nodes have process-local pointers. Its immutable roots
could help pass scene snapshots between threads if rendering moves off
the display loop. Wayland clients supply their own shared-memory buffers
independently of the index. [Thetos atomic references](https://github.com/elcritch/thetos/blob/de3353e8b40d0d4ffa8b384f94700fb03ac55c4d/src/thetos/atom.nim#L344)

## Host responsibilities

The library tracks surfaces, configure acknowledgments, seat focus, and
logical output layout. The host supplies input, schedules repaint, and
reports presentation. Nested LAME follows the parent compositor's frame
callbacks. Standalone uses DRM page flips and can import DMA-BUF textures
when its renderer supports them.

Private client connections let the host grant clipboard, text input,
session lock, and output capture access to specific helpers. Desktop
apps can use the Screenshot portal for PNGs or ScreenCast for a PipeWire
stream. The FigDraw helper renders the consent panel. The compositor
handles local input, approval, and captured pixels. See the
[portal guide](docs/portals.md) for setup.

The library and external tiler support multiple logical outputs. The
standalone host currently drives one scanout, and ScreenCast shares the
primary monitor. The input method still needs candidate popup placement.
