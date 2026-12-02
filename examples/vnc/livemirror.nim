## View-only RFB display driven by completed standalone KMS page flips.

import std/[os, syncio]
from std/posix/posix import S_ISDIR
import lame/[shm, wire]
import lame/private/[oscompat, posixcompat]
import ./rfb
include ../../src/lame/private/errorpragmas

type LiveMirror* = object
  output: VncOutput
  width, height: int
  locked, live: bool

proc close*(mirror: var LiveMirror) =
  mirror.output.close()

proc start*(mirror: var LiveMirror, path: string, width, height: int) {.lameRaises.} =
  var (directory, _) = path.splitPath()
  var info = default(Stat)
  if lstat(directory.cPath, info) != 0 or not S_ISDIR(info.st_mode) or
      info.st_uid != geteuid() or (info.st_mode and Mode(0o777)) != Mode(0o700):
    failWire(
      "The VNC socket requires an existing parent directory owned by your user with mode 0700."
    )
  if not mirror.output.openOutput("LAME standalone desktop"):
    failWire("Could not initialize the RFB server.")
  (mirror.width, mirror.height) =
    if validFrameSize(width, height):
      (width, height)
    else:
      (1, 1)
  if not mirror.output.publishBlack(mirror.width, mirror.height):
    failWire("Could not allocate the initial VNC framebuffer.")
  if not mirror.output.listenPrivate(path):
    failWire("Could not listen on the private VNC socket " & path)

proc blank(mirror: var LiveMirror, width, height: int) =
  if not mirror.output.isOpen():
    return
  if mirror.live or width != mirror.width or height != mirror.height:
    if not mirror.output.publishBlack(width, height):
      mirror.close()
      stderr.writeLine("Could not allocate a blank VNC framebuffer. Mirror closed.")
    mirror.width = width
    mirror.height = height
    mirror.live = false

proc setLock*(mirror: var LiveMirror, locked: bool) =
  if locked and not mirror.locked:
    # A partly sent update cannot be replaced without corrupting its stream.
    mirror.output.disconnectViewers()
    mirror.blank(mirror.width, mirror.height)
  mirror.locked = locked

func eventFd*(mirror: LiveMirror): cint =
  mirror.output.eventFd()

proc update*(
    mirror: var LiveMirror, available, epochChanged: bool, width, height: int
) =
  let validSize = validFrameSize(width, height)
  if not available or epochChanged or mirror.locked or width != mirror.width or
      height != mirror.height:
    if validSize:
      mirror.blank(width, height)
    else:
      mirror.blank(mirror.width, mirror.height)

proc hasViewers*(mirror: LiveMirror): bool =
  mirror.output.hasViewers()

proc needsFrame*(mirror: LiveMirror): bool =
  not mirror.live

proc publish*(mirror: var LiveMirror, snapshot: sink ShmFrame) =
  if mirror.locked:
    return
  if snapshot.pixels.len > 0 and mirror.output.publish(move(snapshot)):
    mirror.live = true
  else:
    mirror.blank(mirror.width, mirror.height)

proc dispatch*(mirror: var LiveMirror) =
  mirror.output.dispatch()
  if mirror.live and not mirror.hasViewers():
    mirror.blank(mirror.width, mirror.height)
