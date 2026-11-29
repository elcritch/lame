## Run with an absolute socket path, or set XDG_RUNTIME_DIR.

import std/[os, posix]
import lame/server

var stopping {.volatile.}: Sig_atomic
proc stop(signal: cint) {.noconv.} =
  stopping = 1

proc main() =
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
  while stopping == 0:
    display.step(250)

main()
