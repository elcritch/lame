## A filesystem Wayland socket and its advisory display-name lock.

when defined(nimony):
  {.feature: "lenientnils".}

import std/[os, oserrors]
when defined(nimony):
  import ./posixcompat as systemPosix
else:
  import std/posix as systemPosix
when not defined(nimony):
  import ./errors
include ./errorpragmas
import ./oscompat
when not defined(nimony):
  from std/nativesockets import createNativeSocket, makeUnixAddr, setBlocking

proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
let
  lockExclusive {.importc: "LOCK_EX", header: "<sys/file.h>".}: cint
  lockNonblocking {.importc: "LOCK_NB", header: "<sys/file.h>".}: cint
  noFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

type
  EndpointState = object
    address: Sockaddr_un
    socketFd: cint = -1
    lockFd: cint = -1
    device: Dev
    inode: Ino
    bound: bool

  DisplaySocket* = ref EndpointState

proc release(s: EndpointState) {.raises: [].} =
  if s.bound:
    when defined(nimony):
      let path = cast[cstring not nil](addr s.address.sun_path[0])
    else:
      let path = cast[cstring](addr s.address.sun_path[0])
    var info = default(Stat)
    if lstat(path, info) == 0 and info.st_dev == s.device and info.st_ino == s.inode:
      discard unlink(path)
  if s.socketFd >= 0:
    discard systemPosix.close(s.socketFd)
  if s.lockFd >= 0:
    discard systemPosix.close(s.lockFd)

proc `=destroy`(s: EndpointState) {.raises: [].} =
  s.release()

proc `=wasMoved`(s: var EndpointState) =
  s.bound = false
  s.socketFd = -1
  s.lockFd = -1

proc `=copy`(target: var EndpointState, source: EndpointState) {.error.}
proc `=dup`(source: EndpointState): EndpointState {.error.}

proc fd*(socket: DisplaySocket): cint =
  socket.socketFd

proc close*(socket: DisplaySocket) {.raises: [].} =
  if socket != nil:
    socket[].release()
    `=wasMoved`(socket[])

proc streamSocket(): SocketHandle {.lameRaises.} =
  when defined(nimony):
    when defined(linux):
      result = systemPosix.socket(AF_UNIX, SOCK_STREAM or SOCK_CLOEXEC, 0)
    else:
      result = systemPosix.socket(AF_UNIX, SOCK_STREAM, 0)
  else:
    result = createNativeSocket(
      systemPosix.AF_UNIX, systemPosix.SOCK_STREAM, 0, inheritable = false
    )
  if cint(result) < 0:
    failOs(osLastError())
  when defined(nimony) and not defined(linux):
    if fcntl(result, F_SETFD, FD_CLOEXEC) < 0:
      let error = osLastError()
      discard systemPosix.close(result)
      failOs(error)

template setNonblocking(socket: SocketHandle) =
  when defined(nimony):
    let flags = fcntl(socket, F_GETFL)
    if flags < 0 or fcntl(socket, F_SETFL, flags or O_NONBLOCK) < 0:
      failOs(osLastError())
  else:
    socket.setBlocking(false)

proc removeStaleSocket(path: string, address: var Sockaddr_un) {.lameRaises.} =
  var info = default(Stat)
  var nativePath = path
  if lstat(nativePath.cPath, info) < 0:
    if lastErrno() == ENOENT:
      return
    failOs(osLastError(), path)
  if not S_ISSOCK(info.st_mode) or info.st_uid != geteuid():
    failOs(OSErrorCode(EADDRINUSE), path)
  let probe = streamSocket()
  defer:
    discard systemPosix.close(cint(probe))
  setNonblocking(probe)
  if connect(probe, cast[ptr SockAddr](addr address), SockLen(sizeof(address))) == 0:
    failOs(OSErrorCode(EADDRINUSE), path)
  if lastErrno() != ECONNREFUSED:
    failOs(osLastError(), path)
  if unlink(nativePath.cPath) < 0:
    failOs(osLastError(), path)

proc openDisplaySocket*(path: string): DisplaySocket {.lameRaises.} =
  const pathCapacity = default(Sockaddr_un).sun_path.len
  if not path.isAbsolute or '\0' in path or path.len >= pathCapacity:
    failWire("expected an absolute path that fits in a Unix socket address")
  let endpoint = DisplaySocket(address: makeUnixAddr(path), socketFd: -1, lockFd: -1)
  var opened = false
  defer:
    if not opened:
      endpoint.close()
  var lockPath = path & ".lock"
  let lockFd = systemPosix.open(
    lockPath.cPath, O_RDWR or O_CREAT or O_CLOEXEC or noFollow, Mode(0o600)
  )
  if lockFd < 0:
    failOs(osLastError(), path & ".lock")
  endpoint.lockFd = lockFd
  if flock(lockFd, lockExclusive or lockNonblocking) < 0:
    failOs(osLastError(), path & ".lock")
  removeStaleSocket(path, endpoint.address)
  let socket = streamSocket()
  endpoint.socketFd = cint(socket)
  setNonblocking(socket)
  if bindSocket(
    socket, cast[ptr SockAddr](addr endpoint.address), SockLen(sizeof(Sockaddr_un))
  ) < 0:
    failOs(osLastError(), path)
  var info = default(Stat)
  var nativePath = path
  if lstat(nativePath.cPath, info) < 0:
    failOs(osLastError(), path)
  endpoint.device = info.st_dev
  endpoint.inode = info.st_ino
  endpoint.bound = true
  if systemPosix.listen(socket, 32) < 0:
    failOs(osLastError(), path)
  opened = true
  result = endpoint
