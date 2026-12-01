## Run LAME inside an existing Wayland compositor with a private client socket.

{.feature: "assumeSync".}

import std/[cmdline, envvars, monotimes, syncio, times, volatile]
import lame/[server, waylandwindow]
import lame/private/posixcompat
include ../src/lame/private/errorpragmas

const
  width = 640
  height = 480

var stopping: Sig_atomic
proc stop(sig: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc downstreamPath(): string {.lameRaises.} =
  case paramCount()
  of 0:
    let runtime = getEnv("XDG_RUNTIME_DIR")
    if runtime.len == 0:
      failWire("Set XDG_RUNTIME_DIR or pass an absolute downstream socket path.")
    result = runtime & "/lame-nested"
  of 1:
    result = paramStr(1)
  else:
    failWire("Usage: lame-nested [absolute-downstream-socket-path]")

proc run() {.lameRaises.} =
  let path = downstreamPath()
  let display = newDisplayServer(path, width, height, experimentalXdgShell = true)
  defer:
    display.close()
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  let window =
    openWaylandWindow(width, height, "LAME nested display", "org.lame.nested")
  defer:
    window.close()
  echo "WAYLAND_DISPLAY=", path
  stdout.flushFile()

  let start = getMonoTime()
  while volatileLoad(addr stopping) == Sig_atomic(0) and not window.closed:
    window.dispatch(16)
    display.step(0)
    if window.canPresent() and window.present(display.compose()):
      let time = (getMonoTime() - start).inMilliseconds and int64(high(uint32))
      display.repaint(uint32(time))

try:
  run()
except LameError as error:
  quit error.msg, 1
