## Preserve errno and its description on systems with Nimony's enum OS errors.

import std/oserrors
include ./errorpragmas

when defined(nimony):
  from std/posix/posix import strerror
  from ./posixcompat import fcntl, EINTR

  proc osErrorMsg*(code: OSErrorCode): string =
    strerror(cint(code)).fromCString

else:
  from std/posix import fcntl, EINTR

proc failOs*(code: OSErrorCode, context = "") {.lameRaises, noreturn.} =
  when defined(nimony):
    let description = osErrorMsg(code)
    let message =
      if context.len == 0:
        description
      else:
        context & ": " & description
    raise LameOsError(msg: message, errorCode: int32(code))
  else:
    raiseOSError(code, context)

template cPath*(path: var string): untyped =
  when defined(nimony): path.toCString else: path.cstring

template lastErrno*(): cint =
  cint(osLastError())

# Some Nim POSIX modules bind F_DUPFD_CLOEXEC to F_DUPFD.
let dupCloexec {.importc: "F_DUPFD_CLOEXEC", header: "<fcntl.h>".}: cint

proc duplicateFd*(fd: cint): cint =
  result = fcntl(fd, dupCloexec, 0.cint)
  while result < 0 and lastErrno() == EINTR:
    result = fcntl(fd, dupCloexec, 0.cint)
