## Run LAME on one DRM/KMS output with libseat-managed display and input devices.

when not (defined(nimony) and (defined(linux) or defined(bsd))):
  {.error: "Build this standalone example with Nimony's C backend on Linux or BSD.".}

{.feature: "assumeSync".}
{.compile("kms/output.c", "-Wall -Wextra").}
{.compile("kms/session.c", "-Wall -Wextra").}
{.passC: "-Iexamples".}

import std/[cmdline, envvars, monotimes, oserrors, syncio, times, volatile]
import lame/[server, wire]
import lame/private/[oscompat, posixcompat]
include ../src/lame/private/errorpragmas

type
  Session {.importc: "struct lame_session", header: "kms/session.h".} = object

  DeviceEvent {.importc: "struct lame_input_event", header: "kms/session.h".} = object
    kind: cint
    time, capabilities, code, state: uint32
    x, y: int32
    depressed, latched, locked, group: uint32

  Configuration = object
    card, connector, mode, socket: string
    devices: seq[string]

  InputState = object
    capabilities: uint32
    x, y: WireFixed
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
proc nextEvent(
  session: ptr Session, event: var DeviceEvent
): cint {.importc: "lame_session_event".}

proc keymap(
  session: ptr Session, size: var uint32
): cint {.importc: "lame_session_keymap".}

proc canPresent(session: ptr Session): cint {.importc: "lame_session_can_present".}
proc present(
  session: ptr Session, pixels: ptr uint32, cursorX, cursorY: cint
): cint {.importc: "lame_session_present".}

let
  capsEvent {.importc: "LAME_CAPABILITIES".}: cint
  motionEvent {.importc: "LAME_MOTION".}: cint
  buttonEvent {.importc: "LAME_POINTER_BUTTON".}: cint
  scrollEvent {.importc: "LAME_SCROLL".}: cint
  keyEvent {.importc: "LAME_KEY".}: cint
{.pop.}

proc isCharacterDevice(mode: Mode): cint {.importc: "S_ISCHR", header: "<sys/stat.h>".}
proc statDevice(
  path: cstring, info: var Stat
): cint {.importc: "stat", header: "<sys/stat.h>".}

const usage =
  "Usage: lame-standalone --drm /dev/dri/card0 [--connector DP-3] " &
  "[--mode 1920x1080[@60]] [--input /dev/input/eventN] [--socket path]"

var stopping: Sig_atomic
proc stop(sig: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc configuration(): Configuration {.lameRaises.} =
  result = Configuration()
  var i = 1
  while i <= paramCount():
    let option = paramStr(i)
    if option == "--help" or option == "-h":
      quit usage, 0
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

  if result.card.len == 0:
    failWire(usage)
  if result.socket.len == 0:
    let runtime = getEnv("XDG_RUNTIME_DIR")
    if runtime.len == 0:
      failWire("Set XDG_RUNTIME_DIR or pass an absolute downstream socket path.")
    result.socket = runtime & "/lame-standalone"
  if result.socket[0] != '/':
    failWire("The Wayland socket path must be absolute.")

proc checkDevice(path: string) {.lameRaises.} =
  if path.len == 0 or path[0] != '/' or '\0' in path:
    failWire("Use an absolute device path.")
  var nativePath = path
  var info = default(Stat)
  if statDevice(nativePath.toCString, info) < 0:
    failOs(osLastError(), path)
  if isCharacterDevice(info.st_mode) == 0:
    failWire("Expected a character device at " & path)

proc check(status: cint, session: ptr Session) {.lameRaises.} =
  if status < 0:
    let error = osLastError()
    failOs(error, session.sessionError().fromCString)

proc dispatchInput(
    session: ptr Session, display: DisplayServer, input: var InputState
) {.lameRaises.} =
  for i in 0 ..< 64:
    var event = default(DeviceEvent)
    let received = session.nextEvent(event)
    received.check(session)
    if received == 0:
      break
    if event.kind == capsEvent:
      display.sendInput(
        InputEvent(kind: seatCapabilities, capabilities: event.capabilities)
      )
      let added = event.capabilities and not input.capabilities
      input.capabilities = event.capabilities
      if (added and SeatPointer) != 0:
        input.x = WireFixed(event.x)
        input.y = WireFixed(event.y)
        display.sendInput(InputEvent(kind: pointerEnter, x: input.x, y: input.y))
      if (added and SeatKeyboard) != 0:
        var size = 0'u32
        let fd = session.keymap(size)
        display.sendInput(
          InputEvent(kind: keyboardKeymap, format: 1, size: size, fd: fd)
        )
        display.sendInput(InputEvent(kind: keyboardEnter))
        input.modifiers = default(array[4, uint32])
    elif event.kind == motionEvent:
      input.x = WireFixed(event.x)
      input.y = WireFixed(event.y)
      display.sendInput(
        InputEvent(kind: pointerMotion, motionTime: event.time, x: input.x, y: input.y)
      )
    elif event.kind == buttonEvent:
      display.sendInput(
        InputEvent(
          kind: pointerButton, time: event.time, code: event.code, state: event.state
        )
      )
    elif event.kind == scrollEvent:
      if event.x != 0:
        display.sendInput(
          InputEvent(
            kind: pointerAxis, axisTime: event.time, axis: 1, value: WireFixed(event.x)
          )
        )
      if event.y != 0:
        display.sendInput(
          InputEvent(
            kind: pointerAxis, axisTime: event.time, axis: 0, value: WireFixed(event.y)
          )
        )
    elif event.kind == keyEvent:
      display.sendInput(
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

proc serve(session: ptr Session, socketPath: string) {.lameRaises.} =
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
  )
  defer:
    display.close()

  echo "WAYLAND_DISPLAY=", socketPath
  stdout.flushFile()
  let start = getMonoTime()
  var input = InputState()
  var sessionGeneration = session.generation()
  while volatileLoad(addr stopping) == Sig_atomic(0):
    let presented = session.stepSession()
    presented.check(session)
    let nextGeneration = session.generation()
    if sessionGeneration != nextGeneration:
      sessionGeneration = nextGeneration
      display.sendInput(InputEvent(kind: seatCapabilities))
      input = InputState()
    session.dispatchInput(display, input)
    if presented > 0:
      let time = (getMonoTime() - start).inMilliseconds and int64(high(uint32))
      display.repaint(uint32(time))
    display.step(8)
    if session.canPresent() != 0:
      let frame = display.compose()
      let visible = (input.capabilities and SeatPointer) != 0
      let x =
        if visible:
          cint(int32(input.x) div 256)
        else:
          -1.cint
      let y =
        if visible:
          cint(int32(input.y) div 256)
        else:
          -1.cint
      session.present(addr frame.pixels[0], x, y).check(session)

proc run() {.lameRaises.} =
  var config = configuration()
  checkDevice(config.card)
  for path in config.devices:
    checkDevice(path)
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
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

  session.serve(config.socket)
  let closed = session.closeSession()
  sessionOpen = false
  if closed < 0:
    failOs(osLastError(), "close KMS session")

try:
  run()
except LameError as err:
  quit err.msg, 1
