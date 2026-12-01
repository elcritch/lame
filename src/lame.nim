## Wayland protocol codecs and the POSIX display server.

import lame/[protocol, wire]
export protocol, wire

when not defined(posix):
  {.error: "Lame only works on POSIX".}

import lame/[server, shm]
export server, shm

from lame/private/errors import LameError, WireError, LameOsError, LameIoError
export LameError, WireError, LameOsError, LameIoError
