## Headless host for the tiler's output-removal test. 'u' unplugs the second output.

import std/[cmdline, monotimes, syncio]
import lame/[server, windowmanager]
import ../fixtures/nimonyposix as posix
include ../../src/lame/private/errorpragmas

{.feature: "assumeSync".}

proc run() {.lameRaises.} =
  if paramCount() != 3 or paramStr(1) != "--window-manager-socket":
    quit "Usage: outputhost --window-manager-socket manager-path display-path", 1
  let display = newDisplayServer(
    paramStr(3), experimentalXdgShell = true, enableInput = true, manageWindows = true
  )
  defer:
    display.close()
  # 900 × 600 pixels at 1.5× produces a 600 × 400 logical work area.
  let secondary = display.addOutput(900, 600, x = 640, y = 40, scale = 180)
  let manager = openWindowManager(paramStr(2))
  defer:
    manager.close()
  while true:
    display.step(16, wakeFd = 0)
    var status = TPollfd(fd: 0, events: POLLIN)
    if poll(addr status, 1, 0) > 0:
      var command = '\0'
      let count = posix.read(0, addr command, 1)
      if count == 0:
        return
      if count != 1 or command != 'u':
        quit "Expected u to unplug the secondary output", 1
      display.removeOutput(secondary)
    manager.step(display)
    display.repaint(uint32((getMonoTime().ticks div 1_000_000) and int64(high(uint32))))

try:
  run()
except LameError as err:
  quit err.msg, 1
