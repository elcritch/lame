## Timestamp data shared by the display and its presentation backend.

type PresentationSample* = object
  ## Times are measured in the display's advertised POSIX clock domain.
  seconds*, sequence*: uint64
  nanoseconds*, refresh*, flags*: uint32
