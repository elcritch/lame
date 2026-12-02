## POSIX declarations used by the C backend that Nimony 0.6.4 lacks.
## C headers supply the layouts and ancillary-data macros for the target ABI.

from std/posix/posix import
  SocketHandle, SockLen, TSa_Family, Dev, Ino, Mode, Off, Sighandler, AF_UNIX, O_RDWR,
  O_CREAT, O_NONBLOCK, F_GETFL, F_SETFL, close, unlink, S_ISREG, S_ISSOCK, EBADF,
  EAGAIN, EWOULDBLOCK, EINTR, ENOENT, EADDRINUSE, ECONNREFUSED, ECONNABORTED, EMFILE,
  ENFILE
export
  SocketHandle, SockLen, TSa_Family, Dev, Ino, Mode, Off, Sighandler, AF_UNIX, O_RDWR,
  O_CREAT, O_NONBLOCK, F_GETFL, F_SETFL, close, unlink, S_ISREG, S_ISSOCK, EBADF,
  EAGAIN, EWOULDBLOCK, EINTR, ENOENT, EADDRINUSE, ECONNREFUSED, ECONNABORTED, EMFILE,
  ENFILE

type
  SockAddr* {.importc: "struct sockaddr", header: "<sys/socket.h>".} = object
  Sockaddr_storage* {.importc: "struct sockaddr_storage", header: "<sys/socket.h>".} = object
    ss_family*: TSa_Family

  Sockaddr_un* {.importc: "struct sockaddr_un", header: "<sys/un.h>".} = object
    when defined(bsd) or defined(macosx):
      sun_len*: uint8
    sun_family*: TSa_Family
    when defined(bsd) or defined(macosx):
      sun_path*: array[104, char]
    else:
      sun_path*: array[108, char]

  Stat* {.importc: "struct stat", header: "<sys/stat.h>".} = object
    st_dev*: Dev
    st_ino*: Ino
    st_uid*: cuint
    st_mode*: Mode
    st_size*: Off

  IOVec* {.importc: "struct iovec", header: "<sys/uio.h>".} = object
    iov_base*: nil pointer
    iov_len*: csize_t

  Tmsghdr* {.importc: "struct msghdr", header: "<sys/socket.h>".} = object
    msg_iov*: nil ptr IOVec
    when defined(linux):
      msg_iovlen*, msg_controllen*: csize_t
    else:
      msg_iovlen*: cint
      msg_controllen*: SockLen
    msg_control*: nil pointer
    msg_flags*: cint

  CmsgHdr* {.importc: "struct cmsghdr", header: "<sys/socket.h>".} = object
    when defined(linux):
      cmsg_len*: csize_t
    else:
      cmsg_len*: SockLen
    cmsg_level*, cmsg_type*: cint

  TPollfd* {.importc: "struct pollfd", header: "<poll.h>".} = object
    fd*: cint
    events*, revents*: cshort

  Tnfds* {.importc: "nfds_t", header: "<poll.h>".} = culong
  Sig_atomic* {.importc: "sig_atomic_t", header: "<signal.h>".} = cint

# Imported constants are C macros, so the C SDK supplies their values.
{.push header: "<sys/socket.h>".}
let
  SOCK_STREAM* {.importc.}: cint
  SOL_SOCKET* {.importc.}: cint
  SO_TYPE* {.importc.}: cint
  SCM_RIGHTS* {.importc.}: cint
  MSG_CTRUNC* {.importc.}: cint
  MSG_NOSIGNAL* {.importc.}: cint
when defined(macosx):
  let SO_NOSIGPIPE* {.importc.}: cint
when defined(linux):
  let SOCK_CLOEXEC* {.importc.}: cint
proc socket*(domain, kind, protocol: cint): SocketHandle {.importc.}
proc bindSocket*(
  fd: SocketHandle, address: ptr SockAddr, length: SockLen
): cint {.importc: "bind".}

proc connect*(
  fd: SocketHandle, address: ptr SockAddr, length: SockLen
): cint {.importc.}

proc listen*(fd: SocketHandle, backlog: cint): cint {.importc.}
proc accept*(
  fd: SocketHandle, address: nil ptr SockAddr, length: nil ptr SockLen
): SocketHandle {.importc.}

proc getpeername*(
  fd: SocketHandle, address: ptr SockAddr, length: ptr SockLen
): cint {.importc.}

proc getsockopt*(
  fd: SocketHandle, level, option: cint, value: pointer, length: ptr SockLen
): cint {.importc.}

proc setsockopt*(
  fd: SocketHandle, level, option: cint, value: pointer, length: SockLen
): cint {.importc.}

proc recvmsg*(fd: SocketHandle, message: ptr Tmsghdr, flags: cint): int {.importc.}
proc sendmsg*(fd: SocketHandle, message: ptr Tmsghdr, flags: cint): int {.importc.}
proc CMSG_LEN*(size: csize_t): csize_t {.importc.}
proc CMSG_SPACE*(size: csize_t): csize_t {.importc.}
proc CMSG_FIRSTHDR*(message: ptr Tmsghdr): nil ptr CmsgHdr {.importc.}
proc CMSG_NXTHDR*(
  message: ptr Tmsghdr, header: ptr CmsgHdr
): nil ptr CmsgHdr {.importc.}

proc CMSG_DATA*(header: ptr CmsgHdr): pointer {.importc.}
{.pop.}

{.push header: "<poll.h>".}
let
  POLLIN* {.importc.}: cshort
  POLLOUT* {.importc.}: cshort
  POLLERR* {.importc.}: cshort
  POLLHUP* {.importc.}: cshort
  POLLNVAL* {.importc.}: cshort
proc poll*(fds: ptr TPollfd, count: Tnfds, timeout: cint): cint {.importc.}
{.pop.}

{.push header: "<fcntl.h>".}
let
  O_CLOEXEC* {.importc.}: cint
  F_GETFD* {.importc.}: cint
  F_SETFD* {.importc.}: cint
  FD_CLOEXEC* {.importc.}: cint
  O_ACCMODE* {.importc.}: cint
  O_APPEND* {.importc.}: cint
# Keep libc's variadic prototype for the mode argument on Apple arm64.
proc open*(path: cstring, flags: cint): cint {.importc, varargs.}
proc fcntl*(fd, command: cint): cint {.importc, varargs.}
{.pop.}
proc fstat*(fd: cint, info: var Stat): cint {.importc, header: "<sys/stat.h>".}
proc lstat*(path: cstring, info: var Stat): cint {.importc, header: "<sys/stat.h>".}
proc pread*(
  fd: cint, address: pointer, count: int, offset: Off
): int {.importc, header: "<unistd.h>".}

proc pwrite*(
  fd: cint, address: pointer, count: int, offset: Off
): int {.importc, header: "<unistd.h>".}

proc geteuid*(): cuint {.importc, header: "<unistd.h>".}
let
  SIGHUP* {.importc, header: "<signal.h>".}: cint
  SIGINT* {.importc, header: "<signal.h>".}: cint
  SIGTERM* {.importc, header: "<signal.h>".}: cint
proc signal*(
  sig: cint, handler: Sighandler
): Sighandler {.importc, header: "<signal.h>".}

func makeUnixAddr*(path: string): Sockaddr_un =
  result = default(Sockaddr_un)
  result.sun_family = TSa_Family(AF_UNIX)
  for i, character in path:
    result.sun_path[i] = character
