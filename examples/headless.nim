## Run with an absolute socket path, or set XDG_RUNTIME_DIR.

import std/[os, volatile]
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
  var path: string
  case paramCount()
  of 0:
    let runtime = getEnv("XDG_RUNTIME_DIR")
    if runtime.len == 0:
      quit "Set XDG_RUNTIME_DIR or pass an absolute socket path.", 1
    path = runtime / "wayland-nim-test"
  of 1:
    path = paramStr(1)
  else:
    quit "Usage: headless [absolute-socket-path]", 1
  let display = newDisplayServer(path)
  defer:
    display.close()
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  echo "WAYLAND_DISPLAY=", path
  stdout.flushFile()
  while volatileLoad(addr stopping) == Sig_atomic(0):
    display.step(250)

when defined(nimony):
  try:
    main()
  except LameError as err:
    quit err.msg, 1
else:
  main()
