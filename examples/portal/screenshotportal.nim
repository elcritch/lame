## Serve the Screenshot portal from a host that can present captured pixels.

when not (defined(nimony) and (defined(linux) or defined(bsd))):
  {.error: "Build the screenshot portal with Nimony on Linux or BSD.".}

{.compile("screenshotbus.c", "-Wall -Wextra").}
{.passC: "-Iexamples/portal".}

import std/[envvars, monotimes, os, times]
import lame/server
import ../waylandhelper
include ../../src/lame/private/errorpragmas

type
  NativeBus {.importc: "LameScreenshotBus", header: "screenshotbus.h", nodecl.} = object

  ScreenshotPortal* = object
    bus: nil ptr NativeBus
    grim, displayPath, image: string
    deadline: MonoTime
    child: WaylandHelper

proc `=copy`(target: var ScreenshotPortal, source: ScreenshotPortal) {.error.}
proc `=dup`(portal: ScreenshotPortal): ScreenshotPortal {.error.}

{.push header: "screenshotbus.h", cdecl.}
proc openBus(
  address, runtime: cstring
): nil ptr NativeBus {.importc: "lame_screenshot_open".}

proc closeBus(bus: ptr NativeBus) {.importc: "lame_screenshot_close".}
proc dispatch(bus: ptr NativeBus) {.importc: "lame_screenshot_dispatch".}
proc take(
  bus: ptr NativeBus, interactive, checked: var cint, target: var cuint
): cint {.importc: "lame_screenshot_take".}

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

proc start*(portal: var ScreenshotPortal, grim, displayPath: string) {.lameRaises.} =
  ## Opt in on the compositor's session bus. The executable must be trusted by the host.
  if portal.bus != nil or not grim.isAbsolute() or not fileExists(grim) or '\0' in grim:
    failWire("start a new screenshot portal with an absolute grim executable path")
  var address = getEnv("DBUS_SESSION_BUS_ADDRESS")
  var runtime = getEnv("XDG_RUNTIME_DIR")
  portal.bus = openBus(address.toCString, runtime.toCString)
  if portal.bus == nil:
    failWire("could not start the screenshot portal")
  portal.grim = grim
  portal.displayPath = displayPath

proc close*(portal: var ScreenshotPortal) =
  ## Stop any capture and remove the private screenshot directory at session shutdown.
  let bus = portal.bus
  if bus != nil:
    portal.child.terminate()
    closeBus(bus)
    portal.bus = nil
    portal.image = ""

proc complete(portal: var ScreenshotPortal, bus: ptr NativeBus, response: cuint) =
  let kept = finish(bus, response, portal.image.toCString) != 0
  if not kept and portal.image.len != 0:
    discard unlink(portal.image.toCString)
  portal.image = ""

proc step*(portal: var ScreenshotPortal, display: DisplayServer, available = true) =
  ## Dispatch from the display thread, outside DisplayServer.step.
  ## Report unavailable or replaced outputs so any in-flight image is discarded.
  let bus = portal.bus
  if bus == nil:
    return
  dispatch(bus)
  let canCapture = available and not display.sessionLocked()
  if portal.child.running():
    if cancelled(bus) != 0 or not canCapture:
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
  elif interactive != 0 or checked == 0 or target != 1 or not canCapture:
    # The frontend checks its permission store for interactive requests too.
    # Interactive capture requires its own confirmation and selection UI.
    portal.complete(bus, 2)
  else:
    let path = createImage(bus)
    if path == nil:
      portal.complete(bus, 2)
      return
    portal.image = path.fromCString
    freeImage(path)
    try:
      let fd = portal.child.launch(
        portal.grim, portal.displayPath, ["-t", "png", portal.image]
      )
      display.attachOutputCapturePeer(fd)
      portal.deadline = getMonoTime() + initDuration(seconds = 10)
    except LameError:
      portal.child.terminate()
      portal.complete(bus, 2)
