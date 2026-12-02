## A separate Wayland toplevel that stays mapped across RFB viewer sessions.

import std/syncio
import lame/[shm, waylandwindow]
import ../fixtures/nimonyposix as posix
import ./scene
include ../../src/lame/private/errorpragmas
{.feature: "assumeSync".}

proc presentFixture(window: WaylandWindow, frame: ShmFrame) {.lameRaises.} =
  let count = window.frames()
  while not window.canPresent() and not window.closed():
    window.dispatch(100)
  if not window.present(frame):
    quit "could not present the fixture window", 1
  while window.frames() == count and not window.closed():
    window.dispatch(100)
  if window.closed():
    quit "fixture window closed", 1

proc main() {.lameRaises.} =
  let background =
    openWaylandWindow(desktopWidth, desktopHeight, "VNC backdrop", "org.lame.vnc-test")
  defer:
    background.close()
  background.presentFixture(backdrop())

  let window = openWaylandWindow(
    int(scene.width), int(scene.height), "VNC fixture", "org.lame.vnc-test"
  )
  defer:
    window.close()
  var command = '\0'
  for stage, message in ["initial", "updated", "incremental"]:
    if stage != 0 and (posix.read(0, addr command, 1) != 1 or command != 'n'):
      quit "expected a request to change the fixture window", 1
    window.presentFixture(fixtureFrame(stage))
    echo message
    stdout.flushFile()
  if posix.read(0, addr command, 1) != 0:
    quit "expected the test runner to close the control pipe", 1

try:
  main()
except LameError as err:
  quit err.msg, 1
