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
  ./private/[
    client, displaysocket, outputgeometry, presentation, rendering, scene, seat,
    seatrouter,
  ]
import ./[input, shm, transport]
from ./wire import WireFixed
when defined(lameNativeX11):
  import ./private/x11
import ./private/textinput
from ./private/xdgshell import Rect, intersect

export
  ManagedWindow, SurfaceCommit, CommitHandler, PresentationSample, CursorImage,
  CursorTheme, CursorOverlay, CursorShapeCount, Rect
export input
export
  OutputId, OutputGeometry, OutputScaleUnit, physicalDamage, logicalPointer,
  physicalPointer
export TextInputUpdate, TextInputBatch

type
  DisplayServer* = ref object
    when defined(lameNativeX11):
      nativeX11: X11Server
    endpoint: DisplaySocket
    scene: Scene
    seat: Seat
    toplevels: ToplevelRegistry
    clients: seq[Client]
    nextClient, clientDispatches: uint64
    onCommit: CommitHandler
    stepping, experimentalXdgShell: bool
    hostTextInputAvailable: bool
    idleResetOnUnlock: bool
    retryAcceptAt: MonoTime

  ManagedOutput* = object ## An output's global logical bounds and work area.
    id*: OutputId
    bounds*, workArea*: Rect

  OutputCaptureRequest* = object
    ## Pending copies to associate with one frame submitted to the output.
    source: Scene
    output: DisplayOutput
    epoch, sequence: uint64
    cursors: set[bool]

  ScreenshotOutput* = object
    output: DisplayOutput
    epoch: uint64

  ScreenshotWindow* = object
    layer: Layer
    geometry: Rect
    generation: uint32
    x, y: int64
    area*: Rect ## Selected window bounds clipped to the output, in framebuffer pixels.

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
    outputScale: uint32 = OutputScaleUnit,
    enableOutput = true,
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
  ## `width` and `height` are framebuffer pixels. `outputScale` is in 120ths.
  ## Pass `enableOutput = false` to add outputs when the host detects them.
  if int64(width) > high(int32) or int64(height) > high(int32):
    failWire("output dimensions exceed the Wayland integer range")
  let geometry = initOutputGeometry(int32(width), int32(height), 60_000, outputScale)
  let server = DisplayServer(
    endpoint: openDisplaySocket(socketPath),
    scene: Scene(output: geometry, manageWindows: manageWindows),
    toplevels: ToplevelRegistry(),
    onCommit: onCommit,
    experimentalXdgShell: experimentalXdgShell,
  )
  if enableInput:
    server.seat = Seat(modifiers: InputEvent(kind: keyboardModifiers))
  if enableOutput:
    let output = DisplayOutput(
      id: FirstOutputId,
      name: "LAME-1",
      description: "Lame virtual output",
      geometry: geometry,
      active: true,
    )
    output.workArea = output.bounds()
    server.scene.outputs.add(output)
    server.scene.lastOutputId = FirstOutputId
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
        let previousRevision = server.scene.revision
        server.clients[i].syncInputMethod(input)
        if previousRevision != server.scene.revision:
          refreshInput(server.scene, seat, server.clients)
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

when defined(lameNativeX11):
  proc listenX11*(server: DisplayServer, displayNumber: int) {.lameRaises.} =
    ## Start the experimental local X11 listener. Configure the renderer first.
    if server.endpoint.fd < 0 or server.stepping or server.nativeX11 != nil:
      failWire("enable X11 once on an idle, open display")
    server.nativeX11 = openX11(displayNumber, server.scene.renderer)

proc close*(server: DisplayServer) =
  ## Disconnects clients, removes the listening socket and releases renderer
  ## resources. The host may release its renderer context after this returns.
  ## Safe to call again, including from the frame observer during dispatch.
  if server == nil or server.endpoint.fd < 0:
    return
  when defined(lameNativeX11):
    server.nativeX11.close(server.scene)
    server.nativeX11 = nil
  server.endpoint.close()
  for i in 0 ..< server.clients.len:
    server.clients[i].close()
  server.clients.setLen(0)
  server.scene.detachRenderer()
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

proc attachWindowManager*(server: DisplayServer, fd: cint) {.lameRaises.} =
  ## Attaches a trusted River window manager (river-window-management-v1) on a
  ## private connected Unix stream; pass the other end to it as WAYLAND_SOCKET.
  ## The first one to bind manages the windows; others are told it is unavailable.
  ## The display takes ownership of fd, including on failure.
  server.attachClient(fd, {windowManagerCapability})

func windowManagerExitRequested*(server: DisplayServer): bool =
  ## The River window manager asked to end the session.
  server.toplevels.riverExitRequested()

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

func sessionLockConfirmed*(server: DisplayServer): bool =
  ## True after the current locker received presentation confirmation.
  server.scene.lockConfirmed

func sessionLockFrame*(server: DisplayServer): uint64 =
  ## Returns the token for a locked scene awaiting presentation, or zero.
  ## Record this token with each output's submitted frame. Call
  ## `confirmSessionLock` only after that frame actually reaches scanout.
  let scene = server.scene
  if scene.sessionLocked and scene.lockClient != 0 and not scene.lockConfirmed and
      scene.outputs.len > 0: scene.lockFrame else: 0'u64

proc confirmSessionLock*(
    server: DisplayServer, id: OutputId, frame: uint64
) {.lameRaises.} =
  ## Acknowledges a current locked frame on one output. The locker gets its
  ## event after every active output has presented a frame with this token.
  if server.endpoint.fd < 0 or server.stepping:
    failWire("confirm a session lock outside step on an open display")
  let scene = server.scene
  if frame == 0 or frame != server.sessionLockFrame():
    return
  let output = scene.findOutput(id)
  if output == nil:
    return
  output.lockFrame = frame
  for i in 0 ..< scene.outputs.len:
    if scene.outputs[i].lockFrame != frame:
      return
  for i in 0 ..< server.clients.len:
    let client = server.clients[i]
    if client.connected(scene.lockClient):
      if client.confirmSessionLock() and server.seat != nil:
        refreshInput(scene, server.seat, server.clients)
      break

proc confirmSessionLock*(server: DisplayServer, frame: uint64) {.lameRaises.} =
  ## Acknowledges a completed lock frame on the primary output.
  let primary = server.scene.primaryOutput()
  server.confirmSessionLock(if primary == nil: 0'u32 else: primary.id, frame)

proc invalidateSessionLockPresentation*(
    server: DisplayServer, id: OutputId
) {.lameRaises.} =
  ## Use when a scanout epoch changes without a new output mode or identity.
  ## Any pending token and acknowledgments for it become stale.
  if server.endpoint.fd < 0 or server.stepping:
    failWire("invalidate session lock presentation outside step on an open display")
  if server.scene.findOutput(id) != nil:
    server.scene.invalidateLockPresentation()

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
  let previousRevision = server.scene.revision
  when defined(lameNativeX11):
    let wasSwitching = seat.switchingWindow
  routeInput(server.scene, seat, server.clients, event)
  when defined(lameNativeX11):
    if server.nativeX11 != nil and not seat.hostGrab:
      let consumedShortcut = event.kind == keyboardKey and event.code == 15 and
        (wasSwitching or seat.switchingWindow)
      if not consumedShortcut:
        server.nativeX11.routeX11Input(server.scene, event, seat.keyboardFocus)
  server.updateInputMethod()
  if previousRevision != server.scene.revision:
    for i in 0 ..< server.clients.len:
      server.clients[i].syncSurfaceOutputs()
  let gestureActivity =
    server.scene.pointerGesturesVersion != 0 and event.kind == pointerGesture and
    not event.gesture.cancelled
  if event.kind in
      {pointerMotion, pointerRelativeMotion, pointerButton, pointerAxis, keyboardKey} or
      gestureActivity:
    server.updateIdleNotifications(true)
  # Let clients process input while the host submits its next frame.
  for i in countdown(server.clients.high, 0):
    let client = server.clients[i]
    try:
      client.transport.flushInput()
    except LameError:
      client.closing = true
    if client.closing and not client.transport.wantsWrite:
      client.close()
      server.clients.delete(i)

func pointerOverPopup*(server: DisplayServer): bool =
  ## True for an xdg_popup or one of its subsurfaces receiving pointer events.
  let seat = server.seat
  if seat == nil or seat.hostGrab or server.scene.sessionLocked:
    return false
  let layer = seat.pointerFocus.keyboardLayer()
  if layer != nil:
    for i in 0 ..< server.clients.len:
      if server.clients[i].ownsPopup(layer):
        return true
  false

proc grabHostInput*(server: DisplayServer): bool =
  ## Reserve input for a host modal interface outside the Wayland scene.
  let seat = server.seat
  if server.endpoint.fd < 0 or server.stepping or server.scene.sessionLocked or
      seat == nil or seat.hostGrab or not seat.pointerInside or
      (seat.capabilities and SeatPointer) == 0 or seat.buttons.len != 0 or
      seat.hardwareKeys.len != 0 or seat.popupGrabs.len != 0 or seat.drag != nil:
    return false
  seat.hostGrab = true
  refreshInput(server.scene, seat, server.clients)
  server.updateInputMethod()
  true

func hostInputGrabbed*(server: DisplayServer): bool =
  let seat = server.seat
  seat != nil and seat.hostGrab and seat.pointerInside and not server.scene.sessionLocked and
    (seat.capabilities and SeatPointer) != 0

proc releaseHostInput*(server: DisplayServer) =
  let seat = server.seat
  if seat != nil and seat.hostGrab:
    seat.hostGrab = false
    refreshInput(server.scene, seat, server.clients)
    server.updateInputMethod()

proc layoutDesktop(server: DisplayServer, notifyWindows = true) =
  while server.scene.desktopDirty:
    let changed = server.scene.arrangeDesktop()
    for i in 0 ..< server.clients.len:
      server.clients[i].desktopLayoutChanged(changed and notifyWindows)

proc step*(server: DisplayServer, timeoutMs: int32, wakeFds: openArray[cint]) {.lameRaises.} =
  ## Waits up to `timeoutMs` milliseconds and services ready clients once.
  ## Zero polls immediately. The default waits for activity.
  ## A readable host descriptor ends the wait. Negative descriptors are ignored.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if timeoutMs < -1:
    failWire("invalid poll timeout")
  if server.stepping:
    failWire("a display step is already running")
  server.stepping = true
  defer:
    server.stepping = false
  let previousRevision = server.scene.revision
  server.layoutDesktop()
  let wakeStart = 1 + server.clients.len
  var polls = newSeq[TPollfd](wakeStart + wakeFds.len)
  polls[0] = TPollfd(fd: server.endpoint.fd, events: POLLIN)
  for i in 0 ..< wakeFds.len:
    polls[wakeStart + i] = TPollfd(fd: wakeFds[i], events: POLLIN)
  when defined(lameNativeX11):
    let x11PollStart = polls.len
    if server.nativeX11 != nil:
      server.nativeX11.pollInterests(polls)
  var timeout = timeoutMs
  when defined(lameNativeX11):
    if server.nativeX11 != nil:
      timeout = server.nativeX11.presentTimeout(timeout)
  let now = getMonoTime()
  let retryIn = server.retryAcceptAt - now
  if retryIn.inNanoseconds > 0:
    polls[0].fd = -1
    when defined(lameNativeX11):
      if server.nativeX11 != nil:
        polls[x11PollStart].fd = -1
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
    if c.hasBufferCopies and (timeout < 0 or timeout > 4):
      timeout = 4
    timeout = c.idlePollTimeout(now, timeout)
    polls[i + 1] = TPollfd(fd: c.transport.socketFd, events: events)
  timeout = server.toplevels.riverPollTimeout(now, timeout)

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
    if events == 0 and not c.bufferedWork and not c.hasBufferCopies:
      continue
    let readable = (events and (POLLIN or POLLHUP)) != 0
    inc server.clientDispatches
    let keep = (events and (POLLERR or POLLNVAL)) == 0 and c.service(readable, onCommit)
    if server.endpoint.fd < 0:
      return # The commit handler closed the display.
    if not keep:
      c.close()
      server.clients.delete(i)
  when defined(lameNativeX11):
    if server.nativeX11 != nil and
        not server.nativeX11.dispatchX11(
          server.scene, polls.toOpenArray(x11PollStart, polls.high)
        ):
      server.retryAcceptAt = getMonoTime() + initDuration(milliseconds = 100)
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
  if previousRevision != server.scene.revision:
    for i in 0 ..< server.clients.len:
      server.clients[i].syncSurfaceOutputs()
  if server.scene.sessionLocked:
    server.idleResetOnUnlock = true
  server.updateIdleNotifications(
    server.idleResetOnUnlock and not server.scene.sessionLocked
  )
  if not server.scene.sessionLocked:
    server.idleResetOnUnlock = false
  server.toplevels.riverStep()

proc step*(server: DisplayServer, timeoutMs: int32, wakeFd: cint) {.lameRaises.} =
  ## A readable host descriptor ends the wait.
  let wakeFds = [wakeFd]
  server.step(timeoutMs, wakeFds)

proc step*(server: DisplayServer, timeoutMs: int32 = -1) {.lameRaises.} =
  ## Waits up to `timeoutMs` milliseconds and services ready clients once.
  server.step(timeoutMs, wakeFd = -1)

when defined(lameNativeX11):
  proc dispatchX11PopupRedraw*(server: DisplayServer) {.lameRaises.} =
    ## After a batch of pointer input, give an X11 popup a chance to draw
    ## its highlight before the host submits the cursor frame.
    if server.nativeX11 == nil or server.scene.sessionLocked:
      return
    if server.stepping:
      failWire("cannot dispatch popup redraws during a display step")
    let revision = server.scene.revision
    server.nativeX11.dispatchPopupRedraw(server.scene)
    if server.scene.revision != revision:
      refreshInput(server.scene, server.seat, server.clients)
      for i in 0 ..< server.clients.len:
        server.clients[i].syncSurfaceOutputs()

proc repaint(
    server: DisplayServer, output: DisplayOutput, timeMs: uint32
) {.lameRaises.} =
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if server.stepping:
    failWire("cannot repaint during a display step")
  for i in countdown(server.clients.high, 0):
    let c = server.clients[i]
    if not c.repaint(timeMs, output):
      c.close()
      server.clients.delete(i)
  if server.seat != nil:
    refreshInput(server.scene, server.seat, server.clients)

proc repaint*(server: DisplayServer, timeMs: uint32) {.lameRaises.} =
  ## Completes committed frame callbacks on mapped surfaces. The host supplies
  ## a wrapping, monotonic millisecond timestamp from its repaint clock.
  server.repaint(nil, timeMs)

proc repaint*(server: DisplayServer, id: OutputId, timeMs: uint32) {.lameRaises.} =
  ## Completes frame callbacks for surfaces visible on the repainted output.
  let output = server.scene.findOutput(id)
  if output != nil:
    server.repaint(output, timeMs)

func windowActivityToken*(server: DisplayServer): uint64 =
  ## A conservative hint for observers. A client may change its title or size
  ## constraints without damaging any pixels. Compare snapshots after activity.
  server.clientDispatches + server.scene.revision

proc managedWindows*(server: DisplayServer): seq[ManagedWindow] =
  ## Returns mapped xdg_toplevels for a host-side window manager. Popups and
  ## private session lock surfaces are excluded. The order is unspecified.
  if server.endpoint.fd < 0 or server.scene.sessionLocked:
    return @[]
  server.toplevels.mappedWindows()

proc windowWorkArea*(server: DisplayServer): Rect =
  ## Global logical work area of the primary output, after reserving panel space.
  if server.endpoint.fd >= 0 and not server.scene.sessionLocked and
      server.scene.primaryOutput() != nil:
    return server.scene.workArea()
  Rect()

proc managedOutputs*(server: DisplayServer): seq[ManagedOutput] =
  ## Reports active outputs, with the primary output first. Hidden during lock.
  result = @[]
  if server.endpoint.fd >= 0 and not server.scene.sessionLocked:
    for i in 0 ..< server.scene.outputs.len:
      let output = server.scene.outputs[i]
      result.add(
        ManagedOutput(id: output.id, bounds: output.bounds(), workArea: output.workArea)
      )

proc placeWindow*(
    server: DisplayServer, id: uint64, bounds: Rect
): bool {.lameRaises.} =
  ## Requests a new size and position in global logical coordinates. A client
  ## receives an xdg configure and applies the placement on its acknowledged commit.
  ## Returns false for unavailable windows and sizes outside the client's limits.
  if server.endpoint.fd < 0 or server.stepping or server.scene.sessionLocked or
      server.scene.externalManager or
      bounds.width < 1 or bounds.width > high(int32) or bounds.height < 1 or

      bounds.height > high(int32) or bounds.x < low(int32) or bounds.x > high(int32) or
      bounds.y < low(int32) or bounds.y > high(int32):
    return false
  for i in 0 ..< server.clients.len:
    if server.clients[i].requestWindowPlacement(id, bounds):
      return true
  false

proc setPresentationClock*(server: DisplayServer, clockId: uint32) {.lameRaises.} =
  ## Enables presentation feedback with a host-supplied POSIX clock. Call
  ## before the first client is accepted and report only completed frames.
  if server.endpoint.fd < 0 or server.stepping or server.nextClient != 0:
    failWire("set the presentation clock before accepting clients")
  server.scene.presentationClock = clockId
  server.scene.presentationEnabled = true

proc hasPendingPresentation(server: DisplayServer, output: DisplayOutput): bool =
  if output != nil:
    for layer in server.scene.presentationLayers(output):
      return true
  false

proc hasPendingPresentation*(server: DisplayServer, id: OutputId): bool =
  ## True if a visible commit is awaiting submission on this output.
  server.hasPendingPresentation(server.scene.findOutput(id))

proc hasPendingPresentation*(server: DisplayServer): bool =
  ## True if a visible commit is awaiting submission on the primary output.
  server.hasPendingPresentation(server.scene.primaryOutput())

proc submitPresentation(server: DisplayServer, output: DisplayOutput) {.lameRaises.} =
  if output == nil or not server.scene.presentationEnabled:
    return
  if server.endpoint.fd < 0 or server.stepping or output.presentationInFlight:
    failWire("presentation submission requires an idle output")
  for layer in server.scene.presentationLayers(output):
    for i in 0 ..< server.clients.len:
      let c = server.clients[i]
      if c.connected(layer.identity.clientId):
        c.submitPresentation(layer, output.id)
        output.presentationInFlight = true
        break

proc submitPresentation*(server: DisplayServer, id: OutputId) {.lameRaises.} =
  ## Captures feedback for the scene the host just submitted to this output.
  server.submitPresentation(server.scene.findOutput(id))

proc submitPresentation*(server: DisplayServer) {.lameRaises.} =
  ## Captures feedback for a submission to the primary output.
  server.submitPresentation(server.scene.primaryOutput())

proc finishPresentation(
    server: DisplayServer, output: DisplayOutput, sample: Option[PresentationSample]
) {.lameRaises.} =
  if output == nil or not output.presentationInFlight:
    return
  if server.endpoint.fd < 0 or server.stepping:
    failWire("cannot finish a presentation during a display step")
  if sample.isSome and
      (sample.get().nanoseconds >= 1_000_000_000 or sample.get().flags > 15):
    failWire("invalid presentation sample")
  output.presentationInFlight = false
  for i in countdown(server.clients.high, 0):
    let c = server.clients[i]
    if not c.finishPresentation(output.id, sample):
      c.close()
      server.clients.delete(i)
  if server.seat != nil:
    refreshInput(server.scene, server.seat, server.clients)

proc finishPresentation*(
    server: DisplayServer, id: OutputId, sample: Option[PresentationSample]
) {.lameRaises.} =
  ## Reports the output's realized timestamp, or discards a lost submission.
  server.finishPresentation(server.scene.findOutput(id), sample)

proc finishPresentation*(
    server: DisplayServer, sample: Option[PresentationSample]
) {.lameRaises.} =
  ## Completes a submission to the primary output.
  server.finishPresentation(server.scene.primaryOutput(), sample)

func canCompose(width, height: int): bool =
  width <= MaxShmDimension and height <= MaxShmDimension and
    int64(width) * int64(height) <= MaxShmFrameBytes div sizeof(uint32)

func outputGeometry*(server: DisplayServer): OutputGeometry =
  ## Reports the current physical mode, logical size, and configured scale.
  server.scene.output

func outputIds*(server: DisplayServer): seq[OutputId] =
  ## Reports active outputs, with the primary output first.
  result = @[]
  for i in 0 ..< server.scene.outputs.len:
    result.add(server.scene.outputs[i].id)

proc requireOutput(server: DisplayServer, id: OutputId): DisplayOutput {.lameRaises.} =
  let attachedOutput = server.scene.findOutput(id)
  if attachedOutput == nil:
    failWire("unknown output " & $id)
  attachedOutput

proc outputGeometry*(
    server: DisplayServer, id: OutputId
): OutputGeometry {.lameRaises.} =
  ## Reports geometry for one active output.
  server.requireOutput(id).geometry

proc requireOutputChange(server: DisplayServer) {.lameRaises.} =
  if server.endpoint.fd < 0 or server.stepping:
    failWire("change outputs on an open display outside step")

proc validateOutputMode(
    width, height: Positive, refreshMilliHz: Natural
) {.lameRaises.} =
  if not canCompose(width, height) or int64(refreshMilliHz) > high(int32):
    failWire("invalid output mode")

proc syncOutputLayout(server: DisplayServer) =
  if server.seat != nil:
    refreshInput(server.scene, server.seat, server.clients)
    server.updateInputMethod()
  for i in 0 ..< server.clients.len:
    server.clients[i].syncSurfaceOutputs(allSurfaces = true)

proc addOutput*(
    server: DisplayServer,
    width, height: Positive,
    x, y: int32 = 0,
    refreshMilliHz: Natural = 60_000,
    scale: uint32 = OutputScaleUnit,
    name = "",
    description = "Lame virtual output",
): OutputId {.lameRaises.} =
  ## Publishes a host output at a position in the global logical layout.
  server.requireOutputChange()
  validateOutputMode(width, height, refreshMilliHz)
  let scene = server.scene
  if scene.lastOutputId == high(OutputId):
    failWire("output registry IDs are exhausted")
  let id = max(FirstOutputId, scene.lastOutputId + 1)
  let outputName =
    if name.len == 0:
      "LAME-" & $(id - FirstOutputId + 1)
    else:
      name
  for ch in outputName:
    if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-'}:
      failWire("output name must contain only ASCII letters, digits, or dashes")
  for i in 0 ..< scene.outputs.len:
    if scene.outputs[i].name == outputName:
      failWire("output name is already in use: " & outputName)
  let geometry =
    initOutputGeometry(int32(width), int32(height), int32(refreshMilliHz), scale)
  let added = DisplayOutput(
    id: id,
    name: outputName,
    description: description,
    x: x,
    y: y,
    geometry: geometry,
    active: true,
  )
  added.workArea = added.bounds()
  scene.outputs.add(added)
  scene.lastOutputId = id
  scene.invalidateLockPresentation()
  if scene.outputs.len == 1:
    scene.setMode(geometry)
  scene.markChanged()
  for i in 0 ..< server.clients.len:
    server.clients[i].outputAdded(added)
  scene.desktopDirty = true
  server.layoutDesktop(notifyWindows = false)
  for i in 0 ..< server.clients.len:
    server.clients[i].outputConstraintsChanged()
  server.syncOutputLayout()
  id

proc invalidateCapture(server: DisplayServer, output: DisplayOutput) =
  inc output.captureEpoch
  inc server.scene.outputCaptureEpoch
  server.updateOutputCapture()

proc removeOutput*(server: DisplayServer, id: OutputId) {.lameRaises.} =
  ## Withdraws a host output. Clients can release its existing bindings.
  server.requireOutputChange()
  let scene = server.scene
  let removed = server.requireOutput(id)
  let wasPrimary = scene.primaryOutput() == removed
  server.finishPresentation(removed, default(Option[PresentationSample]))
  for i in 0 ..< scene.outputs.len:
    if scene.outputs[i] == removed:
      scene.outputs.delete(i)
      break
  removed.active = false
  server.invalidateCapture(removed)
  scene.invalidateLockPresentation()
  for i in 0 ..< server.clients.len:
    server.clients[i].outputRemoved(removed)
  let primary = scene.primaryOutput()
  if wasPrimary and primary != nil:
    scene.setMode(primary.geometry)
  scene.desktopDirty = true
  server.layoutDesktop(notifyWindows = false)
  scene.repositionWindows()
  for i in 0 ..< server.clients.len:
    server.clients[i].outputConstraintsChanged()
  scene.markChanged()
  server.syncOutputLayout()

proc setOutputGeometry(
    server: DisplayServer, changed: DisplayOutput, geometry: OutputGeometry, x, y: int32
) {.lameRaises.} =
  if changed.geometry == geometry and changed.x == x and changed.y == y:
    return
  let previous = DisplayOutput(geometry: changed.geometry, x: changed.x, y: changed.y)
  changed.geometry = geometry
  server.invalidateCapture(changed)
  changed.x = x
  changed.y = y
  let scene = server.scene
  let moved = x != previous.x or y != previous.y
  let layoutChanged =
    moved or geometry.logicalWidth != previous.geometry.logicalWidth or
    geometry.logicalHeight != previous.geometry.logicalHeight
  scene.invalidateLockPresentation()
  if changed == scene.primaryOutput():
    scene.setMode(geometry)
    if moved:
      scene.markChanged()
  else:
    scene.markChanged()
  if layoutChanged:
    scene.desktopDirty = true
    server.layoutDesktop(notifyWindows = false)
  for i in 0 ..< server.clients.len:
    let c = server.clients[i]
    c.outputModeChanged(changed, previous)
    if layoutChanged:
      c.outputConstraintsChanged()
  server.syncOutputLayout()

proc configureOutput*(
    server: DisplayServer,
    id: OutputId,
    width, height: Positive,
    x, y: int32,
    refreshMilliHz: Natural = 60_000,
    scale: uint32 = OutputScaleUnit,
) {.lameRaises.} =
  ## Updates the mode, scale and logical position of one active output.
  server.requireOutputChange()
  validateOutputMode(width, height, refreshMilliHz)
  let changed = server.requireOutput(id)
  let geometry =
    initOutputGeometry(int32(width), int32(height), int32(refreshMilliHz), scale)
  server.setOutputGeometry(changed, geometry, x, y)

proc setOutputCaptureAvailable*(
    server: DisplayServer, id: OutputId, available: bool
) {.lameRaises.} =
  ## Enable capture when the host can report realized frames in monotonic time.
  ## Disabling capture revokes this output's sessions and pending submissions.
  server.requireOutputChange()
  let output = server.requireOutput(id)
  if available and not canCompose(output.geometry.modeWidth, output.geometry.modeHeight):
    failWire("output dimensions exceed the shared-memory capture limit")
  if output.captureAvailable != available:
    output.captureAvailable = available
    server.invalidateCapture(output)

proc setOutputCaptureAvailable*(server: DisplayServer, available: bool) {.lameRaises.} =
  let output = server.scene.primaryOutput()
  if output == nil:
    failWire("display has no active output")
  server.setOutputCaptureAvailable(output.id, available)

proc setOutputMode*(
    server: DisplayServer, width, height: Positive, refreshMilliHz: Natural = 60_000
) {.lameRaises.} =
  ## Changes the physical mode and notifies existing output resources.
  ## Mapped surfaces, buffers, and pending frame callbacks survive.
  server.requireOutputChange()
  validateOutputMode(width, height, refreshMilliHz)
  let changed = server.scene.primaryOutput()
  if changed == nil:
    failWire("display has no active output")
  server.setOutputGeometry(
    changed,
    initOutputGeometry(
      int32(width), int32(height), int32(refreshMilliHz), changed.geometry.scale
    ),
    changed.x,
    changed.y,
  )

proc setOutputScale*(server: DisplayServer, scale: uint32) {.lameRaises.} =
  ## Changes the logical size and preferred buffer scales. `scale` is in 120ths.
  server.requireOutputChange()
  let changed = server.scene.primaryOutput()
  if changed == nil:
    failWire("display has no active output")
  let mode = changed.geometry
  server.setOutputGeometry(
    changed,
    initOutputGeometry(mode.modeWidth, mode.modeHeight, mode.refreshMilliHz, scale),
    changed.x,
    changed.y,
  )

proc prepareOutputCapture(
    server: DisplayServer, output: DisplayOutput
): OutputCaptureRequest =
  ## Take a request alongside the frame being submitted. Capture requests that
  ## arrive later wait for a subsequent submission.
  let scene = server.scene
  if server.endpoint.fd < 0 or server.stepping or output == nil or
      not output.captureAvailable or scene.sessionLocked:
    return OutputCaptureRequest()
  result = OutputCaptureRequest()
  for i in 0 ..< server.clients.len:
    result.cursors = result.cursors + server.clients[i].pendingOutputCapture(output)
  if result.cursors != {}:
    result.source = scene
    result.output = output
    result.epoch = output.captureEpoch
    result.sequence = scene.outputCaptureSequence

proc prepareOutputCapture*(server: DisplayServer, id: OutputId): OutputCaptureRequest =
  server.prepareOutputCapture(server.scene.findOutput(id))

proc prepareOutputCapture*(server: DisplayServer): OutputCaptureRequest =
  server.prepareOutputCapture(server.scene.primaryOutput())

func captures*(request: OutputCaptureRequest, includeCursor = false): bool =
  ## Whether the host should retain output pixels for this cursor mode.
  includeCursor in request.cursors

func matchesOutput(frame: ShmFrame, width, height: int): bool =
  frame.width == width and frame.height == height and frame.pixels.len == width * height

proc screenshotOutput*(server: DisplayServer): ScreenshotOutput =
  ## Authorize a snapshot of the current primary output geometry.
  let output = server.scene.primaryOutput()
  if server.endpoint.fd >= 0 and not server.stepping and not server.scene.sessionLocked and
      output != nil and output.captureAvailable:
    ScreenshotOutput(output: output, epoch: output.captureEpoch)
  else:
    ScreenshotOutput()

proc screenshotAvailable*(server: DisplayServer, source: ScreenshotOutput): bool =
  let current = server.screenshotOutput()
  source.output != nil and source.output == current.output and
    source.epoch == current.epoch

proc screenshotWindowAt*(
    server: DisplayServer, source: ScreenshotOutput, x, y: WireFixed
): ScreenshotWindow =
  if not server.screenshotAvailable(source):
    return ScreenshotWindow()
  let screenX = int64(int32(x)) shr 8
  let screenY = int64(int32(y)) shr 8
  let output = source.output
  if server.scene.outputAt(screenX, screenY) != output:
    return ScreenshotWindow()
  let layer = server.scene.screenshotWindowAt(output, screenX, screenY)
  if layer == nil:
    return ScreenshotWindow()
  let bounds = layer.bounds
  let geometry = output.geometry
  let physical = geometry.physicalRect(
    Rect(
      x: bounds.x - output.x,
      y: bounds.y - output.y,
      width: bounds.width,
      height: bounds.height,
    )
  )
  let area =
    physical.intersect(Rect(width: geometry.modeWidth, height: geometry.modeHeight))
  if area.width > 0 and area.height > 0:
    ScreenshotWindow(
      layer: layer,
      geometry: bounds,
      generation: layer.positionGeneration,
      area: area,
      x: screenX,
      y: screenY,
    )
  else:
    ScreenshotWindow()

proc stillVisible*(
    server: DisplayServer, source: ScreenshotOutput, window: ScreenshotWindow
): bool =
  let layer = window.layer
  layer != nil and server.screenshotAvailable(source) and layer.bounds == window.geometry and
    layer.positionGeneration == window.generation and
    server.scene.screenshotWindowAt(source.output, window.x, window.y) == layer

func sameWindow*(first, second: ScreenshotWindow): bool =
  first.layer == second.layer and first.geometry == second.geometry and
    first.generation == second.generation

proc composeScreenshot*(
    server: DisplayServer,
    source: ScreenshotOutput,
    area: Rect,
    window = ScreenshotWindow(),
): ShmFrame {.lameRaises.} =
  ## Snapshot the consented framebuffer rectangle or an isolated window.
  if not server.screenshotAvailable(source):
    failWire("screenshot output changed during selection")
  let output = source.output
  let geometry = output.geometry
  if area.x < 0 or area.y < 0 or area.width <= 0 or area.height <= 0 or
      area.x > int64(geometry.modeWidth) - area.width or
      area.y > int64(geometry.modeHeight) - area.height or
      not canCompose(int(area.width), int(area.height)):
    failWire("invalid screenshot area")
  if window.layer != nil and
      (area != window.area or not server.stillVisible(source, window)):
    failWire("selected screenshot window is no longer available")
  server.scene.composeScreenshot(output, area, window.layer)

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
  let output = request.output
  if request.source != scene or output == nil or not output.active or
      request.epoch != output.captureEpoch or scene.sessionLocked or
      not output.captureAvailable:
    return
  let width = int(output.geometry.modeWidth)
  let height = int(output.geometry.modeHeight)
  if sample.nanoseconds >= 1_000_000_000 or
      (request.captures() and not withoutCursor.matchesOutput(width, height)) or
      (request.captures(true) and not withCursor.matchesOutput(width, height)):
    failWire("invalid completed output capture")
  for i in 0 ..< server.clients.len:
    server.clients[i].completeOutputCapture(
      output, request.sequence, sample, withoutCursor, withCursor
    )

proc compose(
    server: DisplayServer, output: DisplayOutput, includeCursor: bool
): ShmFrame {.lameRaises.} =
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if output == nil:
    failWire("display has no active output")
  let width = output.geometry.modeWidth
  let height = output.geometry.modeHeight
  if not canCompose(width, height):
    failWire("output exceeds the framebuffer size limit")
  server.scene.compose(output, includeCursor)

proc compose*(
    server: DisplayServer, id: OutputId, includeCursor = false
): ShmFrame {.lameRaises.} =
  ## Returns an independent snapshot of one output in framebuffer pixels.
  ## Uncovered pixels are opaque black while the session is locked.
  server.compose(server.requireOutput(id), includeCursor)

proc compose*(server: DisplayServer, includeCursor = false): ShmFrame {.lameRaises.} =
  ## Returns the primary output's snapshot. With `includeCursor`, draws the cursor.
  server.compose(server.scene.primaryOutput(), includeCursor)

func sceneRevision*(server: DisplayServer): uint64 =
  ## Changes when the visible scene needs a new frame.
  server.scene.revision

proc takeSceneDamage*(server: DisplayServer): Rect =
  ## Takes the logical output bounds accumulated since the last call. The host
  ## adds cursor damage and accumulates the changes for each render target until
  ## that target is redrawn. Newly allocated targets need a full redraw.
  server.scene.takeDamage()

func hasPendingFrames(server: DisplayServer, output: DisplayOutput): bool =
  for i in 0 ..< server.clients.len:
    if server.clients[i].hasPendingFrames(output):
      return true
  false

func hasPendingFrames*(server: DisplayServer): bool =
  ## True when a visible client awaits a frame callback.
  server.hasPendingFrames(nil)

func hasPendingFrames*(server: DisplayServer, id: OutputId): bool =
  ## True when a surface visible on this output awaits a frame callback.
  let output = server.scene.findOutput(id)
  output != nil and server.hasPendingFrames(output)

proc setRenderer*(server: DisplayServer, renderer: Renderer) {.lameRaises.} =
  ## Installs the host's texture backend before the first client connects.
  ## Keep the context valid until `close` returns or the backend is replaced.
  ## Replacing the backend releases any cursor theme uploaded to it.
  if server.endpoint.fd < 0 or server.stepping or server.nextClient != 0:
    failWire("set the renderer before accepting clients")
  when defined(lameNativeX11):
    if server.nativeX11 != nil:
      failWire("set the renderer before enabling X11")
  server.scene.detachRenderer()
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

func cursorBounds*(server: DisplayServer): Rect =
  ## Returns the compositor-drawn cursor's clipped output bounds.
  server.scene.cursorBounds()

proc composeCursor(
    server: DisplayServer, output: DisplayOutput
): CursorOverlay {.lameRaises.} =
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if output == nil:
    failWire("display has no active output")
  if not canCompose(output.geometry.modeWidth, output.geometry.modeHeight):
    failWire("output exceeds the framebuffer size limit")
  server.scene.composeCursor(output)

proc composeCursor*(server: DisplayServer, id: OutputId): CursorOverlay {.lameRaises.} =
  ## Returns one output's cursor overlay in framebuffer pixels.
  server.composeCursor(server.requireOutput(id))

proc composeCursor*(server: DisplayServer): CursorOverlay {.lameRaises.} =
  ## Returns the primary output's cursor overlay in framebuffer pixels.
  server.composeCursor(server.scene.primaryOutput())

proc requireRenderer(server: DisplayServer) {.lameRaises.} =
  if server.endpoint.fd < 0 or server.stepping or not server.scene.renderer.enabled:
    failWire("display renderer is unavailable")

proc drawTextures(
    server: DisplayServer, output: DisplayOutput, includeCursor: bool
) {.lameRaises.} =
  server.requireRenderer()
  if output == nil:
    failWire("display has no active output")
  server.scene.drawTextures(output, includeCursor)

proc drawTextures*(server: DisplayServer, id: OutputId) {.lameRaises.} =
  ## Draws one output into the host's current render target.
  server.drawTextures(server.requireOutput(id), includeCursor = true)

proc drawTextures*(server: DisplayServer, includeCursor: bool) {.lameRaises.} =
  ## Draws the primary output, optionally including the cursor texture.
  server.drawTextures(server.scene.primaryOutput(), includeCursor)

proc drawTextures*(server: DisplayServer) {.lameRaises.} =
  ## Draws the primary output into the host's current render target.
  server.drawTextures(includeCursor = true)

proc drawCursorTexture*(server: DisplayServer) {.lameRaises.} =
  ## Adds the compositor's cursor to the current primary-output render target.
  server.requireRenderer()
  let output = server.scene.primaryOutput()
  if output == nil:
    failWire("display has no active output")
  server.scene.drawCursorTexture(output)
