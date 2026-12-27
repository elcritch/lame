## Run LAME on DRM/KMS outputs with libseat-managed display and input devices.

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
import ./kms/[cursortheme, managerconfig, renderer]
import ./waylandhelper
when defined(lameDevControl):
  import ./kms/devcontrol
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
    keysym: uint32
    baseKeysym {.importc: "base_keysym".}: uint32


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
    card, mode, socket, outputControl: string
    vncSocket, windowManagerSocket, screenshotPanelHelper: string
    clipboardManager, sessionLocker, inputMethod, captureHelper, portalGrim: string
    riverManager: string
    connectors, devices, clipboardArgs, lockerArgs, inputMethodArgs, captureArgs:
      seq[string]
    riverArgs: seq[string]
    lockOnStart, portalNative, screenCast: bool
    scale: uint32
    lockIdleSeconds: int
    when defined(lameNativeX11):
      x11Number: int

  CaptureSubmission = object
    request: OutputCaptureRequest
    withoutCursor: ShmFrame
    epoch, screen, stream, devRequest: uint64
    mirror: bool

  Scanout = object
    id: OutputId
    geometry: OutputGeometry
    logicalX, physicalX: int32
    epoch, drawnEpoch, revision, cursorRevision: uint64
    lastFrame: MonoTime
    damage: Rect
    frame: ShmFrame
    cursor: CursorOverlay
    cursorX, cursorY: cint

  OutputLayout = object
    outputs: seq[Scanout]
    primary: int

  InputState = object
    capabilities: uint32
    x, y: WireFixed
    physicalX, physicalY: int32
    modifiers: array[4, uint32]

{.push header: "kms/session.h", cdecl.}
proc createSession(
  card, connector, mode: cstring
): nil ptr Session {.importc: "lame_session_create".}

proc addConnector(
  session: ptr Session, name: cstring
): cint {.importc: "lame_session_add_connector".}

proc connected(
  session: ptr Session, slot: cuint
): cint {.importc: "lame_session_connected_at".}

proc takeFlip(
  session: ptr Session, slot: cuint
): cint {.importc: "lame_session_take_flip_at".}

proc setPointerBounds(
  session: ptr Session, width, height: uint32
) {.importc: "lame_session_set_pointer_bounds".}

proc addInput(
  session: ptr Session, path: cstring
): cint {.importc: "lame_session_add_input".}

proc startSession(
  session: ptr Session, width, height: var uint32, stopping: ptr Sig_atomic
): cint {.importc: "lame_session_start".}

proc closeSession(session: ptr Session): cint {.importc: "lame_session_close".}
proc sessionError(session: ptr Session): cstring {.importc: "lame_session_error".}
proc stepSession(session: ptr Session): cint {.importc: "lame_session_step".}
proc inputFd(session: ptr Session): cint {.importc: "lame_session_input_fd".}
proc flipFd(session: ptr Session): cint {.importc: "lame_session_flip_fd".}
proc pollTimeout(session: ptr Session): cint {.importc: "lame_session_poll_timeout".}
proc generation(session: ptr Session): cuint {.importc: "lame_session_generation".}
proc outputEpoch(
  session: ptr Session, slot: cuint
): uint64 {.importc: "lame_session_output_epoch_at".}

proc outputMode(
  session: ptr Session, slot: cuint, width, height, refreshMilliHz: var uint32
) {.importc: "lame_session_mode_at".}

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
  session: ptr Session, slot: cuint
): uint64 {.importc: "lame_session_take_lock_frame_at".}

proc canPresent(
  session: ptr Session, slot: cuint
): cint {.importc: "lame_session_can_present_at".}

proc captureAvailable(
  session: ptr Session, slot: cuint
): cint {.importc: "lame_session_capture_available_at".}

proc readCapture(
  session: ptr Session, slot: cuint, drawing: bool, pixels: ptr uint32
): cint {.importc: "lame_session_read_capture_at".}

proc presentationClock(
  session: ptr Session
): cint {.importc: "lame_session_presentation_clock".}

proc presentationPending(
  session: ptr Session, slot: cuint
): cint {.importc: "lame_session_presentation_pending_at".}

proc takePresentation(
  session: ptr Session, slot: cuint, sample: var NativePresentation
): cint {.importc: "lame_session_take_presentation_at".}

proc getRenderer(
  session: ptr Session
): nil ptr NativeRenderer {.importc: "lame_session_renderer".}

proc beginGpu(
  session: ptr Session, slot: cuint, damage: var NativeDamage, cursorX, cursorY: cint
): cint {.importc: "lame_session_begin_gpu_at".}

proc presentGpu(
  session: ptr Session, slot: cuint
): cint {.importc: "lame_session_present_gpu_at".}

proc present(
  session: ptr Session,
  slot: cuint,
  pixels: ptr uint32,
  cursorX, cursorY: cint,
  cursor: var NativeCursor,
): cint {.importc: "lame_session_present_cursor_at".}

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
  "Usage: lame-standalone --print-window-manager x11|wayland FILE\n" &
  "       lame-standalone --drm /dev/dri/card0 [--connector NAME ...] " &
  "[--mode 1920x1080[@60]] [--scale 1.5] [--output-control path] [--lock-idle-seconds N] " &
  "[--input /dev/input/eventN] [--socket path] [--x11-display NUMBER] " &
  "[--clipboard-manager absolute-path] [--clipboard-arg argument] " &
  "[--input-method absolute-path] [--input-method-arg argument] " &
  "[--session-locker absolute-path] [--locker-arg argument] [--lock-on-start] " &
  "[--capture-helper absolute-path] [--capture-arg argument] " &
  "[--screenshot-portal-native | --screenshot-portal absolute-grim-path] " &
  "[--screencast-portal] " & "[--screenshot-panel-helper absolute-path] " &
  "[--vnc-socket absolute-path] " & "[--window-manager-socket absolute-path] " &
  "[--river-window-manager absolute-path] [--river-arg argument]"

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
  when defined(lameNativeX11):
    result.x11Number = -1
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
      if value.len == 0 or '\0' in value or value in result.connectors:
        failWire("Specify a distinct name for each DRM connector.")
      result.connectors.add(value)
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
    of "--river-window-manager":
      if result.riverManager.len != 0 or value.len == 0 or value[0] != '/':
        failWire("Specify one absolute River window manager path.")
      result.riverManager = value
    of "--river-arg":
      result.riverArgs.add(value)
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
    of "--x11-display":
      when defined(lameNativeX11):
        if result.x11Number >= 0 or value.len == 0 or value.len > 5:
          failWire("Specify one X11 display number between 0 and 65535.")
        var number = 0
        for digit in value:
          if digit < '0' or digit > '9':
            failWire("Expected a numeric X11 display number.")
          number = number * 10 + ord(digit) - ord('0')
        if number > 65535:
          failWire("The X11 display number exceeds 65535.")
        result.x11Number = number
      else:
        failWire("Build with -d:lameNativeX11 to enable native X11.")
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
  if result.riverManager.len == 0 and result.riverArgs.len != 0:
    failWire("River arguments require a River window manager.")
  if result.riverManager.len != 0 and result.windowManagerSocket.len != 0:
    failWire("Choose a River window manager or a window manager socket, not both.")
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

func outputAt(layout: OutputLayout, x: int32, physical: bool): int =
  # Select the column containing x, clamping to the nearest end of the desktop.
  var best = layout.primary
  var distance = high(int64)
  for i in 0 ..< layout.outputs.len:
    let output = addr layout.outputs[i]
    if output.id != 0:
      let left = int64(if physical: output.physicalX else: output.logicalX) * 256
      let width =
        if physical: output.geometry.modeWidth else: output.geometry.logicalWidth
      let right = left + int64(width) * 256 - 1
      let delta = max(left - int64(x), int64(x) - right)
      if delta < distance:
        distance = delta
        best = i
  best

proc setLocation(
    session: ptr Session, layout: OutputLayout, input: var InputState, x, y: int32
) =
  let i = layout.outputAt(x, physical = true)
  if i >= 0:
    let output = addr layout.outputs[i]
    let left = output.physicalX * 256
    input.physicalX = clamp(x, left, left + output.geometry.modeWidth * 256 - 1)
    input.physicalY = clamp(y, 0'i32, output.geometry.modeHeight * 256 - 1)
    let (lx, ly) =
      output.geometry.logicalPointer(input.physicalX - left, input.physicalY)
    input.x = WireFixed(int32(lx) + output.logicalX * 256)
    input.y = ly
    if input.physicalX != x or input.physicalY != y:
      session.setPointerPosition(input.physicalX, input.physicalY)

proc syncPointerPosition(
    session: ptr Session,
    display: DisplayServer,
    layout: OutputLayout,
    input: var InputState,
) =
  if layout.primary >= 0 and (input.capabilities and SeatPointer) != 0:
    let pointer = display.pointerState()
    if int32(input.x) != int32(pointer.x) or int32(input.y) != int32(pointer.y):
      input.x = pointer.x
      input.y = pointer.y
      let i = layout.outputAt(int32(input.x), physical = false)
      let output = addr layout.outputs[i]
      let localX = WireFixed(int32(input.x) - output.logicalX * 256)
      let (px, py) = output.geometry.physicalPointer(localX, input.y)
      input.physicalX = px + output.physicalX * 256
      input.physicalY = py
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
    layout: OutputLayout,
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
  # Drain high-rate devices in bursts while keeping the display loop responsive.
  let deadline = getMonoTime() + initDuration(milliseconds = 2)
  for i in 0 ..< 256:
    if i > 0 and i mod 16 == 0 and getMonoTime() >= deadline:
      break
    var event = default(DeviceEvent)
    let received = session.nextEvent(event)
    received.check(session)
    if received == 0:
      break
    let index = layout.outputAt(input.physicalX, physical = true)
    let geometry =
      if index >= 0:
        layout.outputs[index].geometry
      else:
        display.outputGeometry()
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
        session.setLocation(layout, input, event.x, event.y)
        display.sendInput(InputEvent(kind: pointerEnter, x: input.x, y: input.y))
        session.syncPointerPosition(display, layout, input)
      if (added and SeatKeyboard) != 0:
        var size = 0'u32
        let fd = session.keymap(size)
        display.sendInput(
          InputEvent(kind: keyboardKeymap, format: 1, size: size, fd: fd)
        )
        display.sendInput(InputEvent(kind: keyboardEnter))
        input.modifiers = default(array[4, uint32])
    elif event.kind == motionEvent:
      session.setLocation(layout, input, event.x, event.y)
      route(
        InputEvent(kind: pointerMotion, motionTime: event.time, x: input.x, y: input.y)
      )
      session.syncPointerPosition(display, layout, input)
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
          kind: keyboardKey, time: event.time, code: event.code, state: event.state,
          keysym: event.keysym, baseKeysym: event.baseKeysym,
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

proc checkedMode(
    width, height, refresh: int
): tuple[w, h: Positive, rate: Natural] {.lameRaises.} =
  if width <= 0 or height <= 0 or refresh < 0:
    failWire("Invalid KMS output mode.")
  (w: Positive(width), h: Positive(height), rate: Natural(refresh))

proc syncOutputs(
    layout: var OutputLayout,
    session: ptr Session,
    display: DisplayServer,
    config: Configuration,
): bool {.lameRaises.} =
  var changed = false
  for i in 0 ..< layout.outputs.len:
    let slot = cuint(i)
    let epoch = session.outputEpoch(slot)
    # Keep a single-output session's published mode across VT switches and power loss.
    let attached = layout.outputs.len == 1 or session.connected(slot) != 0
    if not attached:
      if layout.outputs[i].id != 0:
        display.removeOutput(layout.outputs[i].id)
        layout.outputs[i] = Scanout()
        changed = true
    elif layout.outputs[i].id == 0 or layout.outputs[i].epoch != epoch:
      var width, height, refresh = 0'u32
      session.outputMode(slot, width, height, refresh)
      let mode = checkedMode(int(width), int(height), int(refresh))
      var id = layout.outputs[i].id
      if id == 0:
        let name =
          if layout.outputs.len > 1:
            config.connectors[i]
          else:
            "LAME-1"
        id = display.addOutput(
          mode.w, mode.h, refreshMilliHz = mode.rate, scale = config.scale, name = name
        )
        layout.outputs[i] =
          Scanout(id: id, revision: high(uint64), cursorRevision: high(uint64))
      else:
        display.configureOutput(
          id, mode.w, mode.h, layout.outputs[i].logicalX, 0, mode.rate, config.scale
        )
        display.invalidateSessionLockPresentation(id)
      layout.outputs[i].geometry = display.outputGeometry(id)
      layout.outputs[i].epoch = epoch
      changed = true
  if changed:
    layout.primary = -1
    var logicalX, physicalX, physicalHeight = 0'i32
    # Match the scene's primary-first order. A reconnected monitor joins on the right.
    for id in display.outputIds():
      for i in 0 ..< layout.outputs.len:
        if layout.outputs[i].id == id:
          let g = layout.outputs[i].geometry
          if int64(logicalX) + g.logicalWidth > high(int32) div 256 or
              int64(physicalX) + g.modeWidth > high(int32) div 256 or
              g.logicalHeight > high(int32) div 256:
            failWire("KMS desktop exceeds the pointer coordinate range.")
          if layout.primary < 0:
            layout.primary = i
          if layout.outputs[i].logicalX != logicalX:
            let mode =
              checkedMode(int(g.modeWidth), int(g.modeHeight), int(g.refreshMilliHz))
            display.configureOutput(
              id, mode.w, mode.h, logicalX, 0, mode.rate, config.scale
            )
          layout.outputs[i].logicalX = logicalX
          layout.outputs[i].physicalX = physicalX
          logicalX += g.logicalWidth
          physicalX += g.modeWidth
          physicalHeight = max(physicalHeight, g.modeHeight)
          break
    session.setPointerBounds(uint32(max(1, physicalX)), uint32(max(1, physicalHeight)))
  changed

proc canCapture(session: ptr Session, slot: cuint, width, height: uint32): bool =
  session.captureAvailable(slot) != 0 and width > 0 and height > 0 and
    width <= MaxShmDimension.uint32 and height <= MaxShmDimension.uint32 and
    uint64(width) * uint64(height) <= uint64(MaxShmFrameBytes div sizeof(uint32))

proc captureFrame(
    session: ptr Session, slot: cuint, width, height: uint32, drawing: bool
): ShmFrame =
  result = ShmFrame(
    width: int(width),
    height: int(height),
    pixels: newSeq[uint32](int(width) * int(height)),
  )
  if session.readCapture(slot, drawing, addr result.pixels[0]) < 0:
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
    enableOutput = false,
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

  var layout =
    OutputLayout(outputs: newSeq[Scanout](max(1, config.connectors.len)), primary: -1)
  discard layout.syncOutputs(session, display, config)
  when defined(lameNativeX11):
    if config.x11Number >= 0:
      display.listenX11(config.x11Number)
      echo "DISPLAY=:", config.x11Number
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
  var riverManager = WaylandHelper()
  defer:
    riverManager.terminate()
  if config.riverManager.len != 0:
    display.attachWindowManager(
      riverManager.launch(config.riverManager, socketPath, config.riverArgs)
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
  when defined(lameDevControl):
    let devEnabled = getEnv("LAME_DEV_CONTROL") == "1"
    var control = DevControl()
    defer:
      control.close()
    if devEnabled:
      control.start()
  else:
    const devEnabled = false
  let captureActive = captureConfigured or config.vncSocket.len > 0 or devEnabled
  var captureHelper = WaylandHelper()
  defer:
    captureHelper.terminate()
  if captureConfigured:
    display.setOutputCaptureAvailable(session.canCapture(0, outputWidth, outputHeight))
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
  var lastCursorBounds = Rect()
  var previousCursorRevision = high(uint64)
  var input = InputState()
  var sessionGeneration = session.generation()
  var captureEpoch = session.outputEpoch(0)
  var captureOutput = layout.outputs[0].id
  var captured = CaptureSubmission()
  template dispatchClients(timeout: cint) =
    try:
      when defined(lameLiveVnc):
        let wakeFds = [session.inputFd(), session.flipFd(), mirror.eventFd()]
      else:
        let wakeFds = [session.inputFd(), session.flipFd()]
      display.step(timeout, wakeFds)
    finally:
      session.setLock(display.sessionLocked(), display.sessionLockFrame())
      when defined(lameLiveVnc):
        mirror.setLock(display.sessionLocked())

  while volatileLoad(addr stopping) == Sig_atomic(0):
    if clipboardManager.reap():
      stderr.writeLine("Clipboard manager exited")
    if inputMethod.reap():
      stderr.writeLine("Input method exited")
    if locker.reap():
      stderr.writeLine("Session locker exited")
    if riverManager.reap():
      stderr.writeLine("River window manager exited")
    if display.windowManagerExitRequested():
      break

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
    # Wait before sampling input and completed flips. Waiting between input
    # dispatch and submission adds latency even when a frame is ready to draw.
    dispatchClients(session.pollTimeout())
    if volatileLoad(addr stopping) != Sig_atomic(0):
      break
    session.stepSession().check(session)
    let layoutChanged = layout.syncOutputs(session, display, config)
    let primary = layout.primary
    let primaryId =
      if primary >= 0:
        layout.outputs[primary].id
      else:
        0'u32
    let primarySlot = cuint(max(0, primary))
    var sample = default(Option[PresentationSample])
    for i in 0 ..< layout.outputs.len:
      let slot = cuint(i)
      let id = layout.outputs[i].id
      if id == 0:
        continue
      let flipped = session.takeFlip(slot) != 0
      if flipped:
        let now = getMonoTime()
        layout.outputs[i].lastFrame = now
        let time = (now - start).inMilliseconds and int64(high(uint32))
        display.repaint(id, uint32(time))
      when hasPortalSelector:
        if i == primary and flipped and submittedSelectorPrompt != 0 and
            captureOutput == id and captureEpoch == layout.outputs[i].epoch:
          activeSelector[].markPresented(submittedSelectorPrompt)
          submittedSelectorPrompt = 0
      if clock >= 0 or (captureActive and i == primary):
        var realized = default(Option[PresentationSample])
        var nativeSample = NativePresentation()
        if session.takePresentation(slot, nativeSample) != 0:
          realized = some(
            PresentationSample(
              seconds: nativeSample.seconds,
              sequence: nativeSample.sequence,
              nanoseconds: nativeSample.nanoseconds,
              refresh: nativeSample.refresh,
              flags: nativeSample.flags,
            )
          )
        if clock >= 0 and (realized.isSome or session.presentationPending(slot) == 0):
          display.finishPresentation(id, realized)
        if i == primary:
          sample = realized
    let nextGeneration = session.generation()
    if sessionGeneration != nextGeneration:
      sessionGeneration = nextGeneration
      display.sendInput(InputEvent(kind: seatCapabilities))
      input = InputState()
    if primary >= 0:
      let geometry = layout.outputs[primary].geometry
      outputWidth = uint32(geometry.modeWidth)
      outputHeight = uint32(geometry.modeHeight)
    if layoutChanged and primary >= 0 and (input.capabilities and SeatPointer) != 0:
      session.setLocation(layout, input, input.physicalX, input.physicalY)
      let time = (getMonoTime() - start).inMilliseconds and int64(high(uint32))
      display.sendInput(
        InputEvent(
          kind: pointerMotion, x: input.x, y: input.y, motionTime: uint32(time)
        )
      )
    let oldX = input.physicalX
    let oldY = input.physicalY
    let inputActivity =
      when hasPortalSelector:
        session.dispatchInput(display, layout, input, activeSelector)
      else:
        session.dispatchInput(display, layout, input)
    if inputActivity:
      let pointerOutput = layout.outputAt(input.physicalX, physical = true)
      if pointerOutput >= 0 and session.canPresent(cuint(pointerOutput)) != 0:
        # Give a menu one chance to commit its highlight in the cursor frame.
        if (oldX != input.physicalX or oldY != input.physicalY) and display.pointerOverPopup():
          dispatchClients(min(1.cint, session.pollTimeout()))
        else:
          when defined(lameNativeX11):
            if config.x11Number >= 0:
              display.dispatchX11PopupRedraw()
    when defined(lameWindowManager):
      manager.step(display)
    for i in 0 ..< layout.outputs.len:
      let lockedFrame = session.takeLockFrame(cuint(i))
      if lockedFrame != 0 and layout.outputs[i].id != 0:
        display.confirmSessionLock(layout.outputs[i].id, lockedFrame)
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
    session.syncPointerPosition(display, layout, input)
    let primaryEpoch = session.outputEpoch(primarySlot)
    var mirrorViewers, mirrorNeedsFrame = false
    if captureActive:
      # An output restart can keep the same dimensions but replace the scanout.
      let changed = primaryId != captureOutput or primaryEpoch != captureEpoch
      if changed:
        if captureConfigured and primaryId != 0:
          display.setOutputCaptureAvailable(primaryId, false)
        captureOutput = primaryId
        captureEpoch = primaryEpoch
        captured = CaptureSubmission()
        when hasPortalSelector:
          submittedSelectorPrompt = 0
      let available =
        primary >= 0 and session.canCapture(primarySlot, outputWidth, outputHeight)
      when defined(lameDevControl):
        var allowDev = available and not display.sessionLocked()
        when hasPortalSelector:
          allowDev = allowDev and not activeSelector[].active()
        control.step(allowDev, changed)
      if captureConfigured and primaryId != 0:
        display.setOutputCaptureAvailable(primaryId, available)
      when defined(lameLiveVnc):
        mirror.update(available, changed, int(outputWidth), int(outputHeight))
      let submissionDone = session.presentationPending(primarySlot) == 0
      when defined(lameScreenshotPortal):
        var completedScreen = 0'u64
      when defined(lameScreenCastPortal):
        var completedStream = 0'u64
      if not available:
        captured = CaptureSubmission()
      elif submissionDone:
        if sample.isSome and captured.epoch == primaryEpoch:
          when defined(lameScreenshotPortal):
            completedScreen = captured.screen
          when defined(lameScreenCastPortal):
            completedStream = captured.stream
          let screenshot = captured.request.captures(true)
          var mirrorFrame = false
          when defined(lameLiveVnc):
            mirrorFrame = captured.mirror and mirror.hasViewers()
          var withCursor = ShmFrame()
          var devFrame = false
          when defined(lameDevControl):
            devFrame = captured.devRequest != 0 and captured.devRequest == control.pending()
          if screenshot or mirrorFrame or devFrame:
            withCursor = session.captureFrame(
              primarySlot, outputWidth, outputHeight, drawing = false
            )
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
          when defined(lameDevControl):
            if devFrame:
              control.complete(move(withCursor))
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
    let cursorRevision = display.cursorRevision()
    if nativeRenderer != nil:
      var damage = display.takeSceneDamage()
      if cursorRevision != previousCursorRevision:
        let bounds = display.cursorBounds()
        damage.addDamage(lastCursorBounds)
        damage.addDamage(bounds)
        lastCursorBounds = bounds
        previousCursorRevision = cursorRevision
      for i in 0 ..< layout.outputs.len:
        if layout.outputs[i].id != 0:
          var localDamage = damage
          localDamage.x -= layout.outputs[i].logicalX
          layout.outputs[i].damage.addDamage(
            layout.outputs[i].geometry.physicalDamage(localDamage)
          )
    for i in 0 ..< layout.outputs.len:
      let slot = cuint(i)
      let output = addr layout.outputs[i]
      if output.id == 0 or session.canPresent(slot) == 0:
        continue
      let isPrimary = i == primary
      let epoch = output.epoch
      let geometry = output.geometry
      let pixelX = input.physicalX div 256 - output.physicalX
      let pixelY = input.physicalY div 256
      let visible =
        display.pointerState().visible and pixelX >= 0 and pixelY >= 0 and
        pixelX < geometry.modeWidth and pixelY < geometry.modeHeight
      let x =
        if visible:
          cint(pixelX)
        else:
          -1.cint
      let y =
        if visible:
          cint(pixelY)
        else:
          -1.cint
      let revision = display.sceneRevision()
      when hasPortalSelector:
        let selecting = activeSelector[].active()
        let showSelector = isPrimary and activeSelector[].ready()
        let selectorChanged =
          isPrimary and activeSelector[].revision != lastSelectorRevision
        var drawnPrompt = 0'u64
      else:
        const selecting = false
        const showSelector = false
        const selectorChanged = false
      let native = display.usesNativeCursor()
      let nativeX = if native: x else: -1.cint
      let nativeY = if native: y else: -1.cint
      var capture =
        if isPrimary and captureConfigured and not selecting:
          display.prepareOutputCapture()
        else:
          OutputCaptureRequest()
      var screen = 0'u64
      when defined(lameScreenshotPortal):
        if isPrimary and not selecting:
          screen = portal.screenCaptureRequest()
      var stream = 0'u64
      when defined(lameScreenCastPortal):
        if isPrimary and not selecting:
          stream = castPortal.captureRequest()
      let retainWithoutCursor = capture.captures() or screen != 0 or stream != 0
      var devRequest = 0'u64
      when defined(lameDevControl):
        if isPrimary and not selecting:
          devRequest = control.pending()
      var capturePending = retainWithoutCursor or capture.captures(true) or devRequest != 0
      if revision != output.revision or cursorRevision != output.cursorRevision or
          epoch != output.drawnEpoch or x != output.cursorX or y != output.cursorY or
          selectorChanged or display.hasPendingPresentation(output.id) or capturePending or
          (isPrimary and mirrorNeedsFrame and not selecting):
        var withoutCursor = ShmFrame()
        if nativeRenderer != nil:
          var damage = output.damage
          output.damage = Rect()
          if epoch != output.drawnEpoch or retainWithoutCursor or selectorChanged:
            damage = Rect(width: geometry.modeWidth, height: geometry.modeHeight)
          var nativeDamage = NativeDamage(
            x: int32(damage.x),
            y: int32(damage.y),
            width: int32(damage.width),
            height: int32(damage.height),
          )
          session.beginGpu(slot, nativeDamage, nativeX, nativeY).check(session)
          if nativeDamage.width > 0:
            if retainWithoutCursor:
              display.drawTextures(includeCursor = false)
              withoutCursor =
                session.captureFrame(slot, outputWidth, outputHeight, drawing = true)
              display.drawCursorTexture()
            elif showSelector:
              when hasPortalSelector:
                display.drawTextures(includeCursor = false)
                if activeSelector[].draw(renderBackend):
                  drawnPrompt = activeSelector[].prompt
                display.drawCursorTexture()
            else:
              display.drawTextures(output.id)
          session.presentGpu(slot).check(session)
        else:
          if revision != output.revision or epoch != output.drawnEpoch:
            output.frame = display.compose(output.id)
          if retainWithoutCursor:
            # KMS scans out XRGB, so the captured desktop is opaque even where
            # composition has transparent pixels.
            withoutCursor = ShmFrame(
              width: output.frame.width,
              height: output.frame.height,
              pixels: newSeq[uint32](output.frame.pixels.len),
            )
            for i in 0 ..< output.frame.pixels.len:
              withoutCursor.pixels[i] = output.frame.pixels[i] or 0xff00_0000'u32
          if cursorRevision != output.cursorRevision or epoch != output.drawnEpoch:
            output.cursor = display.composeCursor(output.id)
          let frame = output.cursor.frame
          var cursor = NativeCursor()
          if frame.pixels.len > 0:
            cursor = NativeCursor(
              pixels: addr frame.pixels[0],
              x: output.cursor.x,
              y: output.cursor.y,
              width: int32(frame.width),
              height: int32(frame.height),
            )
          var pixels = addr output.frame.pixels[0]
          when hasPortalSelector:
            var withSelector = ShmFrame()
            if showSelector:
              withSelector = display.compose(output.id)
              activeSelector[].paint(withSelector)
              pixels = addr withSelector.pixels[0]
              drawnPrompt = activeSelector[].prompt
          session.present(slot, pixels, nativeX, nativeY, cursor).check(session)
        if session.presentationPending(slot) != 0:
          when hasPortalSelector:
            if isPrimary:
              submittedSelectorPrompt = drawnPrompt
          if clock >= 0:
            display.submitPresentation(output.id)
          if retainWithoutCursor and withoutCursor.pixels.len == 0:
            display.setOutputCaptureAvailable(false)
            capture = OutputCaptureRequest()
            screen = 0
            stream = 0
            capturePending = devRequest != 0
          if capturePending or (isPrimary and mirrorViewers and not selecting):
            captured = CaptureSubmission(
              request: capture,
              withoutCursor: withoutCursor,
              epoch: epoch,
              screen: screen,
              stream: stream,
              devRequest: devRequest,
              mirror: mirrorViewers and not selecting,
            )
        output.revision = revision
        when hasPortalSelector:
          if isPrimary:
            lastSelectorRevision = activeSelector[].revision
        output.cursorRevision = cursorRevision
        output.drawnEpoch = epoch
        output.cursorX = x
        output.cursorY = y
      elif display.hasPendingFrames(output.id):
        # A client can request a frame callback without submitting damage.
        let period =
          1_000_000_000_000'i64 div max(1'i64, int64(geometry.refreshMilliHz))
        let now = getMonoTime()
        if (now - output.lastFrame).inNanoseconds >= period:
          output.lastFrame = now
          let time = (now - start).inMilliseconds and int64(high(uint32))
          display.repaint(output.id, uint32(time))

proc run() {.lameRaises.} =
  if paramCount() == 3 and paramStr(1) == "--print-window-manager":
    echo configuredManager(paramStr(2), paramStr(3))
    return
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
  var firstConnector =
    if config.connectors.len > 0:
      config.connectors[0]
    else:
      ""
  let session = createSession(
    config.card.toCString, firstConnector.toCString, config.mode.toCString
  )
  if session == nil:
    failOs(osLastError(), "create KMS session")
  var sessionOpen = true
  defer:
    if sessionOpen:
      discard session.closeSession()
  for i in 1 ..< config.connectors.len:
    var connector = config.connectors[i]
    session.addConnector(connector.toCString).check(session)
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
