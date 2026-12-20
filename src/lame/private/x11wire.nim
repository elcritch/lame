## Little-endian X11 core protocol fields and event masks.

const
  root* = 0x100'u32
  visual* = 0x101'u32
  colormap* = 0x102'u32
  idSpan* = 0x200000'u32
  idMask* = idSpan - 1
  maxRequest* = 16384
  exposureMask* = 1'u32 shl 15
  structureMask* = 1'u32 shl 17
  resizeRedirectMask* = 1'u32 shl 18
  substructureMask* = 1'u32 shl 19
  redirectMask* = 1'u32 shl 20
  focusMask* = 1'u32 shl 21
  propertyMask* = 1'u32 shl 22

func u16*(data: openArray[byte], i: int): int =
  int(data[i]) or (int(data[i + 1]) shl 8)

func s16*(data: openArray[byte], i: int): int =
  cast[int16](uint16(data.u16(i))).int

func u32*(data: openArray[byte], i: int): uint32 =
  uint32(data.u16(i)) or (uint32(data.u16(i + 2)) shl 16)

proc put16*(data: var openArray[byte], i, n: int) =
  data[i] = byte(n and 255)
  data[i + 1] = byte((n shr 8) and 255)

proc put32*(data: var openArray[byte], i: int, n: uint32) =
  data.put16(i, int(n and 65535))
  data.put16(i + 2, int(n shr 16))

func padded*(size: int): int = (size + 3) and not 3

func validValues*(mask, supported: uint32, size, base: int): bool =
  if (mask and not supported) != 0:
    return false
  var bits = mask
  var bytes = base
  while bits != 0:
    bits = bits and (bits - 1)
    bytes += 4
  size == bytes

func value*(data: openArray[byte], offset: int, mask, bit: uint32, fallback: uint32): uint32 =
  if (mask and bit) == 0:
    return fallback
  var lower = mask and (bit - 1)
  var pos = offset
  while lower != 0:
    lower = lower and (lower - 1)
    pos += 4
  data.u32(pos)

func fieldString*(data: openArray[byte], offset, count: int): string =
  result = newString(count)
  for i in 0 ..< count:
    result[i] = char(data[offset + i])
