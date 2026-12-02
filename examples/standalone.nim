## Run LAME on one DRM/KMS output with libseat-managed display and input devices.

when not (defined(nimony) and (defined(linux) or defined(bsd))):
  {.error: "Build this standalone example with Nimony's C backend on Linux or BSD.".}

{.feature: "assumeSync".}
{.passC: "-DLAME_GPU".}
{.compile("kms/output.c", "-Wall -Wextra").}
{.compile("kms/renderer.c", "-Wall -Wextra").}
{.compile("kms/session.c", "-Wall -Wextra").}
{.passC: "-Iexamples".}

import
  std/[
    cmdline, envvars, monotimes, options, oserrors, parseutils, strutils, syncio, times,
    volatile,
  ]
from std/posix/posix import O_RDONLY
import lame/[server, shm, wire]
import lame/private/[oscompat, posixcompat]
from lame/private/rendering import Renderer
from lame/private/scene import addDamage
import ./kms/[cursortheme, renderer]
import ./waylandhelper
when defined(lameLiveVnc):
  import ./vnc/livemirror
when defined(lameScreenshotPortal):
  import ./portal/screenshotportal
when defined(lameScreenCastPortal):
  import ./portal/screencastportal
const hasPortalSelector = defined(lameScreenshotPortal) or defined(lameScreenCastPortal)
when hasPortalSelector:
  import ./portal/screenshotselector
  type PortalSelector = ScreenshotSelector
else:
  type PortalSelector = object
when defined(lameWindowManager):
  import lame/windowmanager
include ../src/lame/private/errorpragmas

type
  Session {.importc: "struct lame_session", header: "kms/session.h".} = object

  DeviceEvent {.importc: "struct lame_input_event", header: "kms/session.h".} = object
    kind: cint
    time, capabilities, code, state: uint32
    x, y: int32
    relativeTime {.importc: "relative_time".}: uint64
    dx, dy: int32
    dxUnaccel {.importc: "dx_unaccel".}: int32
    dyUnaccel {.importc: "dy_unaccel".}: int32
    depressed, latched, locked, group: uint32
    gestureKind {.importc: "gesture_kind".}: uint32
    gesturePhase {.importc: "gesture_phase".}: uint32
    gestureFingers {.importc: "gesture_fingers".}: uint32
    gestureCancelled {.importc: "gesture_cancelled".}: uint32
    gestureScale {.importc: "gesture_scale".}: int32
    gestureRotation {.importc: "gesture_rotation".}: int32

  NativePresentation {.
    importc: "struct lame_presentation_sample", header: "kms/session.h"
  .} = object
    seconds, sequence: uint64
    nanoseconds, refresh, flags: uint32

  NativeCursor {.importc: "struct lame_cursor_overlay", header: "kms/session.h".} = object
    pixels: nil ptr uint32
    x, y, width, height: int32

  NativeDamage {.importc: "struct lame_damage", header: "kms/session.h".} = object
    x, y, width, height: int32

  Configuration = object
    card, connector, mode, socket, outputControl: string
    vncSocket, windowManagerSocket, screenshotPanelHelper: string
    clipboardManager, sessionLocker, inputMethod, captureHelper, portalGrim: string
    devices, clipboardArgs, lockerArgs, inputMethodArgs, captureArgs: seq[string]
    lockOnStart, portalNative, screenCast: bool
    scale: uint32
    lockIdleSeconds: int

  CaptureSubmission = object
    request: OutputCaptureRequest
    withoutCursor: ShmFrame
    epoch, screen, stream: uint64
    mirror: bool

  InputState = object
    capabilities: uint32
    x, y: WireFixed
    physicalX, physicalY: int32
    modifiers: array[4, uint32]

{.push header: "kms/session.h", cdecl.}
proc createSession(
  card, connector, mode: cstring
): nil ptr Session {.importc: "lame_session_create".}

proc addInput(
  session: ptr Session, path: cstring
): cint {.importc: "lame_session_add_input".}

proc startSession(
  session: ptr Session, width, height: var uint32, stopping: ptr Sig_atomic
): cint {.importc: "lame_session_start".}

proc closeSession(session: ptr Session): cint {.importc: "lame_session_close".}
proc sessionError(session: ptr Session): cstring {.importc: "lame_session_error".}
proc stepSession(session: ptr Session): cint {.importc: "lame_session_step".}
proc generation(session: ptr Session): cuint {.importc: "lame_session_generation".}
proc outputEpoch(session: ptr Session): uint64 {.importc: "lame_session_output_epoch".}
proc outputMode(
  session: ptr Session, width, height, refreshMilliHz: var uint32
) {.importc: "lame_session_mode".}

proc requestOutput(
  session: ptr Session, request: cstring
): cint {.importc: "lame_session_request_output".}

proc nextEvent(
  session: ptr Session, event: var DeviceEvent
): cint {.importc: "lame_session_event".}

proc setPointerPosition(
  session: ptr Session, x, y: int32
) {.importc: "lame_session_set_pointer_position".}

proc keymap(
  session: ptr Session, size: var uint32
): cint {.importc: "lame_session_keymap".}

proc setIdleBlank(
  session: ptr Session, blank: bool
) {.importc: "lame_session_set_idle_blank".}

proc setLock(
  session: ptr Session, locked: bool, frame: uint64
) {.importc: "lame_session_set_lock".}

proc takeLockFrame(
  session: ptr Session
): uint64 {.importc: "lame_session_take_lock_frame".}

proc canPresent(session: ptr Session): cint {.importc: "lame_session_can_present".}
proc captureAvailable(
  session: ptr Session
): cint {.importc: "lame_session_capture_available".}

proc readCapture(
  session: ptr Session, drawing: bool, pixels: ptr uint32
): cint {.importc: "lame_session_read_capture".}

proc presentationClock(
  session: ptr Session
): cint {.importc: "lame_session_presentation_clock".}

proc presentationPending(
  session: ptr Session
): cint {.importc: "lame_session_presentation_pending".}

proc takePresentation(
  session: ptr Session, sample: var NativePresentation
): cint {.importc: "lame_session_take_presentation".}

proc getRenderer(
  session: ptr Session
): nil ptr NativeRenderer {.importc: "lame_session_renderer".}

proc beginGpu(
  session: ptr Session, damage: var NativeDamage, cursorX, cursorY: cint
): cint {.importc: "lame_session_begin_gpu".}

proc presentGpu(session: ptr Session): cint {.importc: "lame_session_present_gpu".}

proc present(
  session: ptr Session,
  pixels: ptr uint32,
  cursorX, cursorY: cint,
  cursor: var NativeCursor,
): cint {.importc: "lame_session_present_cursor".}

let
  capsEvent {.importc: "LAME_CAPABILITIES".}: cint
  motionEvent {.importc: "LAME_MOTION".}: cint
  buttonEvent {.importc: "LAME_POINTER_BUTTON".}: cint
  scrollEvent {.importc: "LAME_SCROLL".}: cint
  keyEvent {.importc: "LAME_KEY".}: cint
  gestureEvent {.importc: "LAME_GESTURE".}: cint
{.pop.}

proc isCharacterDevice(mode: Mode): cint {.importc: "S_ISCHR", header: "<sys/stat.h>".}
proc statDevice(
  path: cstring, info: var Stat
): cint {.importc: "stat", header: "<sys/stat.h>".}

const usage =
  "Usage: lame-standalone --drm /dev/dri/card0 [--connector DP-3] " &
  "[--mode 1920x1080[@60]] [--scale 1.5] [--output-control path] [--lock-idle-seconds N] " &
  "[--input /dev/input/eventN] [--socket path] " &
  "[--clipboard-manager absolute-path] [--clipboard-arg argument] " &
  "[--input-method absolute-path] [--input-method-arg argument] " &
  "[--session-locker absolute-path] [--locker-arg argument] [--lock-on-start] " &
  "[--capture-helper absolute-path] [--capture-arg argument] " &
  "[--screenshot-portal-native | --screenshot-portal absolute-grim-path] " &
  "[--screencast-portal] " & "[--screenshot-panel-helper absolute-path] " &
  "[--vnc-socket absolute-path] " & "[--window-manager-socket absolute-path]"

const screenshotPortalBuild =
  "Build with -d:lameScreenshotPortal, Gio, and libpng to enable the screenshot portal."

let SIGUSR1 {.importc, header: "<signal.h>".}: cint

var stopping, reloadRequested, lockRequested: Sig_atomic
proc stop(sig: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc reload(sig: cint) {.noconv.} =
  volatileStore(addr reloadRequested, Sig_atomic(1))

proc requestLock(sig: cint) {.noconv.} =
  volatileStore(addr lockRequested, Sig_atomic(1))

proc configuration(): Configuration {.lameRaises.} =
  result = Configuration()
  var i = 1
  while i <= paramCount():
    let option = paramStr(i)
    if option == "--help" or option == "-h":
      quit usage, 0
    if option == "--lock-on-start":
      result.lockOnStart = true
      inc i
      continue
    if option == "--screenshot-portal-native":
      when defined(lameScreenshotPortal):
        if result.portalNative or result.portalGrim.len != 0:
          failWire("Specify one screenshot portal mode.")
        result.portalNative = true
      else:
        failWire(screenshotPortalBuild)
      inc i
      continue
    if option == "--screencast-portal":
      when defined(lameScreenCastPortal):
        if result.screenCast:
          failWire("Specify --screencast-portal once.")
        result.screenCast = true
      else:
        failWire(
          "Build with -d:lameScreenCastPortal, Gio, libpng, and PipeWire to enable screen sharing."
        )
      inc i
      continue
    inc i
    if i > paramCount():
      failWire(usage)
    let value = paramStr(i)
    case option
    of "--drm":
      if result.card.len != 0:
        failWire("Specify one DRM card.")
      result.card = value
    of "--connector":
      if result.connector.len != 0 or value.len == 0:
        failWire("Specify one connector name.")
      result.connector = value
    of "--mode":
      if result.mode.len != 0 or value.len == 0:
        failWire("Specify one DRM mode name.")
      result.mode = value
    of "--scale":
      var scale = 0.0
      if result.scale != 0 or value.len == 0 or parseFloat(value, scale) != value.len:
        failWire("Specify one positive output scale, for example 1.5.")
      let numerator = scale * float64(OutputScaleUnit) + 0.5
      if not (numerator >= 1.0 and numerator < float64(high(uint32)) + 1.0):
        failWire("Output scale is outside the supported range.")
      result.scale = uint32(numerator)
    of "--lock-idle-seconds":
      if result.lockIdleSeconds != 0 or value.len == 0:
        failWire("Specify one positive lock idle timeout in seconds.")
      for digit in value:
        if digit < '0' or digit > '9' or
            result.lockIdleSeconds > (int(high(int32)) - 9) div 10:
          failWire("Invalid lock idle timeout.")
        result.lockIdleSeconds = result.lockIdleSeconds * 10 + ord(digit) - ord('0')
      if result.lockIdleSeconds == 0:
        failWire("Lock idle timeout must be positive.")
    of "--output-control":
      if result.outputControl.len != 0 or value.len == 0 or '\0' in value:
        failWire("Specify one output control file.")
      result.outputControl = value
    of "--clipboard-manager":
      if result.clipboardManager.len != 0 or value.len == 0 or value[0] != '/':
        failWire("Specify one absolute clipboard manager executable path.")
      result.clipboardManager = value
    of "--clipboard-arg":
      result.clipboardArgs.add(value)
    of "--input-method":
      if result.inputMethod.len != 0 or value.len == 0 or value[0] != '/':
        failWire("Specify one absolute input method executable path.")
      result.inputMethod = value
    of "--input-method-arg":
      result.inputMethodArgs.add(value)
    of "--session-locker":
      if result.sessionLocker.len != 0 or value.len == 0 or value[0] != '/':
        failWire("Specify one absolute session locker executable path.")
      result.sessionLocker = value
    of "--locker-arg":
      result.lockerArgs.add(value)
    of "--capture-helper":
      if result.captureHelper.len != 0 or value.len == 0 or value[0] != '/':
        failWire("Specify one absolute capture helper executable path.")
      result.captureHelper = value
    of "--capture-arg":
      result.captureArgs.add(value)
    of "--vnc-socket":
      when defined(lameLiveVnc):
        if result.vncSocket.len != 0 or value.len == 0 or value[0] != '/' or
            '\0' in value:
          failWire("Specify one absolute VNC socket path.")
        result.vncSocket = value
      else:
        failWire("Build with -d:lameLiveVnc to enable --vnc-socket.")
    of "--screenshot-portal":
      when defined(lameScreenshotPortal):
        if result.portalNative or result.portalGrim.len != 0:
          failWire("Specify one screenshot portal mode.")
        if value.len == 0 or value[0] != '/':
          failWire(
            "Specify one absolute grim executable path for the screenshot portal."
          )
        result.portalGrim = value
      else:
        failWire(screenshotPortalBuild)
    of "--screenshot-panel-helper":
      when hasPortalSelector:
        if result.screenshotPanelHelper.len != 0 or value.len == 0 or value[0] != '/' or
            '\0' in value:
          failWire("Specify one absolute screenshot panel helper path.")
        result.screenshotPanelHelper = value
      else:
        failWire(
          "Build with a Screenshot or ScreenCast portal to enable the panel helper."
        )
    of "--window-manager-socket":
      when defined(lameWindowManager):
        if result.windowManagerSocket.len != 0 or value.len == 0 or value[0] != '/':
          failWire("Specify one absolute window manager socket path.")
        result.windowManagerSocket = value
      else:
        failWire(
          "Build with -d:lameWindowManager to enable the external window manager."
        )
    of "--input":
      for existing in result.devices:
        if existing == value:
          failWire("Specify each input device once.")
      result.devices.add(value)
    of "--socket":
      if result.socket.len != 0:
        failWire("Specify one Wayland socket path.")
      result.socket = value
    else:
      failWire(usage)
    inc i

  if result.captureHelper.len == 0 and result.captureArgs.len > 0:
    failWire("Specify --capture-helper when passing --capture-arg.")
  if result.card.len == 0:
    failWire(usage)
  if result.scale == 0:
    result.scale = OutputScaleUnit
  if result.clipboardManager.len == 0 and result.clipboardArgs.len != 0:
    failWire("Clipboard arguments require a clipboard manager.")
  if result.inputMethod.len == 0 and result.inputMethodArgs.len != 0:
    failWire("Input method arguments require an input method executable.")
  if result.sessionLocker.len == 0 and (
    result.lockerArgs.len != 0 or result.lockOnStart
  ):
    failWire("Locker arguments and --lock-on-start require a session locker.")
  if result.socket.len == 0:
    let runtime = getEnv("XDG_RUNTIME_DIR")
    if runtime.len == 0:
      failWire("Set XDG_RUNTIME_DIR or pass an absolute downstream socket path.")
    result.socket = runtime & "/lame-standalone"
  if result.socket[0] != '/':
    failWire("The Wayland socket path must be absolute.")

proc checkDevice(path: string, allowAbsent = false) {.lameRaises.} =
  if path.len == 0 or path[0] != '/' or '\0' in path:
    failWire("Use an absolute device path.")
  var nativePath = path
  var info = default(Stat)
  if statDevice(nativePath.toCString, info) < 0:
    let error = osLastError()
    if allowAbsent and int32(error) == ENOENT:
      return
    failOs(error, path)
  if isCharacterDevice(info.st_mode) == 0:
    failWire("Expected a character device at " & path)

proc check(status: cint, session: ptr Session) {.lameRaises.} =
  if status < 0:
    let error = osLastError()
    failOs(error, session.sessionError().fromCString)

proc syncPointerPosition(
    session: ptr Session,
    display: DisplayServer,
    geometry: OutputGeometry,
    input: var InputState,
) =
  if (input.capabilities and SeatPointer) != 0:
    let pointer = display.pointerState()
    if int32(input.x) != int32(pointer.x) or int32(input.y) != int32(pointer.y):
      input.x = pointer.x
      input.y = pointer.y
      (input.physicalX, input.physicalY) = geometry.physicalPointer(input.x, input.y)
      session.setPointerPosition(input.physicalX, input.physicalY)

proc sendGesture(
    display: DisplayServer, geometry: OutputGeometry, event: DeviceEvent
) {.lameRaises.} =
  let (dx, dy) = geometry.logicalPointer(event.dx, event.dy)
  display.sendInput InputEvent(
    kind: pointerGesture,
    gesture: GestureEvent(
      kind: GestureKind(event.gestureKind),
      phase: GesturePhase(event.gesturePhase),
      time: event.time,
      fingers: event.gestureFingers,
      dx: dx,
      dy: dy,
      scale: WireFixed(event.gestureScale),
      rotation: WireFixed(event.gestureRotation),
      cancelled: event.gestureCancelled != 0,
    ),
  )

proc dispatchInput(
    session: ptr Session,
    display: DisplayServer,
    geometry: OutputGeometry,
    input: var InputState,
    selector: nil ptr PortalSelector = nil,
): bool {.lameRaises.} =
  template route(event: InputEvent) =
    let forwarded = event
    display.sendInput(forwarded)
    when hasPortalSelector:
      if selector != nil:
        selector[].observe(forwarded)

  result = false
  for i in 0 ..< 64:
    var event = default(DeviceEvent)
    let received = session.nextEvent(event)
    received.check(session)
    if received == 0:
      break
    if event.kind != capsEvent:
      result = true
    if event.kind == capsEvent:
      if event.gestureCancelled != 0:
        display.sendGesture(geometry, event)
      display.sendInput(
        InputEvent(kind: seatCapabilities, capabilities: event.capabilities)
      )
      let added = event.capabilities and not input.capabilities
      input.capabilities = event.capabilities
      if (added and SeatPointer) != 0:
        (input.physicalX, input.physicalY) = (event.x, event.y)
        (input.x, input.y) = geometry.logicalPointer(event.x, event.y)
        display.sendInput(InputEvent(kind: pointerEnter, x: input.x, y: input.y))
        session.syncPointerPosition(display, geometry, input)
      if (added and SeatKeyboard) != 0:
        var size = 0'u32
        let fd = session.keymap(size)
        display.sendInput(
          InputEvent(kind: keyboardKeymap, format: 1, size: size, fd: fd)
        )
        display.sendInput(InputEvent(kind: keyboardEnter))
        input.modifiers = default(array[4, uint32])
    elif event.kind == motionEvent:
      (input.physicalX, input.physicalY) = (event.x, event.y)
      (input.x, input.y) = geometry.logicalPointer(event.x, event.y)
      route(
        InputEvent(kind: pointerMotion, motionTime: event.time, x: input.x, y: input.y)
      )
      session.syncPointerPosition(display, geometry, input)
      if event.relativeTime != 0:
        let (dx, dy) = geometry.logicalPointer(event.dx, event.dy)
        let (dxUnaccel, dyUnaccel) =
          geometry.logicalPointer(event.dxUnaccel, event.dyUnaccel)
        display.sendInput InputEvent(
          kind: pointerRelativeMotion,
          motionUsec: event.relativeTime,
          dx: dx,
          dy: dy,
          dxUnaccel: dxUnaccel,
          dyUnaccel: dyUnaccel,
        )
    elif event.kind == buttonEvent:
      route(
        InputEvent(
          kind: pointerButton, time: event.time, code: event.code, state: event.state
        )
      )
    elif event.kind == scrollEvent:
      let (x, y) = geometry.logicalPointer(event.x, event.y)
      if int32(x) != 0:
        display.sendInput(
          InputEvent(kind: pointerAxis, axisTime: event.time, axis: 1, value: x)
        )
      if int32(y) != 0:
        display.sendInput(
          InputEvent(kind: pointerAxis, axisTime: event.time, axis: 0, value: y)
        )
    elif event.kind == gestureEvent:
      display.sendGesture(geometry, event)
    elif event.kind == keyEvent:
      route(
        InputEvent(
          kind: keyboardKey, time: event.time, code: event.code, state: event.state
        )
      )
      let modifiers = [event.depressed, event.latched, event.locked, event.group]
      if modifiers != input.modifiers:
        input.modifiers = modifiers
        display.sendInput(
          InputEvent(
            kind: keyboardModifiers,
            depressed: event.depressed,
            latched: event.latched,
            locked: event.locked,
            group: event.group,
          )
        )

proc reloadOutput(session: ptr Session, path: string) {.lameRaises.} =
  # Signal handlers only set a flag. Keep the read bounded in the display loop.
  var controlPath = path
  let fd = posixcompat.open(controlPath.toCString, O_RDONLY or O_NONBLOCK or O_CLOEXEC)
  if fd < 0:
    stderr.writeLine("Could not open KMS output control file " & path)
    return
  defer:
    discard posixcompat.close(fd)
  var info = default(Stat)
  if fstat(fd, info) < 0 or not S_ISREG(info.st_mode):
    stderr.writeLine("KMS output control requires a regular file at " & path)
    return
  var bytes = default(array[65, char])
  let count = pread(fd, addr bytes[0], bytes.len, Off(0))
  if count <= 0 or count == bytes.len:
    stderr.writeLine("KMS output control expects a single short command")
    return
  var text = newString(count)
  for i in 0 ..< count:
    text[i] = bytes[i]
  var request = text.strip()
  if request.len == 0 or '\0' in request or '\n' in request:
    stderr.writeLine("KMS output control expects a mode name, off, or on")
    return
  if session.requestOutput(request.toCString) < 0:
    stderr.writeLine("Could not queue KMS output request: " & osErrorMsg(osLastError()))

func clampCoordinate(value: int32, dimension: uint32): int32 =
  clamp(value, 0'i32, int32(dimension) * 256 - 1)

proc applyOutputMode(
    display: DisplayServer, width, height, refreshMilliHz: uint32
) {.lameRaises.} =
  let w = int(width)
  let h = int(height)
  let refresh = int(refreshMilliHz)
  if w <= 0 or h <= 0 or refresh < 0:
    failWire("Invalid KMS output mode.")
  display.setOutputMode(w, h, refresh)

proc canCapture(session: ptr Session, width, height: uint32): bool =
  session.captureAvailable() != 0 and width > 0 and height > 0 and
    width <= MaxShmDimension.uint32 and height <= MaxShmDimension.uint32 and
    uint64(width) * uint64(height) <= uint64(MaxShmFrameBytes div sizeof(uint32))

proc captureFrame(
    session: ptr Session, width, height: uint32, drawing: bool
): ShmFrame =
  result = ShmFrame(
    width: int(width),
    height: int(height),
    pixels: newSeq[uint32](int(width) * int(height)),
  )
  if session.readCapture(drawing, addr result.pixels[0]) < 0:
    result = ShmFrame()

proc serve(session: ptr Session, config: Configuration) {.lameRaises.} =
  let socketPath = config.socket
  var outputWidth = 0'u32
  var outputHeight = 0'u32
  let started = session.startSession(outputWidth, outputHeight, addr stopping)
  if started < 0 and volatileLoad(addr stopping) != Sig_atomic(0):
    return
  started.check(session)
  let width = int(outputWidth)
  let height = int(outputHeight)
  if width <= 0 or height <= 0:
    failWire("Invalid KMS output dimensions.")
  let display = newDisplayServer(
    socketPath,
    width,
    height,
    experimentalXdgShell = true,
    enableInput = true,
    manageWindows = true,
    outputScale = config.scale,
  )
  defer:
    display.close()
  when defined(lameWindowManager):
    let manager: WindowManagerHost =
      if config.windowManagerSocket.len == 0:
        nil
      else:
        openWindowManager(config.windowManagerSocket)
    defer:
      manager.close()
  display.enableRelativePointer()
  display.enablePointerGestures()
  display.enableIdleNotifications()
  display.setIdleInhibitAvailable(true)
  display.enablePointerConstraints()

  let clock = session.presentationClock()
  if clock >= 0:
    display.setPresentationClock(uint32(clock))

  let nativeRenderer = session.getRenderer()
  var renderBackend = Renderer()
  if nativeRenderer != nil:
    renderBackend = nativeRenderer.backend()
    display.setRenderer(renderBackend)
  display.setCursorTheme(loadCursorTheme(useBuiltIn = config.scale != OutputScaleUnit))

  var refreshMilliHz = 0'u32
  session.outputMode(outputWidth, outputHeight, refreshMilliHz)
  display.applyOutputMode(outputWidth, outputHeight, refreshMilliHz)
  var clipboardManager = WaylandHelper()
  defer:
    clipboardManager.terminate()
  if config.clipboardManager.len != 0:
    display.attachClipboardManager(
      clipboardManager.launch(config.clipboardManager, socketPath, config.clipboardArgs)
    )
  var inputMethod = WaylandHelper()
  defer:
    inputMethod.terminate()
  if config.inputMethod.len != 0:
    display.attachInputMethod(
      inputMethod.launch(config.inputMethod, socketPath, config.inputMethodArgs)
    )
  var locker = WaylandHelper()
  defer:
    locker.terminate()
  if config.lockOnStart:
    display.attachSessionLocker(
      locker.launch(config.sessionLocker, socketPath, config.lockerArgs)
    )
  let captureConfigured =
    config.captureHelper.len > 0 or config.portalNative or config.portalGrim.len > 0 or
    config.screenCast
  let captureActive = captureConfigured or config.vncSocket.len > 0
  var captureHelper = WaylandHelper()
  defer:
    captureHelper.terminate()
  if captureConfigured:
    display.setOutputCaptureAvailable(session.canCapture(outputWidth, outputHeight))
  if config.captureHelper.len > 0:
    display.attachOutputCapturePeer(
      captureHelper.launch(config.captureHelper, socketPath, config.captureArgs)
    )
  when defined(lameScreenshotPortal):
    var portal = ScreenshotPortal()
    let activeSelector = addr portal.selector

    defer:
      portal.close()
    if config.portalNative:
      portal.start(interactive = true, panelHelper = config.screenshotPanelHelper)
    elif config.portalGrim.len > 0:
      portal.start(
        config.portalGrim,
        socketPath,
        interactive = true,
        panelHelper = config.screenshotPanelHelper,
      )
  elif defined(lameScreenCastPortal):
    var selector = ScreenshotSelector()
    let activeSelector = addr selector
  when hasPortalSelector:
    var lastSelectorRevision = 0'u64
    var submittedSelectorPrompt = 0'u64
  when defined(lameScreenCastPortal):
    var castPortal = ScreenCastPortal()
    defer:
      castPortal.close(activeSelector[])
    if config.screenCast:
      when defined(lameScreenshotPortal):
        castPortal.start(
          config.screenshotPanelHelper, portal.busConnection(), portal.busContext()
        )
      else:
        castPortal.start(config.screenshotPanelHelper)
  when defined(lameLiveVnc):
    var mirror = LiveMirror()
    defer:
      mirror.close()
    if config.vncSocket.len > 0:
      mirror.start(config.vncSocket, int(outputWidth), int(outputHeight))
      echo "RFB_SOCKET=", config.vncSocket
  echo "WAYLAND_DISPLAY=", socketPath
  stdout.flushFile()
  let start = getMonoTime()
  var lastActivity = start
  var idleTimerActive = false
  var lastFrame = start
  var cachedFrame = ShmFrame()
  var cursorOverlay = CursorOverlay()
  var lastCursorBounds = Rect()
  var lastCursorRevision = high(uint64)
  var lastRevision = high(uint64)
  var lastEpoch = 0'u64
  var lastLockEpoch = session.outputEpoch()
  let lockOutput = display.outputIds()[0]
  var lastX, lastY = -1.cint
  var input = InputState()
  var sessionGeneration = session.generation()
  var captureEpoch = session.outputEpoch()
  var captured = CaptureSubmission()
  while volatileLoad(addr stopping) == Sig_atomic(0):
    if clipboardManager.reap():
      stderr.writeLine("Clipboard manager exited")
    if inputMethod.reap():
      stderr.writeLine("Input method exited")
    if locker.reap():
      stderr.writeLine("Session locker exited")
    if captureHelper.reap():
      stderr.writeLine("Capture helper exited")
    if volatileLoad(addr lockRequested) != Sig_atomic(0):
      volatileStore(addr lockRequested, Sig_atomic(0))
      if not locker.running():
        try:
          display.attachSessionLocker(
            locker.launch(config.sessionLocker, socketPath, config.lockerArgs)
          )
        except LameError as err:
          locker.terminate()
          stderr.writeLine(err.msg)
    if volatileLoad(addr reloadRequested) != Sig_atomic(0):
      volatileStore(addr reloadRequested, Sig_atomic(0))
      session.reloadOutput(config.outputControl)
    let presented = session.stepSession()
    presented.check(session)
    when hasPortalSelector:
      if presented > 0 and submittedSelectorPrompt != 0:
        activeSelector[].markPresented(submittedSelectorPrompt)
        submittedSelectorPrompt = 0
    var sample = default(Option[PresentationSample])
    if clock >= 0 or captureActive:
      var nativeSample = NativePresentation()
      if session.takePresentation(nativeSample) != 0:
        sample = some(
          PresentationSample(
            seconds: nativeSample.seconds,
            sequence: nativeSample.sequence,
            nanoseconds: nativeSample.nanoseconds,
            refresh: nativeSample.refresh,
            flags: nativeSample.flags,
          )
        )
      if clock >= 0 and (sample.isSome or session.presentationPending() == 0):
        display.finishPresentation(sample)
    let nextGeneration = session.generation()
    if sessionGeneration != nextGeneration:
      sessionGeneration = nextGeneration
      display.sendInput(InputEvent(kind: seatCapabilities))
      input = InputState()
    var width = 0'u32
    var height = 0'u32
    var refresh = 0'u32
    session.outputMode(width, height, refresh)
    if width != outputWidth or height != outputHeight or refresh != refreshMilliHz:
      display.applyOutputMode(width, height, refresh)
      outputWidth = width
      outputHeight = height
      refreshMilliHz = refresh
      if (input.capabilities and SeatPointer) != 0:
        input.physicalX = clampCoordinate(input.physicalX, width)
        input.physicalY = clampCoordinate(input.physicalY, height)
        (input.x, input.y) =
          display.outputGeometry().logicalPointer(input.physicalX, input.physicalY)
        let time = (getMonoTime() - start).inMilliseconds and int64(high(uint32))
        display.sendInput(
          InputEvent(
            kind: pointerMotion, x: input.x, y: input.y, motionTime: uint32(time)
          )
        )
    let geometry = display.outputGeometry()
    let inputActivity =
      when hasPortalSelector:
        session.dispatchInput(display, geometry, input, activeSelector)
      else:
        session.dispatchInput(display, geometry, input)
    if presented > 0:
      lastFrame = getMonoTime()
      let time = (lastFrame - start).inMilliseconds and int64(high(uint32))
      display.repaint(uint32(time))
    let lockEpoch = session.outputEpoch()
    if lockEpoch != lastLockEpoch:
      lastLockEpoch = lockEpoch
      display.invalidateSessionLockPresentation(lockOutput)
    try:
      when defined(lameLiveVnc):
        display.step(8, wakeFd = mirror.eventFd())
      else:
        display.step(8)
    finally:
      session.setLock(display.sessionLocked(), display.sessionLockFrame())
      when defined(lameLiveVnc):
        mirror.setLock(display.sessionLocked())
    when defined(lameWindowManager):
      manager.step(display)
    let lockedFrame = session.takeLockFrame()
    if lockedFrame != 0:
      display.confirmSessionLock(lockOutput, lockedFrame)
      session.setLock(display.sessionLocked(), display.sessionLockFrame())
    let allowBlank =
      config.lockIdleSeconds > 0 and display.sessionLockConfirmed() and
      not display.idleInhibited()
    let now = getMonoTime()
    if not idleTimerActive or inputActivity or not allowBlank:
      lastActivity = now
    idleTimerActive = allowBlank
    session.setIdleBlank(
      allowBlank and (now - lastActivity).inSeconds >= int64(config.lockIdleSeconds)
    )
    session.syncPointerPosition(display, geometry, input)
    let epoch = session.outputEpoch()
    var mirrorViewers, mirrorNeedsFrame = false
    if captureActive:
      # An output restart can keep the same dimensions but replace the scanout.
      let changed = epoch != captureEpoch
      if changed:
        if captureConfigured:
          display.setOutputCaptureAvailable(false)
        captureEpoch = epoch
        captured = CaptureSubmission()
      let available = session.canCapture(outputWidth, outputHeight)
      if captureConfigured:
        display.setOutputCaptureAvailable(available)
      when defined(lameLiveVnc):
        mirror.update(available, changed, int(outputWidth), int(outputHeight))
      let submissionDone = session.presentationPending() == 0
      when defined(lameScreenshotPortal):
        var completedScreen = 0'u64
      when defined(lameScreenCastPortal):
        var completedStream = 0'u64
      if not available:
        captured = CaptureSubmission()
      elif submissionDone:
        if sample.isSome and captured.epoch == epoch:
          when defined(lameScreenshotPortal):
            completedScreen = captured.screen
          when defined(lameScreenCastPortal):
            completedStream = captured.stream
          let screenshot = captured.request.captures(true)
          var mirrorFrame = false
          when defined(lameLiveVnc):
            mirrorFrame = captured.mirror and mirror.hasViewers()
          var withCursor = ShmFrame()
          if screenshot or mirrorFrame:
            withCursor =
              session.captureFrame(outputWidth, outputHeight, drawing = false)
          if captureConfigured:
            if screenshot and withCursor.pixels.len == 0:
              display.setOutputCaptureAvailable(false)
            else:
              display.finishOutputCapture(
                captured.request,
                sample.get(),
                withoutCursor = captured.withoutCursor,
                withCursor = withCursor,
              )
          when defined(lameLiveVnc):
            if mirrorFrame:
              mirror.publish(withCursor)
      when defined(lameScreenshotPortal):
        portal.step(
          display, available and not changed, completedScreen, captured.withoutCursor
        )
      when defined(lameScreenCastPortal):
        castPortal.step(
          display,
          activeSelector[],
          available and not changed,
          completedStream,
          captured.withoutCursor,
        )
      if submissionDone:
        captured = CaptureSubmission()
      when defined(lameLiveVnc):
        # Service RFB only after the lock state and completed scanout agree.
        mirror.dispatch()
        mirrorViewers = available and mirror.hasViewers()
        mirrorNeedsFrame = mirrorViewers and mirror.needsFrame()
    if session.canPresent() != 0:
      let visible = display.pointerState().visible
      let x =
        if visible:
          cint(input.physicalX div 256)
        else:
          -1.cint
      let y =
        if visible:
          cint(input.physicalY div 256)
        else:
          -1.cint
      let revision = display.sceneRevision()
      let cursorRevision = display.cursorRevision()
      when hasPortalSelector:
        let selecting = activeSelector[].active()
        let showSelector = activeSelector[].ready()
        let selectorChanged = activeSelector[].revision != lastSelectorRevision
        var drawnPrompt = 0'u64
      else:
        const selecting = false
        const showSelector = false
        const selectorChanged = false
      let native = display.usesNativeCursor()
      let nativeX = if native: x else: -1.cint
      let nativeY = if native: y else: -1.cint
      var capture =
        if captureConfigured and not selecting:
          display.prepareOutputCapture()
        else:
          OutputCaptureRequest()
      var screen = 0'u64
      when defined(lameScreenshotPortal):
        if not selecting:
          screen = portal.screenCaptureRequest()
      var stream = 0'u64
      when defined(lameScreenCastPortal):
        if not selecting:
          stream = castPortal.captureRequest()
      let retainWithoutCursor = capture.captures() or screen != 0 or stream != 0
      var capturePending = retainWithoutCursor or capture.captures(true)
      if revision != lastRevision or cursorRevision != lastCursorRevision or
          epoch != lastEpoch or x != lastX or y != lastY or selectorChanged or
          display.hasPendingPresentation() or capturePending or
          (mirrorNeedsFrame and not selecting):
        var withoutCursor = ShmFrame()
        if nativeRenderer != nil:
          var damage = display.takeSceneDamage()
          if cursorRevision != lastCursorRevision:
            let bounds = display.cursorBounds()
            damage.addDamage(lastCursorBounds)
            damage.addDamage(bounds)
            lastCursorBounds = bounds
          damage = geometry.physicalDamage(damage)
          if epoch != lastEpoch or retainWithoutCursor or selectorChanged:
            damage = Rect(width: int64(outputWidth), height: int64(outputHeight))
          var nativeDamage = NativeDamage(
            x: int32(damage.x),
            y: int32(damage.y),
            width: int32(damage.width),
            height: int32(damage.height),
          )
          session.beginGpu(nativeDamage, nativeX, nativeY).check(session)
          if nativeDamage.width > 0:
            if retainWithoutCursor:
              display.drawTextures(includeCursor = false)
              withoutCursor =
                session.captureFrame(outputWidth, outputHeight, drawing = true)
              display.drawCursorTexture()
            elif showSelector:
              when hasPortalSelector:
                display.drawTextures(includeCursor = false)
                if activeSelector[].draw(renderBackend):
                  drawnPrompt = activeSelector[].prompt
                display.drawCursorTexture()
            else:
              display.drawTextures()
          session.presentGpu().check(session)
        else:
          if revision != lastRevision:
            cachedFrame = display.compose()
          if retainWithoutCursor:
            # KMS scans out XRGB, so the captured desktop is opaque even where
            # composition has transparent pixels.
            withoutCursor = ShmFrame(
              width: cachedFrame.width,
              height: cachedFrame.height,
              pixels: newSeq[uint32](cachedFrame.pixels.len),
            )
            for i in 0 ..< cachedFrame.pixels.len:
              withoutCursor.pixels[i] = cachedFrame.pixels[i] or 0xff00_0000'u32
          if cursorRevision != lastCursorRevision:
            cursorOverlay = display.composeCursor()
          let frame = cursorOverlay.frame
          var cursor = NativeCursor()
          if frame.pixels.len > 0:
            cursor = NativeCursor(
              pixels: addr frame.pixels[0],
              x: cursorOverlay.x,
              y: cursorOverlay.y,
              width: int32(frame.width),
              height: int32(frame.height),
            )
          var pixels = addr cachedFrame.pixels[0]
          when hasPortalSelector:
            var withSelector = ShmFrame()
            if showSelector:
              withSelector = display.compose()
              activeSelector[].paint(withSelector)
              pixels = addr withSelector.pixels[0]
              drawnPrompt = activeSelector[].prompt
          session.present(pixels, nativeX, nativeY, cursor).check(session)
        if session.presentationPending() != 0:
          when hasPortalSelector:
            submittedSelectorPrompt = drawnPrompt
          if clock >= 0:
            display.submitPresentation()
          if retainWithoutCursor and withoutCursor.pixels.len == 0:
            display.setOutputCaptureAvailable(false)
            capture = OutputCaptureRequest()
            screen = 0
            stream = 0
            capturePending = false
          if capturePending or (mirrorViewers and not selecting):
            captured = CaptureSubmission(
              request: capture,
              withoutCursor: withoutCursor,
              epoch: epoch,
              screen: screen,
              stream: stream,
              mirror: mirrorViewers and not selecting,
            )
        lastRevision = revision
        when hasPortalSelector:
          lastSelectorRevision = activeSelector[].revision
        lastCursorRevision = cursorRevision
        lastEpoch = epoch
        lastX = x
        lastY = y
      elif display.hasPendingFrames():
        # A client can request a frame callback without submitting damage.
        let period = 1_000_000_000_000'i64 div max(1'i64, int64(refreshMilliHz))
        let now = getMonoTime()
        if (now - lastFrame).inNanoseconds >= period:
          lastFrame = now
          let time = (now - start).inMilliseconds and int64(high(uint32))
          display.repaint(uint32(time))

proc run() {.lameRaises.} =
  var config = configuration()
  checkDevice(config.card)
  for path in config.devices:
    checkDevice(path, allowAbsent = true)
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  if config.outputControl.len != 0:
    discard signal(SIGHUP, reload)
  if config.sessionLocker.len != 0:
    discard signal(SIGUSR1, requestLock)
  let session = createSession(
    config.card.toCString, config.connector.toCString, config.mode.toCString
  )
  if session == nil:
    failOs(osLastError(), "create KMS session")
  var sessionOpen = true
  defer:
    if sessionOpen:
      discard session.closeSession()
  for path in config.devices:
    var nativePath = path
    session.addInput(nativePath.toCString).check(session)

  session.serve(config)
  let closed = session.closeSession()
  sessionOpen = false
  if closed < 0:
    failOs(osLastError(), "close KMS session")

try:
  run()
except LameError as err:
  quit err.msg, 1
