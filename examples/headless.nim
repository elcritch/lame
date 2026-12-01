## Run with an absolute socket path, or set XDG_RUNTIME_DIR.

import std/[monotimes, os, times, volatile]
import lame/server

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
  var xdgShell = false
  for i in 1 .. paramCount():
    let arg = paramStr(i)
    if arg == "--xdg-shell":
      xdgShell = true
    elif path.len == 0:
      path = arg
    else:
      quit "Usage: headless [--xdg-shell] [absolute-socket-path]", 1
  if path.len == 0:
    let runtime = getEnv("XDG_RUNTIME_DIR")
    if runtime.len == 0:
      quit "Set XDG_RUNTIME_DIR or pass an absolute socket path.", 1
    path = runtime / "wayland-nim-test"
  let display = newDisplayServer(path, experimentalXdgShell = xdgShell)
  defer:
    display.close()
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  echo "WAYLAND_DISPLAY=", path
  stdout.flushFile()
  let start = getMonoTime()
  let interval = initDuration(nanoseconds = 1_000_000_000 div 60)
  var nextFrame = start + interval
  while volatileLoad(addr stopping) == Sig_atomic(0):
    if xdgShell:
      let remaining = (nextFrame - getMonoTime()).inNanoseconds
      let wait =
        if remaining <= 0:
          0'i32
        else:
          int32((remaining + 999_999) div 1_000_000)
      display.step(wait)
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
