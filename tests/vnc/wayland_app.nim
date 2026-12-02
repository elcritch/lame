## A separate Wayland toplevel that stays mapped across RFB viewer sessions.

import std/syncio
import lame/waylandwindow
import ../fixtures/nimonyposix as posix
import ./scene
include ../../src/lame/private/errorpragmas
{.feature: "assumeSync".}

proc presentStage(window: WaylandWindow, stage: int) {.lameRaises.} =
  let count = window.frames()
  while not window.canPresent() and not window.closed():
    window.dispatch(100)
  if not window.present(fixtureFrame(stage)):
    quit "could not present the fixture window", 1
  while window.frames() == count and not window.closed():
    window.dispatch(100)
  if window.closed():
    quit "fixture window closed", 1

proc main() {.lameRaises.} =
  let window = openWaylandWindow(
    int(scene.width), int(scene.height), "VNC fixture", "org.lame.vnc-test"
  )
  defer:
    window.close()
  window.presentStage(0)
  echo "initial"
  stdout.flushFile()
  var command = '\0'
  if posix.read(0, addr command, 1) != 1 or command != 'n':
    quit "expected a request to change the fixture window", 1
  window.presentStage(1)
  echo "updated"
  stdout.flushFile()
  if posix.read(0, addr command, 1) != 0:
    quit "expected the test runner to close the control pipe", 1

try:
  main()
except LameError as err:
  quit err.msg, 1
