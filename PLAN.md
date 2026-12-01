# A Wayland server in pure Nim

Build a reusable Wayland server with a CPU framebuffer that we can inspect in tests and display in a native macOS window. The first end-to-end path works locally. A test client passes a shared-memory file over a Unix socket, commits a roleless surface, and the native test displays the copied pixels through Siwin and MetalX. The headless executable also supports independent processes.

Nim owns the wire codec, dispatch, objects, shell state, and composition. The protocol library uses `std/posix` for Unix IPC. Weston's `weston-simple-shm` provides an independent client check. Its upstream client source ran against Lame on FreeBSD amd64. The Nimony port in `examples/simple_shm.nim` also ran against Sway 1.12 on FreeBSD, including a live resize. The sample binds version 1 of `wl_compositor`, `wl_shm`, and `xdg_wm_base` and exercises descriptor passing, configure, buffer reuse, and frame pacing. [Weston client source](https://github.com/wayland-mirror/weston/blob/14.0.2/clients/simple-shm.c)

## Project and dependencies

- The package is `lame.nimble`. Its public entry point is `src/lame.nim`, its library lives under `src/lame/`, and its local display test is `tests/macos/tpresent.nim`.
- Run `atlas install` from the root. Siwin creates the macOS window and its Metal layer. MetalX submits the draw command. The protocol library imports the standard library. Atlas manages `deps/` and its section of `nim.cfg`. Use `atlas use <package-or-url>` for new packages. When refreshing `atlas.lock` with `atlas pin` on Atlas 0.17, remove optional entries whose directory is empty and whose commit is `-`. Replay the lock in a clean checkout with `atlas rep atlas.lock`. [Atlas commands](https://nim-lang.org/docs/atlas.html)
- Check two protocol descriptions into `protocols/` with their upstream notices and revisions. Suggested starting revisions are Wayland 1.24.0 for the core and wayland-protocols 1.45 for stable xdg-shell. These are build inputs. Ordinary builds can use checked-in generated Nim and run offline. [Core XML](https://github.com/wayland-mirror/wayland/blob/1.24.0/protocol/wayland.xml) · [xdg-shell XML](https://github.com/wayland-mirror/wayland-protocols/blob/1.45/stable/xdg-shell/xdg-shell.xml)

## Reusable pieces from Nim Wayland projects

| Project | Where it fits |
| --- | --- |
| **panno8M/wayland-nim** | Start the generator with its MIT-licensed XML reader. It already models request/event order, `since`, `allow-null`, destructors, and typed and untyped IDs. The parser is private to the scanner executable, so adapt that portion with attribution and supply a Nim wire emitter. The upstream emitter targets the libwayland ABI. [Scanner source](https://github.com/panno8M/wayland-nim/blob/c58e58bd6fd6c646cf78f4bf586c655d9f7419d7/src/wayland/scanner.nim) |
| **RetroUI** | Its small `wlwire.nim` is the closest transport match. It packs native-endian words, queues bytes and descriptors separately, and uses `sendmsg` and `recvmsg`. Adapt the packing and ancillary-data handling. Its client waits inside `flush`. Our server should resume each writer from the poll loop and wait for the descriptor count in the request signature before dispatch. [Wire module](https://github.com/foxoman/retroui/blob/f66c6d4f1484ba9bb8afef56088e10c29b4e0615/src/retroui/uirelays/drivers/wlwire.nim) |
| **ehmry/wayland-nim** | Listed as `wayland_native` in the package index. Its native generator emits client requests and event dispatch, including the extra arguments for registry binding. Use its emitted signatures to cross-check the server decoder. The runtime uses `sys` and `cps`. Its sample requests RGB565 and binds its compiled interface versions, so a v1 test derived from it needs format and version negotiation. [Upstream source](https://git.sr.ht/~ehmry/wayland-nim) · [Package index](https://github.com/nim-lang/packages/blob/master/packages.json) |
| **Nayland** | Use `examples/basic_window.nim` as the first Nim interoperability client. It uses libwayland-client, acknowledges the initial configure, then commits a 320 × 240 ARGB8888 buffer filled with `0xff243447`. That gives the renderer an exact pixel to check. Resolve it in the Linux test-client project with `atlas use gh:nim-windowing/nayland`. [Window example](https://github.com/nim-windowing/nayland/blob/842f75db057bea768d471e82bce2f6b79dda7aa4/examples/basic_window.nim) |
| **Windy** | Its Wayland `SharedBuffer.create` creates a file-backed buffer and immediately destroys the protocol pool. Reproduce that sequence in the buffer-lifetime test. [SharedBuffer implementation](https://github.com/treeform/windy/blob/ace4e077734e4228d2be4644b9d736473686ee90/src/windy/platforms/linux/wayland/sharedBuffer.nim) |
| **omentic/nim-wayland and niwm-wayland** | The indexed `wayland` package calls `libwayland-server.so`. It is a reference for resource and event-loop APIs. The niwm compositor uses wlroots and has concrete keyboard-focus and cursor handlers to consult when adding input. [Server bindings](https://github.com/omentic/nim-wayland/blob/2d6b79cacb0d02ed7858d4dbfe5ebddc590a5050/src/wayland/server_core.nim) · [Compositor handlers](https://github.com/bongdo/niwm-wayland/blob/fbf1462f689b4a3a913b23a6c0db474f37520973/src/niwm.nim#L193) |

## Shared-memory library choices

The client supplies an open descriptor to `wl_shm.create_pool`. It may have already unlinked the file. The client also grows the file before requesting a pool resize. The server owns its received descriptor and its view of the bytes. [Wayland pool specification](https://wayland.freedesktop.org/docs/html/apa.html)

| Library | Decision |
| --- | --- |
| **`std/posix`** | Use `fstat` and `pread` on the received FD to read pixel rows. This handles unlinked regular files on macOS and ordinary shared-memory files and memfds on Linux. Keep format, stride, bounds, and pool lifetime in the Wayland implementation. [Nim POSIX API](https://nim-lang.org/docs/posix.html) |
| **`cligen/mfile`** | A genuine FD-based mapping option. `mopen(fd, prot = PROT_READ)` accepts an existing descriptor, and closing the mapping closes that FD. Use a duplicate if the pool retains its own FD. Its `resize` changes the backing file length. For a future mapped path, remap the size the client established and restrict direct reads to backing protected against shrinking, such as a size-checked Linux memfd with `F_SEAL_SHRINK`. [Mapping and ownership](https://github.com/c-blake/cligen/blob/bdce5ed5ae8b222321945648b30c39fbc2bed272/cligen/mfile.nim#L96) · [Linux file seals](https://man7.org/linux/man-pages/man2/memfd_create.2.html) |
| **`std/memfiles` and Surfer** | Useful on the producing side. In Nim 2.2.12, `memfiles.open` takes a pathname. Surfer's Linux allocator creates a memfd, sizes it, and maps it for writing. These are two ways for fixtures or a nested backend to supply pixels. [Nim memfiles](https://github.com/nim-lang/Nim/blob/v2.2.12/lib/pure/memfiles.nim#L233) · [Surfer allocator](https://github.com/nim-windowing/surfer/blob/b2101707cb03fc4ced60f10848f56eea44111014/src/surfer/backend/wayland/allocator.nim) |
| **sharedmempool and nim-shm-queue** | `sharedmempool` manages fixed-size slots over caller-supplied pointers. `nim-shm-queue` opens a named segment and expects its own queue header. Their APIs serve allocation and message queues, while Wayland supplies raw pixels, an offset, and a stride. [Slot allocator](https://github.com/mikra01/sharedmempool/blob/3529122d5b4787c00bde37e93031284ba93845d2/sharedmempool.nim#L281) · [Queue segment](https://github.com/metacraft-labs/nim-shm-queue/blob/8dff4ad246ff4b15ef63ddf7d65938af3115f844/src/shm_queue/segment.nim) |

**Verified on macOS with Nim 2.2.12.** Both panno8M's and ehmry's scanners compiled and processed the two proposed XML revisions. The panno8M output gave `usun` for `wl_registry.bind` and `nhi` for `wl_shm.create_pool`. Atlas resolved Nayland 0.3.3 and cligen 1.11.0 in disposable projects. A socket-pair probe transferred an unlinked file, closed the sender's FD, and recovered the same pixels with both `pread` and `mopen`. Closing the mapping released the receiver's FD. Nayland and Weston on Linux remain interoperability checks.

### Where Thetos fits

The sibling Thetos library allocates reference-counted nodes on the Nim heap and links them with process-local pointers. Its `Box[T]` can hold an immutable scene or server-owned pixel snapshot. If rendering moves to a separate thread, the protocol thread can publish that box with `AtomRef.store` and the renderer can call `refresh` once per frame. A single-threaded renderer can just own the committed state directly. [Thetos allocator](https://github.com/elcritch/thetos/blob/de3353e8b40d0d4ffa8b384f94700fb03ac55c4d/src/thetos/private/core.nim#L24) · [AtomRef refresh](https://github.com/elcritch/thetos/blob/de3353e8b40d0d4ffa8b384f94700fb03ac55c4d/src/thetos/atom.nim#L344)

For cooperation between processes we control, Thetos can export a `TrieVec[uint32]` into a versioned, read-only snapshot carried by an FD. Readers can map the file at any address when the format records lengths and offsets. A later format for live updates can publish new roots over immutable nodes and retain old roots while readers use them. Both APIs belong in Thetos. Ordinary Wayland clients continue to supply their own `wl_shm` pixel layout, offset, and stride.

## Implementation order

The generated bindings, Unix stream transport, registry and virtual output, and shared-memory attachment path are implemented. The current surface observer receives committed attachments. The opt-in xdg-shell prototype maps toplevels and non-grabbing popups, composes their copied buffers, and delivers committed frame callbacks on repaint. The Nimony AppKit demo presents the result. Input and opaque-region state remain future milestones.

### 1. Generate Nim bindings and test the wire format

Adapt the panno8M schema reader in `tools/waylandscan.nim` and generate typed request decoders, event encoders, and interface tables. Preserve XML declaration order for opcodes within each direction, argument types and nullability, destructor flags, and `since` versions. Handle the untyped `new_id` in `wl_registry.bind`, which carries an interface name and version before the ID.

Keep the byte codec in `wire.nim`. Messages have an eight-byte, native-endian header and four-byte alignment. An `fd` argument consumes a descriptor from an ordered queue and takes zero payload bytes. **Pass when** regeneration is byte-identical and tests match independently specified wire bytes for `wl_display.sync`, `wl_registry.bind`, and `wl_shm.create_pool`. [Wire format](https://wayland.freedesktop.org/docs/book/Protocol.html#wire-format)

### 2. Deliver bytes and descriptors across a Unix socket

Let `transport.nim` own a nonblocking Unix stream socket and queues per client. Start with a single `poll` loop. Have the headless example listen on `$XDG_RUNTIME_DIR/wayland-nim-test`. Acquire the display-name lock before binding or cleaning up its socket. Use `recvmsg` and `sendmsg` to transfer `SCM_RIGHTS` descriptors. Dispatch in stream order once both a full message and its expected descriptors are available. On a short successful send, retry the remaining bytes with each transferred descriptor sent only once.

Bound queued bytes and descriptors per client, set close-on-exec, and close owned handles on every disconnect. **Pass when** a `socketpair` test handles split headers, coalesced messages, and descriptors arriving in a different read from their message. A slow reader must still allow a second client to complete a round trip. [Wayland transport](https://wayland.freedesktop.org/docs/book/Protocol.html#wire-format) · [Nim POSIX API](https://nim-lang.org/docs/posix.html)

### 3. Make a stock client discover the server

In `server.nim`, give every connection its own object table, starting at `wl_display` ID 1. Advertise the versions the server implements and track each object's negotiated version. Implement `get_registry`, global binding, `sync`, one-shot `wl_callback.done`, and `wl_display.delete_id` for retired client-created IDs. Validate object references, ID allocation, opcodes, and versions before dispatch. Test that a bad bind produces `wl_display.error` for that client while a second client continues normally.

Advertise one virtual `wl_output` v1 with geometry and a current mode. **Pass locally when** a Nim test client lists that output and completes a round trip, two clients can use the same numeric IDs independently, and disconnecting returns resource counts to baseline. On Linux, run the same discovery check with `WAYLAND_DISPLAY=wayland-nim-test wayland-info`. [Core protocol](https://wayland.freedesktop.org/docs/html/apa.html) · [wayland-info manual](https://man.archlinux.org/man/wayland-info.1.en)

### 4. Commit a shared-memory surface

Implement `wl_compositor` v1, `wl_surface`, and `wl_region` in `surface.nim`. Stage attachments, damage, regions, and frame requests until `wl_surface.commit` applies them together. In `shm.nim`, implement `wl_shm` v1, pool growth, and buffers in XRGB8888 and premultiplied ARGB8888. Send both `wl_shm.format` events on bind. Keep the pool backing alive while a buffer uses it, even after the client destroys the pool object.

For the local macOS fixture, pass an unlinked regular file. On Linux, also accept ordinary shared-memory files and memfds. Copy the pixels at commit with `pread`. Validate format, dimensions, stride, offset, pool size, and backing-file length with checked arithmetic. Handle early EOF as a client error. Send `wl_buffer.release` after the last use of the client's storage. **Pass when** a client can create a buffer, destroy its pool, and still commit a known pixel pattern. Editing the released buffer must leave the saved frame intact until the next commit. [Buffer and pool semantics](https://wayland.freedesktop.org/docs/html/apa.html) · [Upstream SHM access notes](https://wayland.freedesktop.org/docs/html/apc.html)

### 5. Map a window and sustain redraws

In `xdgshell.nim`, implement the initial toplevel exchange in order. The client assigns the role and commits an empty surface. The server sends `xdg_toplevel.configure` followed by `xdg_surface.configure(serial)`. The client sends `xdg_surface.ack_configure(serial)`, attaches its buffer, and commits. Track outstanding configure serials per surface and repeat the initial handshake after unmapping. Cover positioners, popups, role lifetimes, and the remaining v1 requests before declaring xdg-shell v1 support. [Stable xdg-shell protocol](https://github.com/wayland-mirror/wayland-protocols/blob/1.45/stable/xdg-shell/xdg-shell.xml)

Clip and blend mapped surfaces into one CPU framebuffer. Drive repaint from a monotonic clock, with a manual tick in tests. Complete committed frame callbacks on repaint so clients can schedule their next frame. The Nimony tests check exact blended pixels, and the AppKit demo presents the committed framebuffer. On FreeBSD, `wayland-info` listed the globals, and Weston reused a buffer across nine verified frames with changing pixels. On Linux, check Nayland's solid color and run `WAYLAND_DISPLAY=wayland-nim-test weston-simple-shm` for at least three repaints with changing pixels and buffer reuse. [Weston redraw loop](https://github.com/wayland-mirror/weston/blob/14.0.2/clients/simple-shm.c#L446-L483)

## Development and next backends

Run `nim test` for protocol and socket fixtures, `nim testAll` for memory-manager coverage, and `nim testLocal` to compare the Metal drawable with a Wayland client's committed pixels. Use `--xdg-shell` for the headless prototype or `examples/window.nim` for the Nimony AppKit demo. Next, run independent Linux clients and use their protocol traces to prioritize the remaining xdg-shell requests.

The nested example presents Lame's framebuffer as a shared-memory surface to an existing Wayland compositor. It reuses the Nimony simple-shm window code and forwards host pointer and keyboard events through `wl_seat`. The test under Sway on FreeBSD checked keymap descriptor transfer, focus, button and key events, scrolling, and pointer coordinates through a host-window resize.

Nested window management now cascades toplevels, raises windows on click, and tracks activation and multiple outstanding xdg-shell configures during interactive resize. Alacritty and simple-shm run together under Sway on FreeBSD. The interoperability test verifies stacking, keyboard focus, typed PTY input, and scrolling.

The standalone example reuses the same server and window manager on Linux and FreeBSD. It uses libseat to open devices, DRM/KMS to present frames and pace callbacks, and libinput with xkbcommon to feed pointer and keyboard events from evdev.

On FreeBSD, the Radeon 780M drove `DP-3` through the physical amdgpu device. Tests sampled changing scanout pixels at 4K and 1080p, delivered keyboard and pointer reports from the physical evdev nodes, and kept a client rendering across a seatd VT switch. A normal exit restored the saved CRTC state.

The standalone backend now updates the live output mode and recovers scanout after connector loss. On the same FreeBSD GPU, Alacritty retained its PTY and Wayland surface across 1080p and 4K, output off/on, a simulated connector disconnect, and a VT switch. `simple-shm` continued its frame callbacks after each recovery.
