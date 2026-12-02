## Filesystem Unix socket addresses use the target C library's layout.

when defined(nimony):
  from std/posix/posix import AF_UNIX, TSa_Family
else:
  from std/posix import AF_UNIX, TSa_Family
  import ./errors

import ./oscompat
include ./errorpragmas

type UnixAddress* {.importc: "struct sockaddr_un", header: "<sys/un.h>".} = object
  sun_family: TSa_Family
  # C supplies the array layout. Nim only needs access to its first element.
  sun_path*: array[1, char]

let unixPathCapacity {.
  importc: "sizeof(((struct sockaddr_un *)0)->sun_path)", header: "<sys/un.h>"
.}: csize_t

proc copyPath(
  dest: pointer, source: cstring, count: csize_t
): pointer {.importc: "memcpy", header: "<string.h>".}

proc unixPathFits*(path: string): bool =
  csize_t(path.len) < unixPathCapacity and '\0' notin path

proc initUnixAddress*(address: var UnixAddress, path: string): bool =
  if not unixPathFits(path):
    return false
  address = default(UnixAddress)
  address.sun_family = TSa_Family(AF_UNIX)
  var nativePath = path
  discard copyPath(addr address.sun_path[0], nativePath.cPath, csize_t(path.len + 1))
  true

proc makeUnixAddress*(
    path: string, errorMessage = "Unix socket path does not fit in a Unix address"
): UnixAddress {.lameRaises.} =
  result = default(UnixAddress)
  if not initUnixAddress(result, path):
    failWire(errorMessage)
