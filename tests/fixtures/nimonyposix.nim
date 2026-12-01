## Additional POSIX calls used to set up or check test fixtures.

import lame/private/posixcompat
export posixcompat

from std/posix/posix import O_RDONLY, O_WRONLY, SEEK_SET, SEEK_CUR
export O_RDONLY, O_WRONLY, SEEK_SET, SEEK_CUR

let
  SHUT_WR* {.importc, header: "<sys/socket.h>".}: cint
  SO_SNDBUF* {.importc, header: "<sys/socket.h>".}: cint

proc socketpair*(
  domain, kind, protocol: cint, fds: var array[2, cint]
): cint {.importc, header: "<sys/socket.h>".}

proc shutdown*(
  fd: SocketHandle, direction: cint
): cint {.importc, header: "<sys/socket.h>".}

proc pipe*(fds: var array[2, cint]): cint {.importc, header: "<unistd.h>".}
proc dup*(fd: cint): cint {.importc, header: "<unistd.h>".}
proc read*(fd: cint, address: pointer, size: int): int {.importc, header: "<unistd.h>".}
proc write*(
  fd: cint, address: pointer, size: int
): int {.importc, header: "<unistd.h>".}

proc pwrite*(
  fd: cint, address: pointer, size: int, offset: Off
): int {.importc, header: "<unistd.h>".}

proc ftruncate*(fd: cint, size: Off): cint {.importc, header: "<unistd.h>".}
proc lseek*(fd: cint, offset: Off, whence: cint): Off {.importc, header: "<unistd.h>".}
