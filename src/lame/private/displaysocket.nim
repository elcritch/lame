## A filesystem Wayland socket and its advisory display-name lock.

import std/[os, oserrors, posix]
from std/nativesockets import createNativeSocket, makeUnixAddr, setBlocking

proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
var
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
    let path = cast[cstring](addr s.address.sun_path[0])
    var info: Stat
    if lstat(path, info) == 0 and info.st_dev == s.device and info.st_ino == s.inode:
      discard unlink(path)
  if s.socketFd >= 0:
    discard posix.close(s.socketFd)
  if s.lockFd >= 0:
    discard posix.close(s.lockFd)

proc `=destroy`(s: EndpointState) {.raises: [].} =
  s.release()

proc `=copy`(target: var EndpointState, source: EndpointState) {.error.}
proc `=dup`(source: EndpointState): EndpointState {.error.}

proc fd*(socket: DisplaySocket): cint =
  socket.socketFd

proc close*(socket: DisplaySocket) {.raises: [].} =
  if socket != nil:
    socket[].release()
    socket.bound = false
    socket.socketFd = -1
    socket.lockFd = -1

proc streamSocket(): SocketHandle =
  result = createNativeSocket(posix.AF_UNIX, posix.SOCK_STREAM, 0, inheritable = false)
  if cint(result) < 0:
    raiseOSError(osLastError())

proc removeStaleSocket(path: string, address: var Sockaddr_un) =
  var info: Stat
  if lstat(path.cstring, info) < 0:
    if errno == ENOENT:
      return
    raiseOSError(osLastError(), path)
  if not S_ISSOCK(info.st_mode) or info.st_uid != geteuid():
    raiseOSError(OSErrorCode(EADDRINUSE), path)
  let probe = streamSocket()
  defer:
    discard posix.close(cint(probe))
  probe.setBlocking(false)
  if connect(probe, cast[ptr SockAddr](addr address), SockLen(sizeof(address))) == 0:
    raiseOSError(OSErrorCode(EADDRINUSE), path)
  if errno != ECONNREFUSED:
    raiseOSError(osLastError(), path)
  if unlink(path.cstring) < 0:
    raiseOSError(osLastError(), path)

proc openDisplaySocket*(path: string): DisplaySocket =
  if not path.isAbsolute or '\0' in path or
      path.len >= sizeof(Sockaddr_un) - offsetOf(Sockaddr_un, sun_path):
    raise newException(
      ValueError, "expected an absolute path that fits in a Unix socket address"
    )
  let endpoint = DisplaySocket(address: makeUnixAddr(path))
  defer:
    if result == nil:
      endpoint.close()
  let lockFd = posix.open(
    (path & ".lock").cstring, O_RDWR or O_CREAT or O_CLOEXEC or noFollow, Mode(0o600)
  )
  if lockFd < 0:
    raiseOSError(osLastError(), path & ".lock")
  endpoint.lockFd = lockFd
  if flock(lockFd, lockExclusive or lockNonblocking) < 0:
    raiseOSError(osLastError(), path & ".lock")
  removeStaleSocket(path, endpoint.address)
  let socket = streamSocket()
  endpoint.socketFd = cint(socket)
  socket.setBlocking(false)
  if bindSocket(
    socket, cast[ptr SockAddr](addr endpoint.address), SockLen(sizeof(Sockaddr_un))
  ) < 0:
    raiseOSError(osLastError(), path)
  var info: Stat
  if lstat(path.cstring, info) < 0:
    raiseOSError(osLastError(), path)
  endpoint.device = info.st_dev
  endpoint.inode = info.st_ino
  endpoint.bound = true
  if posix.listen(socket, 32) < 0:
    raiseOSError(osLastError(), path)
  result = endpoint
