## Reserve a filesystem X display without removing another server's files.

import std/[oserrors, strutils]
when defined(nimony):
  from std/posix/posix import S_ISDIR, link, write
  import ./posixcompat as systemPosix
else:
  import std/posix as systemPosix
  import ./errors
import ./[displaysocket, oscompat]
include ./errorpragmas

proc mkstemp(path: cstring): cint {.importc, header: "<stdlib.h>".}
proc fchmod(fd: cint, mode: Mode): cint {.importc, header: "<sys/stat.h>".}
proc getpid(): cint {.importc, header: "<unistd.h>".}

type
  LockState = object
    path: string
    dev: Dev
    ino: Ino

  DisplayLock* = ref LockState

proc release(state: LockState) =
  if state.path.len > 0:
    var path = state.path
    var info = default(Stat)
    if lstat(path.cPath, info) == 0 and info.st_dev == state.dev and
        info.st_ino == state.ino:
      discard unlink(path.cPath)

proc `=destroy`(state: LockState) =
  state.release()
  `=destroy`(state.path)

proc `=wasMoved`(state: var LockState) =
  `=wasMoved`(state.path)

proc `=copy`(dst: var LockState, src: LockState) {.error.}
proc `=dup`(src: LockState): LockState {.error.}

proc reserveDisplay*(number: int): DisplayLock {.lameRaises.} =
  if number < 0 or number > 65535:
    failWire("X11 display number must be between 0 and 65535")
  var directory = "/tmp/.X11-unix"
  var info = default(Stat)
  if lstat(directory.cPath, info) != 0 or not S_ISDIR(info.st_mode) or
      (info.st_uid != 0 and info.st_uid != geteuid()) or
      ((info.st_mode and Mode(0o022)) != 0 and (info.st_mode and Mode(0o1000)) == 0):
    failWire(
      "X11 needs a trusted /tmp/.X11-unix directory with sticky shared permissions"
    )
  var path = "/tmp/.X" & $number & "-lock"
  # Publish a complete traditional PID file atomically, as an X server may
  # inspect its contents to decide whether it is stale.
  var temporary = path & ".XXXXXX"
  let fd = mkstemp(temporary.cPath)
  if fd < 0:
    failOs(osLastError(), temporary)
  defer:
    discard unlink(temporary.cPath)
    discard systemPosix.close(fd)
  var pid = align($int(getpid()), 10) & "\n"
  if write(fd, cast[pointer](pid.cPath), pid.len) != pid.len or fstat(fd, info) < 0:
    failOs(osLastError(), temporary)
  if fchmod(fd, Mode(0o444)) < 0 or link(temporary.cPath, path.cPath) < 0:
    failOs(osLastError(), path)
  DisplayLock(path: path, dev: info.st_dev, ino: info.st_ino)

proc listenOnDisplay*(number: int): DisplaySocket {.lameRaises.} =
  openExclusiveSocket("/tmp/.X11-unix/X" & $number)

proc close*(lock: DisplayLock) =
  lock[].release()
  lock.path = ""

when defined(linux):
  type Credentials {.importc: "struct ucred", header: "<sys/socket.h>".} = object
    uid: cuint

  let peerCred {.importc: "SO_PEERCRED", header: "<sys/socket.h>".}: cint
else:
  proc getpeereid(fd: cint, uid, gid: var cuint): cint {.importc, header: "<unistd.h>".}

proc sameUser*(fd: cint): bool =
  when defined(linux):
    var credentials = default(Credentials)
    var size = SockLen(sizeof(credentials))
    getsockopt(SocketHandle(fd), SOL_SOCKET, peerCred, addr credentials, addr size) == 0 and
      size == SockLen(sizeof(credentials)) and credentials.uid == geteuid()
  else:
    var uid = 0.cuint
    var gid = 0.cuint
    getpeereid(fd, uid, gid) == 0 and uid == geteuid()
