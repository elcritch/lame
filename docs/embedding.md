# Embed LAME

Import `lame` with Nim or Nimony. `newDisplayServer(socketPath)` listens at an
absolute path in an existing private directory. Call `display.step(timeoutMs)`
to serve clients and `display.close()` before releasing the host's resources.
The optional `onCommit` callback runs during `step` and receives the client
ID, surface ID, attach offset, and a packed CPU frame. A detach reports
`none`. The callback can keep the frame.

Set `experimentalXdgShell = true` to accept xdg-shell windows and call
`display.repaint(timeMs)` to deliver frame callbacks to clients. Use
`display.compose()` for an independent premultiplied ARGB snapshot. Set
`enableInput = true` to publish a virtual seat fed by `display.sendInput`.
`manageWindows = true` enables cascading, click-to-raise, and pointer-driven
moves and resizes. See the [headless](../examples/headless.nim) and
[nested](../examples/nested.nim) hosts for working event loops.

`sendInput` tries to deliver events immediately. A client with a full
socket resumes delivery through `step` when the socket becomes writable.
After a batch of pointer motions, a host ready to present can check
`display.pointerOverPopup()` and call `display.step(1)` to give a Wayland
popup a chance to commit its highlight. This runs the usual client
callbacks and limits the wait for activity to one millisecond.
After a surface commit takes the client's request processing time past
2 ms, LAME leaves the remaining requests for the next step. A single
commit and its callback always run to completion.

Install a GPU backend with `setRenderer` before accepting clients. Install
the cursor theme after the renderer. Replacing the backend releases any
cursor theme uploaded to it. Keep the renderer context alive until
`display.close()` returns so LAME can retire pending DMA-BUF copy fences
and release the display's textures.

## Outputs and scale

`newDisplayServer` and `setOutputMode` take framebuffer dimensions.
`outputScale` and `setOutputScale` take a scale in 120ths, so 180 means
1.5×. `outputGeometry()` reports pixel and logical dimensions. Send
pointer positions in logical coordinates and allocate render targets in
physical pixels.

Pass `enableOutput = false` if the host discovers outputs at runtime.
`addOutput` returns an ID that remains valid until `removeOutput`.
Use `configureOutput` to change the mode, scale, or position in the logical
layout. Each output has its own layer-shell work area. Clients can request
fullscreen on a particular output, and popups stay within their parent's
output. `compose`, `composeCursor`, `drawTextures`, `submitPresentation`,
and `finishPresentation` use the primary output by default and accept an
output ID for other displays.

For independently timed outputs, call `repaint(outputId, timeMs)` when
that output presents a frame. Only surfaces visible on it receive frame
callbacks. Use `hasPendingFrames(outputId)` to check for waiting clients.

## Wayland protocols

The host's options and renderer determine which globals clients see.
[Protocol XML and versions](../protocols/README.md)

| Protocol | LAME support |
| --- | --- |
| `wl_compositor` v6, `wl_subcompositor` v1, `wl_shm` v2, and `wl_output` v4 | Surfaces, subsurfaces, shared-memory buffers, and outputs. |
| xdg-shell v6 | Toplevels, nested popup grabs, repositioning after acknowledgment and commit, and reactive popup placement. |
| xdg-decoration v1, xdg-dialog v1, and xdg-foreign v2 | Client-side decorations, modal dialogs, and cross-client parenting. |
| wlr-layer-shell v5 | Panels, launchers, and wallpapers with anchors, reserved space, keyboard focus policy, and xdg popups. |
| xdg-activation v1 | Short-lived, one-use focus tokens authorized by recent seat input. |
| `wl_seat` v5, `wl_data_device_manager` v3, and primary selection v1 | Keyboard and pointer input, clipboard, drag and drop, and middle-click paste. |
| Keyboard shortcuts inhibition v1 | A focused window can receive Alt+Tab. Alt+Shift+Tab remains available to switch windows. |
| xdg-output v3 | Output names and logical geometry. |
| Viewporter, fractional scale, single-pixel buffer, and alpha modifier v1 | Cropping, scaling, solid buffers, and opacity. |
| Linux DMA-BUF | Available with a suitable renderer. Format feedback requires v5 support. |
| Relative pointer v1 and pointer gestures up to v3 | Standalone forwards libinput events. Nested LAME uses the host's supported protocols. |
| Pointer constraints v1 | Pointer lock and confinement on standalone. |
| Cursor shape v2 | Standalone loads Xcursor themes, with libXcursor or, built with `-d:lameNoXcursor`, its own reader. Nested LAME forwards named shapes to compatible hosts. Both accept client cursor surfaces. |
| Text input v3 | Nested LAME bridges text edits to the host. Standalone can use a trusted input method. |
| Presentation time v2 | Standalone reports completed DRM page flips when the presentation clock is available. |
| Idle notify v2 and idle inhibition v1 | Idle timers and input resumptions. Standalone honors visible surface inhibitors. Nested LAME forwards inhibitors to compatible hosts. |
| Session lock v1, data control v1, and output capture v1 | Each requires a private Wayland connection granted by the host. |

## Trusted clients and session lock

Give the helper one end of a Unix socket pair through `WAYLAND_SOCKET`.
LAME takes ownership of the other end when you call an attach method.
Use `attachClipboardManager(fd)` on an input-enabled display for access
to the clipboard and primary selection independently of focus.
`attachInputMethod(fd)` exposes text state, editing, keyboard grabs, and
candidate popups for the active text field. LAME places the popup using the
field's committed cursor rectangle, or its surface origin if the client
omits the rectangle. Session lock suspends these capabilities.

`attachSessionLocker(fd)` grants access to the lock protocol. The locker
authenticates the user. If it exits or disconnects, LAME stays locked and
the host can attach a replacement.

Record the `sessionLockFrame()` token for each output when submitting a locked
frame. Call `confirmSessionLock(outputId, frame)` after it reaches scanout.
LAME covers the desktop with black on accepting the lock. The locker receives
`locked` after the current token has reached every active output. The request
stays pending while there are no active outputs.

Adding, removing, or reconfiguring an output invalidates the pending token.
Use `invalidateSessionLockPresentation(outputId)` if scanout changes while
the output's mode and identity stay the same. Hosts that draw textures should
clear to opaque black before a locked draw and keep unlocked buffers off
scanout during resume and modesets. After confirmation, a configured lock
surface can replace black on its output.

## Window management

Call `display.managedWindows()` after stepping the display for mapped
toplevels, stable display-local IDs, parent IDs, titles, app IDs, logical
bounds, and size limits. Use `display.placeWindow(id, bounds)` to request
a position and size. Placement takes effect when the client acknowledges
the configure and commits its surface. Child popups follow their parents.
A newer placement supersedes an older pending one. When locked, the display
reports an empty inventory and declines placements.

For an external policy, import `lame/windowmanager` and call
`openWindowManager(path)`. The path must be absolute in a directory your
user owns with mode `0700`. LAME creates the socket with mode `0600` and
serves one manager at a time. Call `manager.step(display)` after each
`display.step()` with a short timeout and `manager.close()` on exit.

A policy connects with `connectWindowManager(path)`. Call `snapshotOutputs()`
for current state, `waitForOutputs(revision)` to wait for changes, and
`place(revision, id, bounds)` to request a placement. Pass zero for the first
wait. Changes can coalesce. `snapshot()` and `waitForChange()` return the
legacy snapshot with only the primary work area.

The CBOR codec in `lame/windowcbor` exposes `encodeWindowInventory` and
`decodeWindowInventory`. `lame/windowindex` provides a persistent Thetos
map keyed by window ID. The [example tiler](../examples/tiler.nim) walks that
map in ID order and takes the three oldest mapped windows without parents per
output. It assigns windows by largest overlap, preferring the first output
on ties, with the primary output listed first.

### Private window manager protocol v1

Send one request at a time over a Unix stream socket. Each frame has a
32-bit unsigned big-endian payload length and one definite-length CBOR
array. Requests are limited to 128 bytes and replies to 4 MiB. Malformed
frames and unsupported versions close the connection.

| Direction | CBOR array | Meaning |
| --- | --- | --- |
| Manager to host | `[1, 0]` | Request the primary work area and window inventory. |
| Manager to host | `[1, 2, revision]` | Wait for a change to that snapshot. The reply uses opcode 0. |
| Host to manager | `[1, 0, revision, locked, workArea, windows]` | Snapshot with the primary work area. |
| Manager to host | `[1, 3]` | Request a snapshot with all active outputs. |
| Manager to host | `[1, 4, revision]` | Wait for a change to the window or output inventory. The reply uses opcode 3. |
| Host to manager | `[1, 3, revision, locked, outputs, windows]` | Each output is `[id, bounds, workArea]`, primary first. |
| Manager to host | `[1, 1, revision, windowId, [x, y, width, height]]` | Request a placement against the last revision returned on this connection. |
| Host to manager | `[1, 1, status]` | `0` accepted, `1` stale revision, `2` unavailable window or geometry, `3` locked. |

Each rectangle is `[x, y, width, height]` in global logical coordinates.
`windows` is an array of canonical CBOR maps. Each map has unsigned `id`
and `parentId`, text `title` and `appId`, a `bounds` map with integer
`x`, `y`, `width`, and `height`, and integer limits in `minWidth`,
`minHeight`, `maxWidth`, and `maxHeight`. Zero means no parent or an
unset limit, respectively.

Waits on the current revision complete when the selected snapshot changes.
Both snapshots track window metadata, mapping, committed bounds, the primary
work area, and lock state. The all-output snapshot also tracks output
additions, removals, logical bounds, and work areas. Passing zero, using an
unissued or stale revision, or switching snapshot types returns current
state immediately. While locked, both inventories are empty and the primary
work area is zero.

### River window managers

LAME also serves River's protocol for external window managers:
`river_window_manager_v1` (version 4) and `river_xkb_bindings_v1`
(version 1), from [River 0.5.2](../protocols/README.md#upstream-versions).
Programs written for River, such as nimdow-wl, can then manage LAME's windows.
Only a trusted client sees these globals. Create a connected Unix stream pair,
call `display.attachWindowManager(fd)` with one end, and start the manager
with the other end as `WAYLAND_SOCKET`. Clients accepted by the listener never
see them. The first manager to bind manages the windows; later ones receive
`unavailable`.

While a River manager is bound, it decides window size, position, stacking,
visibility, focus and borders. LAME's own placement, focus on click and
window switching step aside, and `placeWindow` declines. LAME holds a new
window's first configure until the manager proposes dimensions, and shows
the window only after a render sequence has placed it. A configure that the
client has not acknowledged within 200 ms no longer holds up rendering. When
the manager disconnects, LAME configures waiting windows itself and resumes
its own policy. The next manager to bind is told about every open window.
`display.windowManagerExitRequested()` reports `exit_session`.

Key bindings match a key's XKB keysym and the active modifiers. A host
that wants them fills `keysym` and `baseKeysym` in each `keyboardKey`
`InputEvent`: the keysym for the state before the key, and the keysym of its
first shift level. A binding matches either one, so Super+Shift+1 matches a
binding for `exclam` or for `1`. The KMS host in `examples/kms` provides both.
Pointer bindings, pointer operations and shell surfaces (for bars) are
supported.

wlr-layer-shell clients keep working under a River manager, which does not
see them. A layer surface on the top or overlay layer that asks for the
keyboard (exclusive or on demand) takes it when it maps or is clicked, as a
Start menu or a picker expects. When it unmaps, or a window is clicked, the
keyboard goes back to the window the manager focused. The manager repeating
`focus_window` for the same window does not take it away.

Not yet supported: `river_layer_shell_v1`, `river_input_management_v1` and
`river_xkb_config_v1`; decoration surfaces, which are accepted but not
drawn; clip boxes; `pointer_warp`; and `set_xcursor_theme`.


## Output capture

`attachOutputCapturePeer(fd)` grants `ext-image-capture-source-v1` and
`ext-image-copy-capture-v1` on a private connection. The peer selects an
output and supplies a framebuffer-sized ARGB8888 or XRGB8888 SHM buffer.
It can ask for cursor pixels. A finished capture reports full-frame damage.

1. Call `setOutputCaptureAvailable(true)` when the host can report completed
   presentations with a monotonic timestamp.
2. Take a `prepareOutputCapture()` token when submitting a frame. Check
   `token.captures()` and `token.captures(true)` to decide which pixel
   variants to keep. A software presenter can use `compose()` or
   `compose(includeCursor = true)`.
3. After the frame reaches the output, pass its token, pixels, and timestamp
   to `finishOutputCapture`. Discard the token if presentation is dropped.

Call `setOutputCaptureAvailable(false)` when an output is lost or turned off.
When serving multiple outputs, pass the output ID to the availability and
preparation calls. Mode changes and output loss revoke that output's capture
sessions. A session lock revokes them across all outputs.

### Desktop portals in a host

Import the [Screenshot](../examples/portal/screenshotportal.nim) or
[ScreenCast](../examples/portal/screencastportal.nim) controller and call its
`start` after opening the display. Dispatch with `portal.step` on the display
thread, outside `display.step`. If both are enabled, share the Screenshot
selector, D-Bus connection, and main context with ScreenCast. Close ScreenCast
before closing Screenshot. Enable output capture with
`display.setOutputCaptureAvailable(true)` when the presenter can supply
completed frames.

Start Screenshot with `interactive = true` to offer region and window
selection. Forward local input to `selector.observe` after `display.sendInput`.
Redraw the selector when its `revision` changes. Use `selector.paint` for
a CPU presenter or `selector.draw` for a GPU presenter. Call
`selector.markPresented` with the prompt token only after the overlay
reaches the display.

For native screenshots, record `portal.screenCaptureRequest()` with the
submitted frame and return it as `completedScreen` in the next `step` that
reports that frame's presentation. ScreenCast uses `captureRequest()` and
`completedFrame`. Both consume the matching `withoutCursor` pixels. Skip
readback while a selector is active. On output loss or replacement, set
capture availability to false on the display, pass `available = false` to
the portal, and discard affected submissions. The
[standalone host](../examples/standalone.nim) shows the whole frame path.
