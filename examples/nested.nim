## Run LAME inside an existing Wayland compositor with a private client socket.

{.feature: "assumeSync".}
{.feature: "autoclosures".}

import std/[cmdline, envvars, monotimes, syncio, times, volatile]
import lame/[server, waylandwindow, wire]
import lame/private/posixcompat
include ../src/lame/private/errorpragmas

const
  width = 640
  height = 480

var stopping: Sig_atomic
proc stop(sig: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc downstreamPath(): string {.lameRaises.} =
  case paramCount()
  of 0:
    let runtime = getEnv("XDG_RUNTIME_DIR")
    if runtime.len == 0:
      failWire("Set XDG_RUNTIME_DIR or pass an absolute downstream socket path.")
    result = runtime & "/lame-nested"
  of 1:
    result = paramStr(1)
  else:
    failWire("Usage: lame-nested [absolute-downstream-socket-path]")

func scaleCoordinate(position: WireFixed, source, destination: int): WireFixed =
  let numerator = int64(int32(position)) * int64(destination)
  let rounding =
    if numerator < 0:
      int64(source - 1)
    else:
      0'i64
  let scaled = (numerator - rounding) div int64(source)
  WireFixed(int32(clamp(scaled, int64(low(int32)), int64(high(int32)))))

proc run() {.lameRaises.} =
  let path = downstreamPath()
  let display = newDisplayServer(
    path,
    width,
    height,
    experimentalXdgShell = true,
    enableInput = true,
    manageWindows = true,
  )
  defer:
    display.close()
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  let window = openWaylandWindow(
    width,
    height,
    "LAME nested display",
    "org.lame.nested",
    onInput = proc(event: InputEvent, hostWidth, hostHeight: int) {.lameRaises.} =
      var routed = event
      case event.kind
      of pointerEnter, pointerMotion:
        routed.x = scaleCoordinate(event.x, hostWidth, width)
        routed.y = scaleCoordinate(event.y, hostHeight, height)
      of pointerAxis:
        if event.axis == 0:
          routed.value = scaleCoordinate(event.value, hostHeight, height)
        else:
          routed.value = scaleCoordinate(event.value, hostWidth, width)
      of pointerRelativeMotion:
        routed.dx = scaleCoordinate(event.dx, hostWidth, width)
        routed.dy = scaleCoordinate(event.dy, hostHeight, height)
        routed.dxUnaccel = scaleCoordinate(event.dxUnaccel, hostWidth, width)
        routed.dyUnaccel = scaleCoordinate(event.dyUnaccel, hostHeight, height)
      of pointerGesture:
        if event.gesture.phase == gestureUpdate:
          routed.gesture.dx = scaleCoordinate(event.gesture.dx, hostWidth, width)
          routed.gesture.dy = scaleCoordinate(event.gesture.dy, hostHeight, height)
      else:
        discard
      display.sendInput(routed),
    onTextInput = proc(batch: TextInputBatch) {.lameRaises.} =
      display.sendTextInput(batch),
  )
  defer:
    window.close()
  if window.supportsRelativePointer():
    display.enableRelativePointer()
  let gesturesVersion = window.pointerGesturesVersion()
  if gesturesVersion != 0:
    display.enablePointerGestures(gesturesVersion)
  display.enableIdleNotifications()
  display.enableCursorForwarding(window.supportedCursorShapes())
  echo "WAYLAND_DISPLAY=", path
  stdout.flushFile()

  let start = getMonoTime()
  while volatileLoad(addr stopping) == Sig_atomic(0) and not window.closed:
    window.dispatch(16)
    display.setIdleInhibitAvailable(window.supportsIdleInhibit())
    display.setTextInputAvailable(window.supportsTextInput())
    display.step(0)
    window.setIdleInhibited(display.idleInhibited())
    window.setTextInput(display.textInputUpdate(), width, height)
    window.setCursorShape(display.cursorShape())
    if window.canPresent() and window.present(display.compose(includeCursor = true)):
      let time = (getMonoTime() - start).inMilliseconds and int64(high(uint32))
      display.repaint(uint32(time))

try:
  run()
except LameError as error:
  quit error.msg, 1
