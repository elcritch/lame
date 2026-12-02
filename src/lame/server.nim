## A single-threaded Wayland display. Call `step` from the host's event loop.

when defined(nimony):
  {.feature: "lenientnils".}

import std/[monotimes, options, oserrors, times]
when defined(nimony):
  import ./private/posixcompat as systemPosix
else:
  import std/posix as systemPosix
when not defined(nimony):
  import ./private/errors
include ./private/errorpragmas
import ./private/oscompat
import
  ./private/[client, displaysocket, presentation, rendering, scene, seat, seatrouter]
import ./[input, shm, transport]
from ./wire import WireFixed
import ./private/textinput

export
  SurfaceCommit, CommitHandler, PresentationSample, CursorImage, CursorTheme,
  CursorOverlay, CursorShapeCount
export input
export TextInputUpdate, TextInputBatch

type
  DisplayServer* = ref object
    endpoint: DisplaySocket
    scene: Scene
    seat: Seat
    toplevels: ToplevelRegistry
    clients: seq[Client]
    nextClient: uint64
    onCommit: CommitHandler
    stepping, experimentalXdgShell, presentationInFlight: bool
    hostTextInputAvailable: bool
    idleResetOnUnlock: bool
    retryAcceptAt: MonoTime

  OutputCaptureRequest* = object
    ## Pending copies to associate with one frame submitted to the output.
    source: Scene
    epoch, sequence: uint64
    cursors: set[bool]

const
  MaxListeningClients = 64
  MaxAttachedClients = MaxListeningClients + 4
    # Reserve slots for locker, clipboard manager, capture peer and input method.

proc newDisplayServer*(
    socketPath: string,
    width: Positive = 640,
    height: Positive = 480,
    onCommit: CommitHandler = nil,
    experimentalXdgShell = false,
    enableInput = false,
    manageWindows = false,
): DisplayServer {.lameRaises.} =
  ## Listens at an absolute socket path in an existing private runtime directory.
  ## `onCommit` runs inside `step` and observes copied attachments, including
  ## those on roleless surfaces. The callback may retain the frame.
  ## `experimentalXdgShell` enables the initial toplevel handshake. The host
  ## calls `repaint` when mapped surfaces can draw their next frame.
  ## `enableInput` publishes a seat fed by `sendInput`. Use it with xdg-shell
  ## so applications can map surfaces that receive focus.
  ## `manageWindows` cascades new toplevels and enables click-to-raise and
  ## pointer-driven move and resize when a seat is available.
  if int64(width) > high(int32) or int64(height) > high(int32):
    failWire("output dimensions exceed the Wayland integer range")
  let server = DisplayServer(
    endpoint: openDisplaySocket(socketPath),
    scene:
      Scene(width: int32(width), height: int32(height), manageWindows: manageWindows),
    toplevels: ToplevelRegistry(),
    onCommit: onCommit,
    experimentalXdgShell: experimentalXdgShell,
  )
  if enableInput:
    server.seat = Seat(modifiers: InputEvent(kind: keyboardModifiers))
  server

proc clientCount*(server: DisplayServer): int =
  ## The number of connected clients.
  server.clients.len

func idleInhibited*(server: DisplayServer): bool =
  ## Whether a visible client surface is requesting that the output remain usable.
  server.scene.idleInhibited()

proc setIdleInhibitAvailable*(server: DisplayServer, available: bool) {.lameRaises.} =
  ## Publishes idle inhibition when the host can honor `idleInhibited`.
  ## Toggling availability preserves inhibitors associated with live surfaces.
  if server.endpoint.fd < 0 or server.stepping:
    failWire("change idle inhibition availability on an open display outside step")
  if server.scene.enableIdleInhibit != available:
    server.scene.enableIdleInhibit = available
    for i in 0 ..< server.clients.len:
      server.clients[i].idleInhibitAvailabilityChanged()

proc updateTextInputAvailability(server: DisplayServer) =
  let available = server.hostTextInputAvailable or server.seat.inputMethodClient != 0
  if server.scene.textInputEnabled != available:
    server.scene.textInputEnabled = available
    for i in 0 ..< server.clients.len:
      server.clients[i].textInputAvailabilityChanged()

proc setTextInputAvailable*(server: DisplayServer, available: bool) {.lameRaises.} =
  ## Publishes text-input v3 while an upstream text-input bridge is available.
  if server.endpoint.fd < 0 or server.seat == nil or server.stepping:
    failWire("change text-input availability on an open input display outside step")
  server.hostTextInputAvailable = available
  server.updateTextInputAvailability()

func textInputUpdate*(server: DisplayServer): TextInputUpdate =
  ## Reports the active field and its cursor rectangle in output coordinates.
  let input = server.seat.activeTextInput(server.scene)
  if input == nil:
    return TextInputUpdate()
  let layer = server.seat.keyboardFocus
  result = input.update
  if result.fields.rectangle.isSome:
    var rectangle = result.fields.rectangle.get()
    let x = int64(rectangle.x) + layer.originX
    let y = int64(rectangle.y) + layer.originY
    rectangle.x = int32(clamp(x, int64(low(int32)), int64(high(int32))))
    rectangle.y = int32(clamp(y, int64(low(int32)), int64(high(int32))))
    result.fields.rectangle = some(rectangle)

proc deliverTextInput(server: DisplayServer, batch: TextInputBatch) =
  let input = server.seat.activeTextInput(server.scene)
  if input != nil and batch.generation == input.update.generation:
    for i in 0 ..< server.clients.len:
      if server.clients[i].connected(input.clientId):
        server.clients[i].deliverTextInput(batch)
        break

proc sendTextInput*(server: DisplayServer, batch: TextInputBatch) {.lameRaises.} =
  ## Delivers one upstream edit transaction to the active downstream field.
  if server.endpoint.fd < 0 or server.seat == nil or server.stepping:
    failWire("deliver text input on an open input display outside step")
  server.deliverTextInput(batch)

proc updateInputMethod(server: DisplayServer) =
  let seat = server.seat
  let input = seat.activeTextInput(server.scene)
  if seat.inputMethodClient != 0:
    for i in 0 ..< server.clients.len:
      if server.clients[i].connected(seat.inputMethodClient):
        server.clients[i].syncInputMethod(input)
        break
  if seat.virtualKeyboardGrabSerial != 0 and (
    seat.inputMethodGrabGeneration == 0 or
    seat.virtualKeyboardGrabSerial != seat.inputMethodGrabSerial
  ):
    server.scene.clearVirtualKeyboard(seat, server.clients)
  let events = move(seat.inputMethodEvents)
  for i in 0 ..< events.len:
    if events[i].kind == inputMethodEdit:
      server.deliverTextInput(events[i].batch)
    else:
      server.scene.deliverVirtualKeyboard(seat, server.clients, events[i])

proc close*(server: DisplayServer) =
  ## Disconnects clients and removes the listening socket. Safe to call again.
  if server == nil:
    return
  server.endpoint.close()
  for i in 0 ..< server.clients.len:
    server.clients[i].close()
  server.clients.setLen(0)
  server.seat = nil
  server.onCommit = nil

proc addClient(
    server: DisplayServer, peer: Transport, capabilities: set[ClientCapability] = {}
) {.lameRaises.} =
  inc server.nextClient
  server.clients.add newClient(
    server.nextClient, peer, server.scene, server.toplevels,
    server.experimentalXdgShell, server.seat, capabilities,
  )

proc attachClient(
    server: DisplayServer, fd: cint, capabilities: set[ClientCapability]
) {.lameRaises.} =
  let peer = newTransport(fd)
  if server.endpoint.fd < 0 or server.stepping or
      server.clients.len >= MaxAttachedClients or (
    server.seat == nil and
    (dataControlCapability in capabilities or inputMethodCapability in capabilities)
  ):
    peer.close()
    failWire(
      "attach a privileged peer outside step on an open display with its required seat and space"
    )
  server.addClient(peer, capabilities)

proc attachSessionLocker*(server: DisplayServer, fd: cint) {.lameRaises.} =
  ## Attaches an explicitly trusted client on a private connected Unix stream.
  ## The display takes ownership of fd, including on failure. Give the other
  ## end of a socket pair only to the client authorized to authenticate users
  ## and unlock the session. Clients accepted by the listener lack this capability.
  server.attachClient(fd, {sessionLockerCapability})

proc attachClipboardManager*(server: DisplayServer, fd: cint) {.lameRaises.} =
  ## Gives an explicitly trusted client on a private connected Unix stream access
  ## to both selections, independent of focus. Requires an enabled seat.
  ## The display takes ownership of fd, including on failure.
  server.attachClient(fd, {dataControlCapability})

proc attachOutputCapturePeer*(server: DisplayServer, fd: cint) {.lameRaises.} =
  ## Gives an explicitly authorized client private access to output pixels.
  ## The display takes ownership of fd, including on failure.
  server.attachClient(fd, {outputCaptureCapability})

proc attachInputMethod*(server: DisplayServer, fd: cint) {.lameRaises.} =
  ## Attaches a trusted input method to the seat using a connected Unix stream.
  ## The connection can read field state, grab hardware keys, and send edits
  ## or keyboard fallback to the active text field while the session is unlocked.
  ## The display takes ownership of fd, including on failure.
  server.attachClient(fd, {inputMethodCapability})

proc updateOutputCapture(server: DisplayServer) =
  for i in 0 ..< server.clients.len:
    server.clients[i].outputCaptureChanged()

func sessionLocked*(server: DisplayServer): bool =
  ## True from when the lock request is accepted until authorized unlock.
  server.scene.sessionLocked

func sessionLockFrame*(server: DisplayServer): uint64 =
  ## Returns the token for a locked scene awaiting presentation, or zero.
  ## Record this token with the submitted frame, then pass it to
  ## confirmSessionLock only when that frame is known to have reached scanout.
  let scene = server.scene
  if scene.sessionLocked and scene.lockClient != 0 and not scene.lockConfirmed:
    scene.lockFrame
  else:
    0'u64

proc confirmSessionLock*(server: DisplayServer, frame: uint64) {.lameRaises.} =
  ## Acknowledges a completed, currently valid locked frame on the only output.
  if server.endpoint.fd < 0 or server.stepping:
    failWire("confirm a session lock outside step on an open display")
  if frame != 0 and frame == server.sessionLockFrame():
    for i in 0 ..< server.clients.len:
      let client = server.clients[i]
      if client.connected(server.scene.lockClient):
        if client.confirmSessionLock() and server.seat != nil:
          refreshInput(server.scene, server.seat, server.clients)
        break

proc acceptClients(server: DisplayServer) {.lameRaises.} =
  for i in 0 ..< 16:
    let fd = cint(systemPosix.accept(SocketHandle(server.endpoint.fd), nil, nil))
    if fd < 0:
      if lastErrno() == EINTR or lastErrno() == ECONNABORTED:
        continue
      if lastErrno() == EAGAIN or lastErrno() == EWOULDBLOCK:
        break
      if lastErrno() == EMFILE or lastErrno() == ENFILE:
        # A readable listener would wake poll continuously until an FD frees up.
        server.retryAcceptAt = getMonoTime() + initDuration(milliseconds = 100)
        break
      failOs(osLastError())
    if server.clients.len >= MaxListeningClients:
      discard systemPosix.close(fd)
    else:
      var peer: Transport = nil
      try:
        peer = newTransport(fd)
      except LameError:
        # A peer can disconnect between accept and socket setup.
        continue
      server.addClient(peer)

proc enableRelativePointer*(server: DisplayServer) {.lameRaises.} =
  ## Publishes relative pointer objects before accepting clients. The host
  ## delivers accelerated and unaccelerated deltas with `pointerRelativeMotion`.
  if server.endpoint.fd < 0 or server.seat == nil or server.nextClient != 0:
    failWire(
      "enable relative pointer motion before accepting clients on an input display"
    )
  server.scene.relativePointerEnabled = true

proc enablePointerGestures*(server: DisplayServer, version = 3'u32) {.lameRaises.} =
  ## Publishes touchpad gestures before accepting clients. The host supplies
  ## swipe and pinch events with `pointerGesture`. Version 3 adds hold.
  if server.endpoint.fd < 0 or server.seat == nil or server.nextClient != 0:
    failWire("enable pointer gestures before accepting clients on an input display")
  if version notin 1'u32 .. 3'u32:
    failWire("unsupported pointer gestures version")
  server.scene.pointerGesturesVersion = version

proc enableIdleNotifications*(server: DisplayServer) {.lameRaises.} =
  ## Publishes idle timers driven by the display's input events and monotonic clock.
  if server.endpoint.fd < 0 or server.seat == nil or server.nextClient != 0:
    failWire("enable idle notifications before accepting clients on an input display")
  server.scene.idleNotificationsEnabled = true

proc updateIdleNotifications(server: DisplayServer, input: bool) =
  if server.scene.idleNotificationsEnabled:
    let now = getMonoTime()
    let inhibited = server.scene.idleInhibited()
    for i in 0 ..< server.clients.len:
      server.clients[i].updateIdleNotifications(now, input, inhibited)

proc enablePointerConstraints*(server: DisplayServer) {.lameRaises.} =
  ## Publishes pointer locks and confinement before accepting clients. The host
  ## must supply relative motion and use `pointerState` as its cursor position,
  ## including when resuming absolute updates from a relative input device.
  if server.endpoint.fd < 0 or not server.scene.relativePointerEnabled or
      server.nextClient != 0:
    failWire(
      "enable pointer constraints on a relative pointer display before accepting clients"
    )
  server.scene.pointerConstraintsEnabled = true

func pointerState*(server: DisplayServer): tuple[x, y: WireFixed, visible: bool] =
  ## Reports the logical cursor in output coordinates and whether to draw it.
  let seat = server.seat
  if seat != nil:
    (
      seat.pointerX,
      seat.pointerY,
      seat.pointerInside and (seat.capabilities and SeatPointer) != 0 and
        (seat.constraint == nil or not seat.constraint.locked) and
        (not server.scene.sessionLocked or server.scene.showsCursor()),
    )
  else:
    (WireFixed(0), WireFixed(0), false)

proc sendInput*(server: DisplayServer, event: InputEvent) {.lameRaises.} =
  ## Routes host events to the virtual seat. Pointer coordinates use output
  ## pixels in Wayland fixed-point units. Call this from the display event loop.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  let seat = server.seat
  if seat == nil:
    failWire("display input is disabled")
  if server.stepping:
    failWire("cannot deliver input during a display step")
  routeInput(server.scene, seat, server.clients, event)
  server.updateInputMethod()
  let gestureActivity =
    server.scene.pointerGesturesVersion != 0 and event.kind == pointerGesture and
    not event.gesture.cancelled
  if event.kind in
      {pointerMotion, pointerRelativeMotion, pointerButton, pointerAxis, keyboardKey} or
      gestureActivity:
    server.updateIdleNotifications(true)

proc layoutDesktop(server: DisplayServer, notifyWindows = true) =
  while server.scene.desktopDirty:
    let changed = server.scene.arrangeDesktop()
    for i in 0 ..< server.clients.len:
      server.clients[i].desktopLayoutChanged(changed and notifyWindows)

proc step*(server: DisplayServer, timeoutMs: int32 = -1) {.lameRaises.} =
  ## Waits up to `timeoutMs` milliseconds and services ready clients once.
  ## Zero polls immediately. The default waits for activity.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if timeoutMs < -1:
    failWire("invalid poll timeout")
  if server.stepping:
    failWire("a display step is already running")
  server.stepping = true
  defer:
    server.stepping = false
  server.layoutDesktop()
  var polls = newSeq[TPollfd](1 + server.clients.len)
  polls[0] = TPollfd(fd: server.endpoint.fd, events: POLLIN)
  var timeout = timeoutMs
  let now = getMonoTime()
  let retryIn = server.retryAcceptAt - now
  if retryIn.inNanoseconds > 0:
    polls[0].fd = -1
    let retryMs = int32(retryIn.inMilliseconds + 1)
    if timeout < 0 or retryMs < timeout:
      timeout = retryMs
  for i in 0 ..< server.clients.len:
    let c = server.clients[i]
    var events = if c.closing: 0.cshort else: POLLIN
    if c.transport.wantsWrite:
      events = events or POLLOUT
    if c.bufferedWork and not c.closing:
      timeout = 0
    timeout = c.idlePollTimeout(now, timeout)
    polls[i + 1] = TPollfd(fd: c.transport.socketFd, events: events)
  if systemPosix.poll(addr polls[0], Tnfds(polls.len), timeout) < 0:
    if lastErrno() == EINTR:
      return
    failOs(osLastError())
  # Remove in reverse so the poll entries keep their original client indices.
  # Keep the callback alive if it closes the display during dispatch.
  when defined(nimony):
    let onCommit = server.onCommit
  else:
    let onCommit = `=dup`(server.onCommit)
  for i in countdown(server.clients.high, 0):
    let c = server.clients[i]
    let events = polls[i + 1].revents
    if events == 0 and not c.bufferedWork:
      continue
    let readable = (events and (POLLIN or POLLHUP)) != 0
    let keep = (events and (POLLERR or POLLNVAL)) == 0 and c.service(readable, onCommit)
    if server.endpoint.fd < 0:
      return # The commit handler closed the display.
    if not keep:
      c.close()
      server.clients.delete(i)
  if (polls[0].revents and POLLIN) != 0:
    server.acceptClients()
  server.updateOutputCapture()
  server.layoutDesktop()
  if server.toplevels.suspensionChanged:
    server.toplevels.suspensionChanged = false
    for i in 0 ..< server.clients.len:
      server.clients[i].updateSuspension()
  if server.seat != nil:
    server.updateTextInputAvailability()
    refreshInput(server.scene, server.seat, server.clients)
    server.updateInputMethod()
  if server.scene.sessionLocked:
    server.idleResetOnUnlock = true
  server.updateIdleNotifications(
    server.idleResetOnUnlock and not server.scene.sessionLocked
  )
  if not server.scene.sessionLocked:
    server.idleResetOnUnlock = false

proc repaint*(server: DisplayServer, timeMs: uint32) {.lameRaises.} =
  ## Completes committed frame callbacks on mapped surfaces. The host supplies
  ## a wrapping, monotonic millisecond timestamp from its repaint clock.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if server.stepping:
    failWire("cannot repaint during a display step")
  for i in countdown(server.clients.high, 0):
    let c = server.clients[i]
    if not c.repaint(timeMs):
      c.close()
      server.clients.delete(i)
  if server.seat != nil:
    refreshInput(server.scene, server.seat, server.clients)

proc setPresentationClock*(server: DisplayServer, clockId: uint32) {.lameRaises.} =
  ## Enables presentation feedback with a host-supplied POSIX clock. Call
  ## before the first client is accepted and report only completed frames.
  if server.endpoint.fd < 0 or server.stepping or server.nextClient != 0:
    failWire("set the presentation clock before accepting clients")
  server.scene.presentationClock = clockId
  server.scene.presentationEnabled = true

proc hasPendingPresentation*(server: DisplayServer): bool =
  ## True if at least one visible commit is awaiting a display submission.
  for layer in server.scene.presentationLayers():
    return true
  false

proc submitPresentation*(server: DisplayServer) {.lameRaises.} =
  ## Captures feedback for the scene the host just submitted to the output.
  if not server.scene.presentationEnabled:
    return
  if server.endpoint.fd < 0 or server.stepping or server.presentationInFlight:
    failWire("presentation submission requires an idle display")
  for layer in server.scene.presentationLayers():
    for i in 0 ..< server.clients.len:
      let c = server.clients[i]
      if c.connected(layer.identity.clientId):
        c.submitPresentation(layer)
        server.presentationInFlight = true
        break

proc finishPresentation*(
    server: DisplayServer, sample: Option[PresentationSample]
) {.lameRaises.} =
  ## Reports the output's realized timestamp, or discards a lost submission.
  if not server.presentationInFlight:
    return
  if server.endpoint.fd < 0 or server.stepping:
    failWire("cannot finish a presentation during a display step")
  if sample.isSome and
      (sample.get().nanoseconds >= 1_000_000_000 or sample.get().flags > 15):
    failWire("invalid presentation sample")
  server.presentationInFlight = false
  for i in countdown(server.clients.high, 0):
    let c = server.clients[i]
    if not c.finishPresentation(sample):
      c.close()
      server.clients.delete(i)
  if server.seat != nil:
    refreshInput(server.scene, server.seat, server.clients)

func canCompose(width, height: int): bool =
  width <= MaxShmDimension and height <= MaxShmDimension and
    int64(width) * int64(height) <= MaxShmFrameBytes div sizeof(uint32)

proc setOutputCaptureAvailable*(server: DisplayServer, available: bool) {.lameRaises.} =
  ## Call when the host can report realized frames in monotonic time. Set false
  ## on output loss or power-off to revoke pending copies and sessions.
  if server.endpoint.fd < 0 or server.stepping:
    failWire("change capture availability outside step on an open display")
  let scene = server.scene
  if available and not canCompose(int(scene.width), int(scene.height)):
    failWire("output dimensions exceed the shared-memory capture limit")
  if scene.outputCaptureAvailable != available:
    scene.outputCaptureAvailable = available
    inc scene.outputCaptureEpoch
    server.updateOutputCapture()

proc setOutputMode*(
    server: DisplayServer, width, height: Positive, refreshMilliHz: Natural = 60_000
) {.lameRaises.} =
  ## Changes the logical output in place and notifies existing wl_output
  ## resources. Mapped surfaces, buffers, and pending frame callbacks survive.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if server.stepping:
    failWire("cannot change output mode during a display step")
  if not canCompose(width, height) or int64(refreshMilliHz) > high(int32):
    failWire("invalid output mode")
  let scene = server.scene
  if width == int(scene.width) and height == int(scene.height) and
      refreshMilliHz == int(scene.refreshMilliHz):
    return
  let resized = width != int(scene.width) or height != int(scene.height)
  scene.setMode(int32(width), int32(height), int32(refreshMilliHz))
  server.updateOutputCapture()
  server.layoutDesktop(notifyWindows = false)
  for i in 0 ..< server.clients.len:
    server.clients[i].outputModeChanged(resized)
  if server.seat != nil:
    refreshInput(scene, server.seat, server.clients)

proc prepareOutputCapture*(server: DisplayServer): OutputCaptureRequest =
  ## Take a request alongside the frame being submitted. Capture requests that
  ## arrive later wait for a subsequent submission.
  let scene = server.scene
  if server.endpoint.fd < 0 or server.stepping or not scene.outputCaptureAvailable or
      scene.sessionLocked:
    return OutputCaptureRequest()
  result = OutputCaptureRequest()
  for i in 0 ..< server.clients.len:
    result.cursors = result.cursors + server.clients[i].pendingOutputCapture()
  if result.cursors != {}:
    result.source = scene
    result.epoch = scene.outputCaptureEpoch
    result.sequence = scene.outputCaptureSequence

func captures*(request: OutputCaptureRequest, includeCursor = false): bool =
  ## Whether the host should retain output pixels for this cursor mode.
  includeCursor in request.cursors

func matchesOutput(frame: ShmFrame, width, height: int): bool =
  frame.width == width and frame.height == height and frame.pixels.len == width * height

proc finishOutputCapture*(
    server: DisplayServer,
    request: OutputCaptureRequest,
    sample: PresentationSample,
    withoutCursor = ShmFrame(),
    withCursor = ShmFrame(),
) {.lameRaises.} =
  ## Supply the exact pixels and system monotonic timestamp of the realized
  ## frame. Omit a pixel variant unless it was requested. Discard a token if
  ## the frame was dropped. Requests that still apply can use the next frame.
  if server.endpoint.fd < 0 or server.stepping:
    failWire("finish capture outside step on an open display")
  let scene = server.scene
  if request.source != scene or request.epoch != scene.outputCaptureEpoch or
      scene.sessionLocked or not scene.outputCaptureAvailable:
    return
  let width = int(scene.width)
  let height = int(scene.height)
  if sample.nanoseconds >= 1_000_000_000 or
      (request.captures() and not withoutCursor.matchesOutput(width, height)) or
      (request.captures(true) and not withCursor.matchesOutput(width, height)):
    failWire("invalid completed output capture")
  for i in 0 ..< server.clients.len:
    server.clients[i].completeOutputCapture(
      request.sequence, sample, withoutCursor, withCursor
    )

proc compose*(server: DisplayServer, includeCursor = false): ShmFrame {.lameRaises.} =
  ## Returns an independent, output-sized snapshot of the mapped surfaces.
  ## Uncovered pixels are transparent in the desktop scene and opaque black
  ## when the session is locked. Toplevels are stacked in mapping order.
  ## With `includeCursor`, composites the current client cursor on top.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  let width = server.scene.width
  let height = server.scene.height
  if not canCompose(width, height):
    failWire("output exceeds the framebuffer size limit")
  server.scene.compose(includeCursor)

func sceneRevision*(server: DisplayServer): uint64 =
  ## Changes when the visible scene needs a new frame.
  server.scene.revision

func hasPendingFrames*(server: DisplayServer): bool =
  ## True when a visible client awaits a frame callback.
  for i in 0 ..< server.clients.len:
    if server.clients[i].hasPendingFrames():
      return true
  false

proc setRenderer*(server: DisplayServer, renderer: Renderer) {.lameRaises.} =
  ## Installs the host's texture backend before the first client connects.
  if server.endpoint.fd < 0 or server.stepping or server.nextClient != 0:
    failWire("set the renderer before accepting clients")
  server.scene.renderer = renderer

proc setCursorTheme*(server: DisplayServer, theme: sink CursorTheme) {.lameRaises.} =
  ## Enables compositor-rendered cursors. Install the theme after setting any
  ## renderer and before accepting clients. Include a default image in slot 0
  ## to advertise cursor shapes. An empty theme keeps the host's default arrow.
  if server.endpoint.fd < 0 or server.stepping or server.nextClient != 0:
    failWire("set the cursor theme before accepting clients")
  server.scene.installCursorTheme(theme)

proc enableCursorForwarding*(
    server: DisplayServer, shapeVersion: uint32
) {.lameRaises.} =
  ## Enables client cursor images and exposes the cursor-shape version the host
  ## can render. Pass 0 for a host that can draw only its default cursor.
  if server.endpoint.fd < 0 or server.stepping or server.nextClient != 0 or
      server.seat == nil or shapeVersion > 2:
    failWire("enable cursor forwarding before accepting clients on an input display")
  server.scene.enableCursorForwarding(shapeVersion)

func cursorShape*(server: DisplayServer): uint32 =
  ## Reports the host shape to select. Zero hides the host cursor when the
  ## client wants a custom cursor image or requests that the cursor be hidden.
  server.scene.cursorShape

func usesNativeCursor*(server: DisplayServer): bool =
  ## True when the host should draw its own default cursor.
  server.scene.cursorUsesNative

func cursorRevision*(server: DisplayServer): uint64 =
  ## Changes when the cursor overlay needs to be refreshed.
  server.scene.cursorRevision

proc composeCursor*(server: DisplayServer): CursorOverlay {.lameRaises.} =
  ## Returns the cursor overlay for a CPU backend, independently of the scene.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if not canCompose(server.scene.width, server.scene.height):
    failWire("output exceeds the framebuffer size limit")
  server.scene.composeCursor()

proc drawTextures*(server: DisplayServer) {.lameRaises.} =
  ## Draws the mapped scene into the host's current render target.
  ## During session lock, the host must clear any pixels from the desktop to
  ## opaque black before drawing this scene.
  if server.endpoint.fd < 0 or server.stepping or not server.scene.renderer.enabled:
    failWire("display renderer is unavailable")
  server.scene.drawTextures()
