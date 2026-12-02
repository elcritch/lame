## Serve the Screenshot portal from a host that can present captured pixels.

when not (defined(nimony) and (defined(linux) or defined(bsd))):
  {.error: "Build the screenshot portal with Nimony on Linux or BSD.".}

{.compile("screenshotbus.c", "-Wall -Wextra").}
{.passC: "-Iexamples/portal".}

import std/[envvars, monotimes, os, times]
import lame/server
import ../waylandhelper
import ./screenshotselector
include ../../src/lame/private/errorpragmas

export screenshotselector except begin, dismiss, valid, refresh, capture, writePng

type
  NativeBus {.importc: "LameScreenshotBus", header: "screenshotbus.h", nodecl.} = object

  ScreenshotPortal* = object
    bus: nil ptr NativeBus
    grim, displayPath, image: string
    deadline: MonoTime
    child: WaylandHelper
    output: ScreenshotOutput
    interactive: bool
    selector*: ScreenshotSelector

proc `=copy`(target: var ScreenshotPortal, source: ScreenshotPortal) {.error.}
proc `=dup`(portal: ScreenshotPortal): ScreenshotPortal {.error.}

{.push header: "screenshotbus.h", cdecl.}
proc openBus(
  address, runtime: cstring, targets: cuint
): nil ptr NativeBus {.importc: "lame_screenshot_open".}

proc closeBus(bus: ptr NativeBus) {.importc: "lame_screenshot_close".}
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

proc start*(
    portal: var ScreenshotPortal, grim, displayPath: string, interactive = false
) {.lameRaises.} =
  ## Opt in on the compositor's session bus. The executable must be trusted by the host.
  if portal.bus != nil or not grim.isAbsolute() or not fileExists(grim) or '\0' in grim:
    failWire("start a new screenshot portal with an absolute grim executable path")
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
  portal.grim = grim
  portal.displayPath = displayPath
  portal.interactive = interactive

proc close*(portal: var ScreenshotPortal) =
  ## Stop any capture and remove the private screenshot directory at session shutdown.
  let bus = portal.bus
  if bus != nil:
    portal.selector.dismiss()
    portal.child.terminate()
    closeBus(bus)
    portal.bus = nil
    portal.image = ""

proc complete(portal: var ScreenshotPortal, bus: ptr NativeBus, response: cuint) =
  portal.selector.dismiss()
  portal.output = ScreenshotOutput()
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

proc captureSelection(portal: var ScreenshotPortal, bus: ptr NativeBus): bool =
  try:
    let frame = portal.selector.capture()
    frame.pixels.len != 0 and portal.openImage(bus) and
      writePng(
        portal.image.toCString,
        addr frame.pixels[0],
        cint(frame.width),
        cint(frame.height),
      ) != 0
  except LameError:
    false

proc step*(portal: var ScreenshotPortal, display: DisplayServer, available = true) =
  ## Dispatch from the display thread, outside DisplayServer.step.
  ## Report unavailable or replaced outputs so any in-flight image is discarded.
  let bus = portal.bus
  if bus == nil:
    return
  dispatch(bus)
  let canCapture = available and not display.sessionLocked()
  if portal.selector.active():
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
  if portal.child.running():
    if cancelled(bus) != 0 or not canCapture or
        not display.screenshotAvailable(portal.output):
      portal.child.terminate()
      portal.complete(bus, 1)
    elif getMonoTime() >= portal.deadline:
      portal.child.terminate()
      portal.complete(bus, 2)
    else:
      var succeeded = false
      try:
        if portal.child.reap(succeeded):
          portal.complete(bus, if succeeded: 0.cuint else: 2.cuint)
      except LameError:
        portal.child.terminate()
        portal.complete(bus, 2)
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
        portal.selector.begin(display, uint32(target), appId(bus).fromCString):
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
    try:
      let fd = portal.child.launch(
        portal.grim, portal.displayPath, ["-t", "png", portal.image]
      )
      display.attachOutputCapturePeer(fd)
      portal.deadline = getMonoTime() + initDuration(seconds = 10)
    except LameError:
      portal.child.terminate()
      portal.complete(bus, 2)
