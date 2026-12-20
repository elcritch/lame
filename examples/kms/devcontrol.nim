## A single nonblocking screenshot client. PNG and JSON stay in the MCP process.
import std/[monotimes, oserrors, syncio, times]
from std/posix/posix import mkdir, S_ISDIR, EEXIST
import lame/shm
import lame/private/[displaysocket, oscompat, posixcompat]
import ./devprotocol
include ../../src/lame/private/errorpragmas

proc getpid(): cint {.importc, header: "<unistd.h>".}
proc recv(fd: cint, data: pointer, size: csize_t, flags: cint): int {.
  importc, header: "<sys/socket.h>".}
proc send(fd: cint, data: pointer, size: csize_t, flags: cint): int {.
  importc, header: "<sys/socket.h>".}

type
  Phase = enum
    reading, waiting, writing
  DevControl* = object
    endpoint: DisplaySocket
    peer: cint = -1
    phase: Phase
    started: MonoTime
    serial: uint64
    header: ScreenshotHeader
    frame: ShmFrame
    sent: int

proc start*(control: var DevControl) {.lameRaises.} =
  var directory = devDirectory(geteuid())
  if mkdir(directory.cPath, Mode(0o700)) < 0 and lastErrno() != EEXIST:
    failOs(osLastError(), directory)
  var info = default(Stat)
  if lstat(directory.cPath, info) != 0 or not S_ISDIR(info.st_mode) or
      info.st_uid != geteuid() or (info.st_mode and Mode(0o777)) != Mode(0o700):
    failWire("LAME dev control needs a user-owned mode 0700 directory at " & directory)
  let path = devSocketPath(geteuid(), int(getpid()))
  control.endpoint = openPrivateSocket(path)
  echo "LAME_DEV_SOCKET=", path

proc disconnect(control: var DevControl) =
  if control.peer >= 0:
    discard posixcompat.close(control.peer)
    control.peer = -1
  control.phase = reading
  control.frame = ShmFrame()
  control.sent = 0

proc close*(control: var DevControl) =
  control.disconnect()
  control.endpoint.close()

proc pending*(control: DevControl): uint64 =
  if control.phase == waiting: control.serial else: 0'u64

proc complete*(control: var DevControl, frame: sink ShmFrame) =
  control.header = [uint32(frame.width), uint32(frame.height)]
  control.frame = move(frame)
  control.phase = writing

proc failed(count: int): bool =
  count == 0 or (count < 0 and lastErrno() notin [EAGAIN, EWOULDBLOCK, EINTR])

proc step*(control: var DevControl, available, changed: bool) =
  if control.endpoint == nil:
    return
  if control.peer < 0:
    let fd = cint(accept(SocketHandle(control.endpoint.fd), nil, nil))
    if fd < 0:
      return
    control.peer = fd
    control.started = getMonoTime()
    let flags = fcntl(fd, F_GETFL)
    if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0 or
        fcntl(fd, F_SETFD, FD_CLOEXEC) < 0:
      control.disconnect()
      return
  elif (getMonoTime() - control.started).inSeconds >= 15:
    control.disconnect()
    return
  if control.phase == reading:
    var command = '\0'
    let count = recv(control.peer, addr command, 1, 0)
    if failed(count) or (count > 0 and command != ScreenshotCommand):
      control.disconnect()
      return
    if count < 0:
      return
    inc control.serial
    control.phase = waiting
  if not available or changed:
    # Never finish an earlier frame across a lock, VT switch or output change.
    if control.sent != 0:
      control.disconnect()
      return
    control.complete(ShmFrame())
  if control.phase != writing:
    return
  const headerSize = sizeof(ScreenshotHeader)
  let total = headerSize + control.frame.pixels.len * sizeof(uint32)
  # Bound work per tick even if the client keeps draining the socket.
  var budget = 1024 * 1024
  while control.sent < total and budget > 0:
    var count = 0
    if control.sent < headerSize:
      let header = cast[ptr UncheckedArray[byte]](addr control.header[0])
      count = send(control.peer, addr header[control.sent],
        csize_t(headerSize - control.sent), MSG_NOSIGNAL)
    else:
      let pixels = cast[ptr UncheckedArray[byte]](addr control.frame.pixels[0])
      count = send(control.peer, addr pixels[control.sent - headerSize],
        csize_t(min(budget, total - control.sent)), MSG_NOSIGNAL)
    if count <= 0:
      if failed(count):
        control.disconnect()
      return
    control.sent += count
    budget -= count
  if control.sent == total:
    control.disconnect()
