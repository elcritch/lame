## Serve the Screenshot portal from a host that can present captured pixels.

when not (defined(nimony) and (defined(linux) or defined(bsd))):
  {.error: "Build the screenshot portal with Nimony on Linux or BSD.".}

{.compile("screenshotbus.c", "-Wall -Wextra").}
{.passC: "-Iexamples/portal".}

import std/[envvars, monotimes, os, times]
import lame/[server, shm]
import ../waylandhelper
import ./screenshotselector
include ../../src/lame/private/errorpragmas

export screenshotselector except
  begin, beginScreenCast, dismiss, valid, refresh, capture, writePng, siblingPanelHelper

type
  NativeBus {.importc: "LameScreenshotBus", header: "screenshotbus.h", nodecl.} = object

  ScreenshotPortal* = object
    bus: nil ptr NativeBus
    grim, displayPath, image, panelHelper: string
    deadline: MonoTime
    child: WaylandHelper
    output: ScreenshotOutput
    screenGeneration, pendingScreen: uint64
    interactive: bool
    selector*: ScreenshotSelector

proc `=copy`(target: var ScreenshotPortal, source: ScreenshotPortal) {.error.}
proc `=dup`(portal: ScreenshotPortal): ScreenshotPortal {.error.}

{.push header: "screenshotbus.h", cdecl.}
proc openBus(
  address, runtime: cstring, targets: cuint
): nil ptr NativeBus {.importc: "lame_screenshot_open".}

proc closeBus(bus: ptr NativeBus) {.importc: "lame_screenshot_close".}
proc connection(
  bus: nil ptr NativeBus
): nil pointer {.importc: "lame_screenshot_connection".}

proc context(bus: nil ptr NativeBus): nil pointer {.importc: "lame_screenshot_context".}
proc dispatch(bus: ptr NativeBus) {.importc: "lame_screenshot_dispatch".}
proc take(
  bus: ptr NativeBus, interactive, checked: var cint, target: var cuint
): cint {.importc: "lame_screenshot_take".}

proc appId(bus: ptr NativeBus): cstring {.importc: "lame_screenshot_app_id".}
proc cancelled(bus: ptr NativeBus): cint {.importc: "lame_screenshot_cancelled".}
proc createImage(
  bus: ptr NativeBus
): cstring {.importc: "lame_screenshot_create_image".}

proc finish(
  bus: ptr NativeBus, code: cuint, image: cstring
): cint {.importc: "lame_screenshot_finish".}

{.pop.}

proc freeImage(path: cstring) {.importc: "g_free", header: "<glib.h>".}
proc unlink(path: cstring): cint {.importc, header: "<unistd.h>".}

proc open(
    portal: var ScreenshotPortal, interactive: bool, panelHelper: string
) {.lameRaises.} =
  if portal.bus != nil:
    failWire("the screenshot portal is already running")
  if panelHelper.len != 0 and (not panelHelper.isAbsolute() or '\0' in panelHelper):
    failWire("specify an absolute screenshot panel helper path")
  var address = getEnv("DBUS_SESSION_BUS_ADDRESS")
  var runtime = getEnv("XDG_RUNTIME_DIR")
  let targets =
    if interactive:
      ScreenTarget or AreaTarget or WindowTarget
    else:
      ScreenTarget
  portal.bus = openBus(address.toCString, runtime.toCString, cuint(targets))
  if portal.bus == nil:
    failWire("could not start the screenshot portal")
  portal.interactive = interactive
  portal.panelHelper =
    if interactive and panelHelper.len == 0:
      siblingPanelHelper()
    else:
      panelHelper

proc start*(
    portal: var ScreenshotPortal, interactive = false, panelHelper = ""
) {.lameRaises.} =
  ## Opt in on the session bus. The host supplies completed screen captures to step.
  portal.open(interactive, panelHelper)
  portal.grim = ""

proc start*(
    portal: var ScreenshotPortal,
    grim, displayPath: string,
    interactive = false,
    panelHelper = "",
) {.lameRaises.} =
  ## Opt in on the session bus with a trusted helper for noninteractive capture.
  if not grim.isAbsolute() or not fileExists(grim) or '\0' in grim:
    failWire("specify an absolute grim executable path for the screenshot portal")
  portal.open(interactive, panelHelper)
  portal.grim = grim
  portal.displayPath = displayPath

proc busConnection*(portal: ScreenshotPortal): nil pointer =
  ## Borrow the backend connection when registering another portal interface.
  connection(portal.bus)

proc busContext*(portal: ScreenshotPortal): nil pointer =
  context(portal.bus)

proc close*(portal: var ScreenshotPortal) =
  ## Stop any capture and remove the private screenshot directory at session shutdown.
  let bus = portal.bus
  if bus != nil:
    if not portal.selector.screenCast():
      portal.selector.dismiss()
    portal.child.terminate()
    closeBus(bus)
    portal.bus = nil
    portal.image = ""
    portal.output = ScreenshotOutput()
    portal.pendingScreen = 0

proc complete(portal: var ScreenshotPortal, bus: ptr NativeBus, response: cuint) =
  if not portal.selector.screenCast():
    portal.selector.dismiss()
  portal.output = ScreenshotOutput()
  portal.pendingScreen = 0
  let kept = finish(bus, response, portal.image.toCString) != 0
  if not kept and portal.image.len != 0:
    discard unlink(portal.image.toCString)
  portal.image = ""

proc openImage(portal: var ScreenshotPortal, bus: ptr NativeBus): bool =
  let path = createImage(bus)
  if path == nil:
    return false
  portal.image = path.fromCString
  freeImage(path)
  true

proc writeImage(portal: var ScreenshotPortal, frame: ShmFrame): bool =
  writePng(
    portal.image.toCString, addr frame.pixels[0], cint(frame.width), cint(frame.height)
  ) != 0

proc captureSelection(portal: var ScreenshotPortal, bus: ptr NativeBus): bool =
  try:
    let frame = portal.selector.capture()
    frame.pixels.len != 0 and portal.openImage(bus) and portal.writeImage(frame)
  except LameError:
    false

func screenCaptureRequest*(portal: ScreenshotPortal): uint64 =
  ## Associate a nonzero request with a submitted cursor-free primary output frame.
  portal.pendingScreen

proc step*(
    portal: var ScreenshotPortal,
    display: DisplayServer,
    available = true,
    completedScreen = 0'u64,
    withoutCursor = ShmFrame(),
) =
  ## Dispatch from the display thread, outside DisplayServer.step.
  ## Report unavailable or replaced outputs so any in-flight image is discarded.
  ## Supply the matching request and cursor-free pixels once the submitted frame
  ## is realized. Drop a submission if its output or geometry changes.
  let bus = portal.bus
  if bus == nil:
    return
  dispatch(bus)
  let canCapture = available and not display.sessionLocked()
  if portal.selector.active() and not portal.selector.screenCast():
    if cancelled(bus) != 0 or not canCapture or not portal.selector.valid(display) or
        getMonoTime() >= portal.deadline:
      portal.complete(bus, 1)
    else:
      portal.selector.refresh()
      if portal.selector.rejected:
        portal.complete(bus, 1)
      elif portal.selector.accepted:
        # Recheck the request and geometry on the next display iteration before
        # handing off an encoded image. The host may have serviced a lock or resize.
        if portal.image.len != 0:
          portal.complete(bus, 0)
        elif not portal.captureSelection(bus):
          portal.complete(bus, 2)
    return
  if portal.pendingScreen != 0 or portal.child.running():
    if cancelled(bus) != 0 or not canCapture or
        not display.screenshotAvailable(portal.output):
      portal.child.terminate()
      portal.complete(bus, 1)
    elif getMonoTime() >= portal.deadline:
      portal.child.terminate()
      portal.complete(bus, 2)
    elif portal.pendingScreen != 0:
      if completedScreen == portal.pendingScreen:
        let geometry = display.outputGeometry()
        let valid =
          withoutCursor.width == int(geometry.modeWidth) and
          withoutCursor.height == int(geometry.modeHeight) and
          withoutCursor.pixels.len == withoutCursor.width * withoutCursor.height
        let succeeded = valid and portal.writeImage(withoutCursor)
        portal.complete(bus, if succeeded: 0.cuint else: 2.cuint)
    else:
      var succeeded = false
      try:
        if portal.child.reap(succeeded):
          portal.complete(bus, if succeeded: 0.cuint else: 2.cuint)
      except LameError:
        portal.child.terminate()
        portal.complete(bus, 2)
    return

  # A ScreenCast prompt owns the host input grab until it is dismissed.
  if portal.selector.active():
    return
  var interactive, checked = 0.cint
  var target = 0.cuint
  if take(bus, interactive, checked, target) == 0:
    return
  if cancelled(bus) != 0:
    portal.complete(bus, 1)
  elif not canCapture:
    portal.complete(bus, 2)
  elif interactive != 0 or target == AreaTarget or target == WindowTarget:
    if portal.interactive and
        portal.selector.begin(display, uint32(target), appId(bus), portal.panelHelper):
      portal.deadline = getMonoTime() + initDuration(minutes = 2)
    else:
      portal.complete(bus, 2)
  elif checked == 0:
    portal.complete(bus, 2)
  else:
    portal.output = display.screenshotOutput()
    if not display.screenshotAvailable(portal.output) or not portal.openImage(bus):
      portal.complete(bus, 2)
      return
    portal.deadline = getMonoTime() + initDuration(seconds = 10)
    if portal.grim.len == 0:
      inc portal.screenGeneration
      if portal.screenGeneration == 0:
        inc portal.screenGeneration
      portal.pendingScreen = portal.screenGeneration
      return
    try:
      let fd = portal.child.launch(
        portal.grim, portal.displayPath, ["-t", "png", portal.image]
      )
      display.attachOutputCapturePeer(fd)
    except LameError:
      portal.child.terminate()
      portal.complete(bus, 2)
