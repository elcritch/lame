## CBOR representation of the window list returned by managedWindows.

import cborious
from ./server import ManagedWindow

export CborException

when defined(nimony):
  {.push raises: CborException.}

proc encodeWindowInventory*(windows: seq[ManagedWindow]): string =
  ## Encodes the list as an array of canonical maps keyed by window field names.
  toCbor(windows, {CborObjToMap, CborCanonical})

proc decodeWindowInventory*(data: sink string): seq[ManagedWindow] =
  ## Decodes window metadata for a host-side window manager.
  fromCbor(data, seq[ManagedWindow])

when defined(nimony):
  {.pop.}
