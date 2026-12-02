## Persistent software desktop with a local VNC viewer socket.

import std/[cmdline, monotimes, os, strutils, syncio, times, volatile]
from std/posix/posix import S_ISDIR
import lame/[server, shm]
import lame/private/[oscompat, posixcompat]
import ./[control, rfb]
include ../../src/lame/private/errorpragmas
{.feature: "assumeSync".}

const usage =
  """Usage: headless-vnc [--size WIDTHxHEIGHT] [--control] PRIVATE_RUNTIME_DIRECTORY

Run a persistent LAME desktop. The directory must be absolute and accessible
only by your user. Wayland apps connect to wayland-lame. Local VNC viewers
connect to rfb. The desktop keeps running when the last viewer disconnects.
The default framebuffer size is 1280x720.

Use --control to enable a virtual Wayland keyboard and pointer for one viewer.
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
  var allowControl = false
  var i = 1
  while i <= paramCount():
    let argument = paramStr(i)
    case argument
    of "-h", "--help":
      echo usage
      return
    of "--control":
      allowControl = true
    of "--size":
      inc i
      if i > paramCount():
        quit usage, 1
      dimensions = parseSize(paramStr(i))
    else:
      if directory.len != 0:
        quit usage, 1
      directory = argument
    inc i
  if directory.len == 0:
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
  var remoteControl = VncControl()
  defer:
    remoteControl.close()
  var vnc = VncOutput()
  if not vnc.openOutput():
    failWire("could not initialize the RFB server")
  defer:
    vnc.close()
  if allowControl:
    remoteControl.install(vnc, display, directory)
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
  var locked = false
  while volatileLoad(addr stopping) == Sig_atomic(0):
    let remaining = (nextFrame - getMonoTime()).inNanoseconds
    let wait = int32((max(remaining, 0) + 999_999) div 1_000_000)
    display.step(wait, wakeFd = vnc.eventFd())
    if allowControl:
      remoteControl.syncLock()
    let sessionLocked = display.sessionLocked()
    if sessionLocked and not locked:
      vnc.disconnectViewers()
      if not vnc.publishBlack(dimensions.width, dimensions.height):
        failWire("could not blank the VNC frame")
    if locked and not sessionLocked:
      if not vnc.publish(display.compose()):
        failWire("could not publish the unlocked VNC frame")
    locked = sessionLocked
    vnc.dispatch()
    let now = getMonoTime()
    if now >= nextFrame:
      let revision = display.sceneRevision()
      if revision != lastRevision and not locked:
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
