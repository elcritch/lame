## Copy a host-order ARGB frame into a Wayland shared-memory pixel buffer.

import ../shm

when defined(nimony):
  const bigEndianHost = defined(bigEndian)
else:
  const bigEndianHost = cpuEndian == bigEndian

when bigEndianHost:
  import std/endians

proc scaleShmPixels*(
    frame: ShmFrame, width, height: int, output: var seq[uint32]
): bool =
  ## The caller validates both sizes. Resizes the image with nearest-neighbor
  ## sampling and stores each word in the little-endian order required by wl_shm.
  let count = width * height
  output.setLen(count)
  if output.len != count:
    return false
  for y in 0 ..< height:
    let sourceRow = (y * frame.height div height) * frame.width
    for x in 0 ..< width:
      let pixel = frame.pixels[sourceRow + x * frame.width div width]
      let index = y * width + x
      when bigEndianHost:
        littleEndian32(addr output[index], addr pixel)
      else:
        output[index] = pixel
  true
