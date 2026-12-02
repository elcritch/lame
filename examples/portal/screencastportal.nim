## Serve the ScreenCast portal from a host that can present cursor-free frames.

when not (defined(nimony) and (defined(linux) or defined(bsd))):
  {.error: "Build the ScreenCast portal with Nimony on Linux or BSD.".}

{.compile("screencastbus.c", "-Wall -Wextra").}
{.passC: "-Iexamples/portal".}

import std/[envvars, monotimes, os, times]
import lame/[server, shm]
import ./screenshotselector
include ../../src/lame/private/errorpragmas

export screenshotselector except
  begin, beginScreenCast, dismiss, valid, refresh, capture, writePng, siblingPanelHelper

type
  NativeBus {.importc: "LameScreencastBus", header: "screencastbus.h", nodecl.} = object

  ScreenCastPhase = enum
    idle
    consent
    approved

  ScreenCastPortal* = object
    bus: nil ptr NativeBus
    panelHelper: string
    deadline: MonoTime
    output: ScreenshotOutput
    phase: ScreenCastPhase
    generation, pendingFrame: uint64

proc `=copy`(target: var ScreenCastPortal, source: ScreenCastPortal) {.error.}
proc `=dup`(portal: ScreenCastPortal): ScreenCastPortal {.error.}

{.push header: "screencastbus.h", cdecl, raises: [].}
proc openBus(
  address: cstring, connection, context: nil pointer
): nil ptr NativeBus {.importc: "lame_screencast_open".}

proc closeBus(bus: ptr NativeBus) {.importc: "lame_screencast_close".}
proc dispatch(bus: ptr NativeBus) {.importc: "lame_screencast_dispatch".}
proc take(bus: ptr NativeBus): cint {.importc: "lame_screencast_take".}
proc appId(bus: ptr NativeBus): cstring {.importc: "lame_screencast_app_id".}
proc pending(bus: ptr NativeBus): cint {.importc: "lame_screencast_pending".}
proc finish(
  bus: ptr NativeBus, response, width, height, logicalWidth, logicalHeight: cuint
) {.importc: "lame_screencast_finish".}

proc wantsFrame(bus: ptr NativeBus): cint {.importc: "lame_screencast_wants_frame".}
proc frameDue(bus: ptr NativeBus): cint {.importc: "lame_screencast_frame_due".}
proc publish(
  bus: ptr NativeBus, pixels: ptr uint32, width, height, stride: cuint
) {.importc: "lame_screencast_frame".}

proc revokeBus(bus: ptr NativeBus) {.importc: "lame_screencast_revoke".}
proc setAvailable(
  bus: ptr NativeBus, available: cint
) {.importc: "lame_screencast_set_available".}

{.pop.}

proc start*(
    portal: var ScreenCastPortal,
    panelHelper = "",
    connection: nil pointer = nil,
    context: nil pointer = nil,
) {.lameRaises.} =
  ## Enable ScreenCast. Supply the Screenshot bus and context when it is also enabled.
  if portal.bus != nil:
    failWire("the ScreenCast portal is already running")
  if panelHelper.len != 0 and (not panelHelper.isAbsolute() or '\0' in panelHelper):
    failWire("specify an absolute ScreenCast panel helper path")
  if (connection == nil) != (context == nil):
    failWire("specify both the portal bus connection and context")
  var address = getEnv("DBUS_SESSION_BUS_ADDRESS")
  portal.bus = openBus(address.toCString, connection, context)
  if portal.bus == nil:
    failWire("could not start the ScreenCast portal")
  portal.panelHelper =
    if panelHelper.len == 0:
      siblingPanelHelper()
    else:
      panelHelper

proc clear(portal: var ScreenCastPortal, selector: var ScreenshotSelector) =
  if selector.screenCast():
    selector.dismiss()
  portal.output = ScreenshotOutput()
  portal.phase = idle
  portal.pendingFrame = 0

proc revoke*(portal: var ScreenCastPortal, selector: var ScreenshotSelector) =
  ## Cancel pending consent and close any authorized session.
  let bus = portal.bus
  if bus != nil:
    revokeBus(bus)
    portal.clear(selector)

proc close*(portal: var ScreenCastPortal, selector: var ScreenshotSelector) =
  ## Close ScreenCast before shutting down a shared Screenshot bus.
  let bus = portal.bus
  if bus != nil:
    portal.clear(selector)
    closeBus(bus)
    portal.bus = nil

func captureRequest*(portal: ScreenCastPortal): uint64 =
  ## Associate a nonzero request with a fresh, cursor-free primary output frame.
  portal.pendingFrame

proc step*(
    portal: var ScreenCastPortal,
    display: DisplayServer,
    selector: var ScreenshotSelector,
    available = true,
    completedFrame = 0'u64,
    withoutCursor = ShmFrame(),
) =
  ## Dispatch from the display thread, outside DisplayServer.step. Report output
  ## replacement or loss via available. While the selector is active, suppress
  ## capture. Report a token only after its matching frame has been realized on
  ## the approved output, with cursor-free pixels from before host overlays.
  let bus = portal.bus
  if bus == nil:
    return
  let output = display.screenshotOutput()
  let geometry = display.outputGeometry()
  let width = geometry.modeWidth
  let height = geometry.modeHeight
  let canCapture =
    available and width > 0 and height > 0 and uint64(width) * 4 <= uint64(high(cuint)) and
    display.screenshotAvailable(output)
  setAvailable(bus, cint(canCapture))
  if not canCapture:
    portal.clear(selector)
    dispatch(bus)
    return
  if portal.phase != idle and not display.screenshotAvailable(portal.output):
    portal.revoke(selector)
  dispatch(bus)

  if portal.phase == consent:
    let waiting = pending(bus) != 0
    if not waiting or not selector.screenCast() or not selector.valid(display) or
        getMonoTime() >= portal.deadline:
      if waiting:
        finish(bus, 1, 0, 0, 0, 0)
      portal.clear(selector)
      return
    selector.refresh()
    if selector.rejected:
      finish(bus, 1, 0, 0, 0, 0)
      portal.clear(selector)
    elif selector.accepted:
      selector.dismiss()
      portal.phase = approved
      finish(
        bus,
        0,
        cuint(width),
        cuint(height),
        cuint(geometry.logicalWidth),
        cuint(geometry.logicalHeight),
      )
    return

  if take(bus) != 0:
    portal.clear(selector)
    if selector.active() or
        not selector.beginScreenCast(display, appId(bus), portal.panelHelper):
      finish(bus, 2, 0, 0, 0, 0)
    else:
      portal.output = output
      portal.phase = consent
      portal.deadline = getMonoTime() + initDuration(minutes = 2)
    return

  if portal.phase != approved or selector.active() or wantsFrame(bus) == 0:
    portal.pendingFrame = 0
    return
  if portal.pendingFrame != 0 and completedFrame == portal.pendingFrame:
    let valid =
      withoutCursor.width == int(width) and withoutCursor.height == int(height) and
      int64(withoutCursor.pixels.len) == int64(width) * int64(height)
    if not valid:
      portal.revoke(selector)
      return
    publish(
      bus, addr withoutCursor.pixels[0], cuint(width), cuint(height), cuint(width) * 4
    )
    portal.pendingFrame = 0
  if portal.pendingFrame == 0 and frameDue(bus) != 0:
    inc portal.generation
    if portal.generation == 0:
      inc portal.generation
    portal.pendingFrame = portal.generation
