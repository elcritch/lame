## Direct picture formats and premultiplied pixel operations for X11 RENDER.

import ./x11wire

const
  renderOpcode* = 129'u8
  badPictFormat* = 129'u8
  badPicture* = 130'u8
  badPictOp* = 131'u8
  a1Format* = 0x103'u32
  a4Format* = 0x104'u32
  a8Format* = 0x105'u32
  rgbFormat* = 0x106'u32
  argbFormat* = 0x107'u32
  pictureFormats* = [a1Format, a4Format, a8Format, rgbFormat, argbFormat]
  pictureDepths* = [1'u8, 4, 8, 24, 32]

func formatDepth*(format: uint32): byte =
  if format >= a1Format and format <= argbFormat:
    pictureDepths[int(format - a1Format)]
  else:
    0'u8

func strideForDepth*(width: int, depth: byte): int =
  case depth
  of 1: 4 * ((width + 31) div 32)
  of 4: padded((width + 1) div 2)
  of 8: padded(width)
  else: width * 4

proc formatData*(): seq[byte] =
  const screen = pictureFormats.len * 28
  result = newSeq[byte](screen + 8 + pictureDepths.len * 8 + 8)
  for i, format in pictureFormats:
    let offset = i * 28
    result.put32(offset, format)
    result[offset + 4] = 1 # Direct.
    result[offset + 5] = pictureDepths[i]
    if format in [rgbFormat, argbFormat]:
      result.put16(offset + 8, 16)
      result.put16(offset + 10, 255)
      result.put16(offset + 12, 8)
      result.put16(offset + 14, 255)
      result.put16(offset + 18, 255)
    case format
    of a1Format: result.put16(offset + 22, 1)
    of a4Format: result.put16(offset + 22, 15)
    of a8Format: result.put16(offset + 22, 255)
    of argbFormat:
      result.put16(offset + 20, 24)
      result.put16(offset + 22, 255)
    else: discard
  result.put32(screen, uint32(pictureDepths.len))
  result.put32(screen + 4, rgbFormat)
  var offset = screen + 8
  for depth in pictureDepths:
    result[offset] = depth
    if depth == 24:
      result.put16(offset + 2, 1)
      result.put32(offset + 8, visual)
      result.put32(offset + 12, rgbFormat)
      offset += 8
    offset += 8

func renderColor*(data: openArray[byte], offset: int): uint32 =
  (uint32(data.u16(offset + 6) shr 8) shl 24) or
    (uint32(data.u16(offset) shr 8) shl 16) or
    (uint32(data.u16(offset + 2) shr 8) shl 8) or uint32(data.u16(offset + 4) shr 8)

func alphaScale*(pixel, alpha: uint32): uint32 =
  result = 0
  for shift in [0, 8, 16, 24]:
    let value = ((pixel shr shift) and 255) * alpha
    result = result or (((value + 127) div 255) shl shift)

func addChannels(left, right: uint32): uint32 =
  result = 0
  for shift in [0, 8, 16, 24]:
    let value = ((left shr shift) and 255) + ((right shr shift) and 255)
    result = result or (min(255'u32, value) shl shift)

func blend*(source, dest: uint32, op: byte): uint32 =
  let sa = source shr 24
  let da = dest shr 24
  let (sf, df) = case op
    of 0: (0'u32, 0'u32) # Clear
    of 1: (255'u32, 0'u32) # Src
    of 2: (0'u32, 255'u32) # Dst
    of 3: (255'u32, 255 - sa) # Over
    of 4: (255 - da, 255'u32) # OverReverse
    of 5: (da, 0'u32) # In
    of 6: (0'u32, sa) # InReverse
    of 7: (255 - da, 0'u32) # Out
    of 8: (0'u32, 255 - sa) # OutReverse
    of 9: (da, 255 - sa) # Atop
    of 10: (255 - da, sa) # AtopReverse
    of 11: (255 - da, 255 - sa) # Xor
    of 12: (255'u32, 255'u32) # Add
    else: ((if sa == 0: 255'u32 else: min(255'u32, (255 - da) * 255 div sa)), 255'u32)
  addChannels(alphaScale(source, sf), alphaScale(dest, df))
