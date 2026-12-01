## Preserve errno and its description on systems with Nimony's enum OS errors.

import std/oserrors
include ./errorpragmas

when defined(nimony):
  from std/posix/posix import strerror

  proc osErrorMsg*(code: OSErrorCode): string =
    strerror(cint(code)).fromCString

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
