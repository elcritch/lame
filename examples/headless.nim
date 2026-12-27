## Run with an absolute socket path, or set XDG_RUNTIME_DIR.

import std/[monotimes, os, times, volatile]
import lame/server
when defined(lameNativeX11):
  from std/strutils import parseInt
  when defined(nimony):
    type DisplayNumberError = ErrorCode
  else:
    type DisplayNumberError = ValueError
when defined(lameWindowManager):
  import lame/windowmanager
when defined(nimony):
  # The helper launcher is written for Nimony.
  import ./waylandhelper

when defined(nimony):
  import std/[envvars, syncio]
  import lame/private/posixcompat
  include ../src/lame/private/errorpragmas
  {.feature: "assumeSync".}
else:
  import std/posix
  {.pragma: lameRaises.}

var stopping: Sig_atomic
proc stop(signal: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc main() {.lameRaises.} =
  var path = ""
  when defined(lameNativeX11):
    var x11Number = -1
  var managerPath = ""
  var riverPath = ""
  var riverArgs: seq[string] = @[]
  var xdgShell = false
  var i = 1
  while i <= paramCount():
    let arg = paramStr(i)
    if arg == "--xdg-shell":
      xdgShell = true
    elif arg == "--x11-display":
      when defined(lameNativeX11):
        inc i
        if x11Number >= 0 or i > paramCount():
          quit "Specify one X11 display number.", 1
        try:
          x11Number = parseInt(paramStr(i))
        except DisplayNumberError:
          quit "Expected a numeric X11 display.", 1
        if x11Number < 0:
          quit "Expected a nonnegative X11 display number.", 1
      else:
        quit "Build with -d:lameNativeX11 to enable native X11.", 1
    elif arg == "--window-manager-socket":
      when defined(lameWindowManager):
        inc i
        if managerPath.len != 0 or i > paramCount() or paramStr(i).len == 0:
          quit "Specify one absolute window manager socket path.", 1
        managerPath = paramStr(i)
        xdgShell = true
      else:
        quit "Build with -d:lameWindowManager to enable the external window manager.", 1
    elif arg == "--river-window-manager":
      when not defined(nimony):
        quit "Build with Nimony to launch a River window manager.", 1
      inc i
      if riverPath.len != 0 or i > paramCount() or paramStr(i).len == 0 or paramStr(i)[0] != '/':
        quit "Specify one absolute River window manager path.", 1
      riverPath = paramStr(i)
      xdgShell = true
    elif arg == "--river-arg":
      inc i
      if i > paramCount():
        quit "Specify a River window manager argument.", 1
      riverArgs.add(paramStr(i))
    elif path.len == 0:
      path = arg
    else:
      quit "Usage: headless [--xdg-shell] [--window-manager-socket absolute-path] " &
        "[--river-window-manager absolute-path] [--river-arg argument] [absolute-socket-path]",
        1
    inc i
  if path.len == 0:
    let runtime = getEnv("XDG_RUNTIME_DIR")
    if runtime.len == 0:
      quit "Set XDG_RUNTIME_DIR or pass an absolute socket path.", 1
    path = runtime / "wayland-nim-test"
  if riverPath.len != 0 and managerPath.len != 0:
    quit "Choose a River window manager or a window manager socket, not both.", 1
  if riverPath.len == 0 and riverArgs.len != 0:
    quit "River arguments require a River window manager.", 1
  let managed = managerPath.len != 0 or riverPath.len != 0
  let display = newDisplayServer(
    path, experimentalXdgShell = xdgShell, enableInput = managed, manageWindows = managed
  )
  defer:
    display.close()
  when defined(nimony):
    var river = WaylandHelper()
    defer:
      river.terminate()
    if riverPath.len != 0:
      display.attachWindowManager(river.launch(riverPath, path, riverArgs))
  when defined(lameNativeX11):
    if x11Number >= 0:
      display.listenX11(x11Number)
      echo "DISPLAY=:", x11Number
  when defined(lameWindowManager):
    let manager: WindowManagerHost =
      if managerPath.len == 0:
        nil
      else:
        openWindowManager(managerPath)
    defer:
      manager.close()
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  echo "WAYLAND_DISPLAY=", path
  stdout.flushFile()
  let start = getMonoTime()
  let interval = initDuration(nanoseconds = 1_000_000_000 div 60)
  var nextFrame = start + interval
  while volatileLoad(addr stopping) == Sig_atomic(0):
    when defined(nimony):
      if river.reap():
        stderr.writeLine("River window manager exited")
    if display.windowManagerExitRequested():
      break
    if xdgShell:

      let remaining = (nextFrame - getMonoTime()).inNanoseconds
      let wait =
        if remaining <= 0:
          0'i32
        else:
          int32((remaining + 999_999) div 1_000_000)
      display.step(wait)
      when defined(lameWindowManager):
        manager.step(display)
      let now = getMonoTime()
      if now >= nextFrame:
        display.repaint(uint32((now - start).inMilliseconds and int64(high(uint32))))
        nextFrame = nextFrame + interval
        if nextFrame <= now:
          nextFrame = now + interval
    else:
      display.step(250)

when defined(nimony):
  try:
    main()
  except LameError as err:
    quit err.msg, 1
else:
  main()
