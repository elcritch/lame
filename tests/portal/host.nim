## A virtual presenter for the portal integration tests.

import std/[cmdline, files, monotimes, os, paths, strutils, syncio, volatile]
import lame/[server, shm, transport, wire]
import lame/private/posixcompat
import ../../examples/portal/screenshotportal
when defined(lameScreenCastPortal):
  import ../../examples/portal/screencastportal
import ../fixtures/localclient
from ../fixtures/nimonyposix import socketpair
include ../../src/lame/private/errorpragmas

{.feature: "assumeSync".}

var stopping: Sig_atomic
proc stop(signal: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc send(
    display: DisplayServer, selector: var ScreenshotSelector, event: InputEvent
) {.lameRaises.} =
  display.sendInput(event)
  selector.observe(event)

proc move(
    display: DisplayServer, selector: var ScreenshotSelector, x, y: int
) {.lameRaises.} =
  display.send(
    selector,
    InputEvent(kind: pointerMotion, x: WireFixed(x * 256), y: WireFixed(y * 256)),
  )

proc button(
    display: DisplayServer, selector: var ScreenshotSelector, state: uint32
) {.lameRaises.} =
  display.send(selector, InputEvent(kind: pointerButton, code: 0x110, state: state))

proc click(
    display: DisplayServer, selector: var ScreenshotSelector, x, y: int
) {.lameRaises.} =
  display.move(selector, x, y)
  display.button(selector, 1)
  display.button(selector, 0)

proc lockDesktop(display: DisplayServer): Transport {.lameRaises.} =
  var pair = default(array[2, cint])
  if socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0:
    failWire("could not create fixture locker")
  display.attachSessionLocker(pair[0])
  let peer = newTransport(pair[1])
  const Name = "ext_session_lock_manager_v1"
  let globals = peer.discover(display)
  peer.bindGlobal(globals.globalId(Name), Name, 4)
  peer.request(4, 1, [5'u32])
  peer.exchange(display)
  if not display.sessionLocked():
    failWire("fixture failed to lock the display")
  peer

proc command(
    display: DisplayServer,
    selector: var ScreenshotSelector,
    inputPath: string,
    locker: var Transport,
) {.lameRaises.} =
  var action = ""
  try:
    action = readFile(inputPath).strip()
  except ErrorCode:
    failWire("could not read the fixture command")
  # 420x280 output and the selector panel's three controls.
  case action
  of "choose-region":
    display.click(selector, 50, 240)
  of "choose-window":
    display.click(selector, 135, 240)
  of "confirm":
    display.click(selector, 50, 240)
  of "cancel":
    display.click(selector, 350, 240)
  of "escape":
    display.send(selector, InputEvent(kind: keyboardKey, code: 1, state: 1))
  of "enter":
    display.send(selector, InputEvent(kind: keyboardKey, code: 28, state: 1))
  of "release-enter":
    display.send(selector, InputEvent(kind: keyboardKey, code: 28, state: 0))
  of "cast-enter":
    display.send(selector, InputEvent(kind: keyboardKey, code: 28, state: 1))
    display.send(selector, InputEvent(kind: keyboardKey, code: 28, state: 0))
  of "window":
    display.click(selector, 10, 10)
  of "region":
    display.move(selector, 60, 40)
    display.button(selector, 1)
    display.move(selector, 100, 65)
    display.button(selector, 0)
  of "panel-region":
    display.move(selector, 410, 165)
    display.button(selector, 1)
    display.move(selector, 380, 250)
    display.button(selector, 0)
  of "resize":
    display.setOutputMode(440, 280)
  of "restore":
    display.setOutputMode(420, 280)
  of "scale-up":
    display.setOutputScale(2 * OutputScaleUnit)
  of "scale-reset":
    display.setOutputScale(OutputScaleUnit)
  of "output-off":
    display.setOutputCaptureAvailable(false)
  of "output-on":
    display.setOutputCaptureAvailable(true)
  of "lock":
    locker = display.lockDesktop()
  else:
    failWire("unknown fixture command " & action)
  try:
    removeFile(path(inputPath))
  except ErrorCode:
    failWire("could not remove the fixture command")

proc run() {.lameRaises.} =
  let mode =
    if paramCount() >= 3:
      paramStr(3)
    else:
      ""
  let castEnabled = defined(lameScreenCastPortal) and mode == "--screencast"
  let interactive = mode == "--interactive" or castEnabled
  if paramCount() != 2 and (paramCount() > 4 or not interactive):
    quit "Usage: portal-host absolute-socket-path --native|absolute-grim-path [--interactive|--screencast [absolute-panel-helper]]",
      1
  let panelHelper =
    if paramCount() == 4:
      paramStr(4)
    else:
      ""
  let path = paramStr(1)
  let holdCapture = path & ".hold"
  let holdPrompt = path & ".prompt"
  let inputPath = path & ".input"
  let display = newDisplayServer(
    path,
    width = if interactive: 420 else: 8,
    height = if interactive: 280 else: 4,
    experimentalXdgShell = interactive,
    enableInput = interactive,
    manageWindows = interactive,
  )
  defer:
    display.close()
  display.setOutputCaptureAvailable(true)
  if interactive:
    display.sendInput(
      InputEvent(
        kind: seatCapabilities,
        capabilities:
          if castEnabled:
            SeatPointer or SeatKeyboard
          else:
            SeatPointer,
      )
    )
    display.sendInput(InputEvent(kind: pointerEnter))
  var shown = 0'u64
  var waiting = 0'u64
  var active = false
  var locker = default(Transport)
  defer:
    locker.close()
  discard signal(SIGTERM, stop)
  var portal = ScreenshotPortal()
  if paramStr(2) == "--native":
    portal.start(interactive = interactive, panelHelper = panelHelper)
  else:
    portal.start(
      paramStr(2), path, interactive = interactive, panelHelper = panelHelper
    )
  defer:
    portal.close()
  when defined(lameScreenCastPortal):
    var castPortal = ScreenCastPortal()
    if castEnabled:
      castPortal.start(
        panelHelper = panelHelper,
        connection = portal.busConnection(),
        context = portal.busContext(),
      )
    defer:
      castPortal.close(portal.selector)
  var frame = ShmFrame(width: 8, height: 4, pixels: newSeq[uint32](32))
  for y in 0 ..< frame.height:
    for x in 0 ..< frame.width:
      frame.pixels[y * frame.width + x] =
        if (x + y) mod 2 == 0: 0xff11_2233'u32 else: 0xffa0_b0c0'u32
  echo "READY"
  stdout.flushFile()
  while volatileLoad(addr stopping) == Sig_atomic(0):
    display.step(8)
    portal.step(display)
    when defined(lameScreenCastPortal):
      if castEnabled:
        castPortal.step(display, portal.selector)
    if interactive:
      let time = uint64(getMonoTime().ticks)
      display.repaint(uint32((time div 1_000_000) and uint64(high(uint32))))
      if active and not portal.selector.active():
        echo "DISMISSED"
        stdout.flushFile()
      active = portal.selector.active()
      if portal.selector.ready() and shown != portal.selector.prompt:
        if fileExists(holdPrompt):
          if waiting != portal.selector.prompt:
            waiting = portal.selector.prompt
            echo "WAITING ", waiting
            stdout.flushFile()
        else:
          var presented = display.compose()
          portal.selector.paint(presented)
          shown = portal.selector.prompt
          portal.selector.markPresented(shown)
          echo "PROMPT ", shown
          stdout.flushFile()
      if fileExists(inputPath):
        display.command(portal.selector, inputPath, locker)
    if fileExists(holdCapture) or portal.selector.active():
      continue
    let capture = display.prepareOutputCapture()
    let screen = portal.screenCaptureRequest()
    let castFrame =
      when defined(lameScreenCastPortal):
        castPortal.captureRequest()
      else:
        0'u64
    if capture.captures() or screen != 0 or castFrame != 0:
      let time = uint64(getMonoTime().ticks)
      let withoutCursor =
        if interactive:
          display.compose()
        else:
          frame
      display.finishOutputCapture(
        capture,
        PresentationSample(
          seconds: time div 1_000_000_000'u64,
          nanoseconds: uint32(time mod 1_000_000_000'u64),
        ),
        withoutCursor = withoutCursor,
      )
      if screen != 0:
        portal.step(display, completedScreen = screen, withoutCursor = withoutCursor)
      when defined(lameScreenCastPortal):
        if castFrame != 0:
          castPortal.step(
            display,
            portal.selector,
            completedFrame = castFrame,
            withoutCursor = withoutCursor,
          )

try:
  run()
except LameError as error:
  quit error.msg, 1
