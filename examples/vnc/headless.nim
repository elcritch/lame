## Persistent software desktop with a local VNC viewer socket.

import std/[cmdline, monotimes, os, strutils, syncio, times, volatile]
from std/posix/posix import S_ISDIR
import lame/[server, shm]
import lame/private/[oscompat, posixcompat]
import ./neatvnc
include ../../src/lame/private/errorpragmas
{.feature: "assumeSync".}

const usage = """Usage: headless-vnc [--size WIDTHxHEIGHT] PRIVATE_RUNTIME_DIRECTORY

Run a persistent LAME desktop. The directory must be absolute and accessible
only by your user. Wayland apps connect to wayland-lame. Local VNC viewers
connect to rfb. The desktop keeps running when the last viewer disconnects.
The default framebuffer size is 1280x720.
"""

var stopping: Sig_atomic

proc stop(signal: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc parseSize(size: string): tuple[width, height: Positive] {.lameRaises.} =
  let parts = size.split('x', 1)
  if parts.len != 2:
    failWire("expected --size WIDTHxHEIGHT")
  var width = 0
  var height = 0
  try:
    width = parseInt(parts[0])
    height = parseInt(parts[1])
  except ErrorCode:
    failWire("expected --size WIDTHxHEIGHT")
  if width <= 0 or height <= 0 or width > MaxShmDimension or height > MaxShmDimension or
      int64(width) * height > MaxShmFrameBytes div sizeof(uint32):
    failWire("framebuffer size is outside the software renderer's limits")
  result = (Positive(width), Positive(height))

proc requirePrivateDirectory(path: string) {.lameRaises.} =
  var directory = path
  var info = default(Stat)
  if not path.isAbsolute or '\0' in path or lstat(directory.cPath, info) != 0 or
      not S_ISDIR(info.st_mode) or info.st_uid != geteuid() or
      (info.st_mode and Mode(0o777)) != Mode(0o700):
    failWire(
      "use an existing private runtime directory owned by your user with mode 0700"
    )

proc main() {.lameRaises.} =
  var dimensions = (width: Positive(1280), height: Positive(720))
  var directory = ""
  case paramCount()
  of 1:
    directory = paramStr(1)
    if directory in ["-h", "--help"]:
      echo usage
      return
  of 3:
    if paramStr(1) != "--size":
      quit usage, 1
    dimensions = parseSize(paramStr(2))
    directory = paramStr(3)
  else:
    quit usage, 1
  requirePrivateDirectory(directory)

  let waylandPath = directory / "wayland-lame"
  let rfbPath = directory / "rfb"
  let display = newDisplayServer(
    waylandPath,
    dimensions.width,
    dimensions.height,
    experimentalXdgShell = true,
    enableInput = true,
  )
  defer:
    display.close()
  var vnc = VncOutput()
  if not vnc.openOutput():
    failWire("could not initialize Neat VNC")
  defer:
    vnc.close()
  if not vnc.publish(display.compose()):
    failWire("could not allocate the initial VNC frame")
  if not vnc.listenPrivate(rfbPath):
    failWire("could not listen on " & rfbPath)

  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  echo "WAYLAND_DISPLAY=", waylandPath
  echo "RFB_SOCKET=", rfbPath
  stdout.flushFile()

  let start = getMonoTime()
  let refreshInterval = initDuration(nanoseconds = 1_000_000_000 div 60)
  var nextFrame = start + refreshInterval
  var lastRevision = display.sceneRevision()
  while volatileLoad(addr stopping) == Sig_atomic(0):
    let remaining = (nextFrame - getMonoTime()).inNanoseconds
    let wait = int32((max(remaining, 0) + 999_999) div 1_000_000)
    # Turn Wayland and AML on one thread. The Wayland poll is bounded by the
    # next repaint, so even an idle desktop services RFB without a busy loop.
    display.step(wait)
    vnc.dispatch()
    let now = getMonoTime()
    if now >= nextFrame:
      let revision = display.sceneRevision()
      if revision != lastRevision:
        let damage = display.outputGeometry().physicalDamage(display.takeSceneDamage())
        if not vnc.publish(display.compose(), damage):
          failWire("could not publish the updated VNC frame")
        lastRevision = revision
      let timeMs = uint32((now - start).inMilliseconds and int64(high(uint32)))
      display.repaint(timeMs)
      nextFrame = nextFrame + refreshInterval
      if nextFrame <= now:
        nextFrame = now + refreshInterval

try:
  main()
except LameError as err:
  quit err.msg, 1
