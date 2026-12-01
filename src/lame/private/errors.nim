## Exceptions carrying Wayland or system error details under either compiler.

when defined(nimony):
  type
    LameError* = ref object of Exception
    WireError* = ref object of LameError
    LameOsError* = ref object of LameError
      errorCode*: int32 ## The errno reported by the failed operation.

    LameIoError* = ref object of LameError

else:
  type
    LameError* = CatchableError
    WireError* = ValueError
    LameOsError* = OSError
    LameIoError* = IOError

template failWire*(message: string): untyped =
  when defined(nimony):
    raise WireError(msg: message)
  else:
    raise newException(ValueError, message)

template failIo*(message: string): untyped =
  when defined(nimony):
    raise LameIoError(msg: message)
  else:
    raise newException(IOError, message)
