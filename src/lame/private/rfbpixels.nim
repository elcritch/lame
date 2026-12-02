## Encode RFB Raw pixels and ZRLE rectangle payloads from compositor frames.

when defined(nimony):
  {.feature: "lenientnils".}

import ../shm
import ./xdgshell

{.passL: "-lz".}

type
  RfbPixelFormat* = object
    bitsPerPixel*, depth*: uint8
    bigEndian*, trueColor*: bool
    redMax*, greenMax*, blueMax*: uint16
    redShift*, greenShift*, blueShift*: uint8

  PixelLayout = object
    format: RfbPixelFormat
    size, firstShift, shiftStep: int
    rgb888: bool

  ZStream {.importc: "z_stream", header: "<zlib.h>", bycopy.} = object
    nextIn {.importc: "next_in".}: ptr uint8
    availableIn {.importc: "avail_in".}: cuint
    nextOut {.importc: "next_out".}: ptr uint8
    availableOut {.importc: "avail_out".}: cuint

  DeflateState = object
    stream: ZStream
    initialized: bool

  DeflateBuffer = array[32768, uint8]

  ZrleEncoder* = object
    ## One encoder per connection. zlib retains a pointer to its stream, so
    ## keep the stream at a fixed address and use a separate encoder per peer.
    state: ref DeflateState
    failed: bool

const
  ZOk = 0.cint
  ZBestSpeed = 1.cint
  ZNoFlush = 0.cint
  ZSyncFlush = 2.cint
  TileSize = 64
  RgbMask = 0x00ffffff'u32

proc deflateInit(
  stream: ptr ZStream, level: cint
): cint {.importc, cdecl, header: "<zlib.h>", raises: [].}

proc deflate(
  stream: ptr ZStream, flush: cint
): cint {.importc, cdecl, header: "<zlib.h>", raises: [].}

proc deflateEnd(
  stream: ptr ZStream
): cint {.importc, cdecl, header: "<zlib.h>", raises: [].}

proc `=destroy`(state: var DeflateState) =
  if state.initialized:
    discard deflateEnd(addr state.stream)

proc `=wasMoved`(state: var DeflateState) =
  state.initialized = false

proc `=copy`(dest: var DeflateState, source: DeflateState) {.error.}
proc `=dup`(source: DeflateState): DeflateState {.error.}

proc close*(encoder: var ZrleEncoder) =
  ## Release the stream when its connection is closed.
  encoder.state = nil
  encoder.failed = false

func defaultRfbPixelFormat*(): RfbPixelFormat =
  RfbPixelFormat(
    bitsPerPixel: 32,
    depth: 24,
    trueColor: true,
    redMax: 255,
    greenMax: 255,
    blueMax: 255,
    redShift: 16,
    greenShift: 8,
  )

func validPixelFormat*(fmt: RfbPixelFormat): bool =
  if not fmt.trueColor or fmt.bitsPerPixel notin {8'u8, 16'u8, 32'u8} or fmt.depth == 0 or
      fmt.depth > fmt.bitsPerPixel:
    return false
  let pixelLimit = 1'u64 shl fmt.bitsPerPixel
  var occupied = 0'u64
  var channelBits = 0
  for (maximum, shift) in [
    (fmt.redMax, fmt.redShift),
    (fmt.greenMax, fmt.greenShift),
    (fmt.blueMax, fmt.blueShift),
  ]:
    let value = uint64(maximum)
    if value == 0 or (value and (value + 1)) != 0 or shift >= fmt.bitsPerPixel:
      return false
    let mask = value shl shift
    if mask >= pixelLimit or (occupied and mask) != 0:
      return false
    occupied = occupied or mask
    var remaining = value
    while remaining != 0:
      inc channelBits
      remaining = remaining shr 1
  channelBits <= int(fmt.depth)

func pixelLayout(fmt: RfbPixelFormat, compact: bool): PixelLayout =
  result = PixelLayout(format: fmt, size: int(fmt.bitsPerPixel) div 8)
  result.rgb888 =
    fmt.redMax == 255 and fmt.greenMax == 255 and fmt.blueMax == 255 and
    fmt.redShift == 16 and fmt.greenShift == 8 and fmt.blueShift == 0
  var lowShift = 0
  if compact and fmt.bitsPerPixel == 32 and fmt.depth <= 24:
    let used =
      (uint32(fmt.redMax) shl fmt.redShift) or (uint32(fmt.greenMax) shl fmt.greenShift) or
      (uint32(fmt.blueMax) shl fmt.blueShift)
    if used <= RgbMask:
      result.size = 3
    elif (used and 0xff'u32) == 0:
      result.size = 3
      lowShift = 8
  result.firstShift = lowShift
  result.shiftStep = 8
  if fmt.bigEndian:
    result.firstShift += (result.size - 1) * 8
    result.shiftStep = -8

func scaleChannel(value: uint32, maximum: uint16): uint32 {.inline.} =
  (value * uint32(maximum) + 127'u32) div 255'u32

func convertPixel(pixel: uint32, layout: PixelLayout): uint32 {.inline.} =
  if layout.rgb888:
    return pixel and RgbMask
  let fmt = layout.format
  (scaleChannel((pixel shr 16) and 0xff, fmt.redMax) shl fmt.redShift) or
    (scaleChannel((pixel shr 8) and 0xff, fmt.greenMax) shl fmt.greenShift) or
    (scaleChannel(pixel and 0xff, fmt.blueMax) shl fmt.blueShift)

proc writePixel(
    dest: ptr UncheckedArray[uint8], position: int, pixel: uint32, layout: PixelLayout
) {.inline.} =
  var shift = layout.firstShift
  for i in 0 ..< layout.size:
    dest[position + i] = uint8((pixel shr shift) and 0xff)
    shift += layout.shiftStep

proc writeRows(
    frame: ShmFrame,
    x, y, width, height: int,
    layout: PixelLayout,
    output: ptr UncheckedArray[uint8],
    offset: int,
) =
  var pos = offset
  for row in y ..< y + height:
    let start = row * frame.width + x
    for column in 0 ..< width:
      writePixel(
        output, pos, convertPixel(frame.pixels[start + column], layout), layout
      )
      pos += layout.size

func validRectangle(frame: ShmFrame, rect: Rect): bool =
  rect.x >= 0 and rect.y >= 0 and rect.width > 0 and rect.height > 0 and
    rect.x <= int64(frame.width) and rect.y <= int64(frame.height) and
    rect.width <= int64(frame.width) - rect.x and
    rect.height <= int64(frame.height) - rect.y and frame.packedPixels().len != 0

proc appendStorage(dst: var string, length: int): ptr UncheckedArray[uint8] =
  let start = dst.len
  if length > high(int) - start:
    return nil
  when defined(nimony):
    cast[ptr UncheckedArray[uint8]](dst.beginStore(start + length, start))
  else:
    dst.setLen(start + length)
    cast[ptr UncheckedArray[uint8]](addr dst[start])

proc finishStorage(dst: var string) {.inline.} =
  when defined(nimony):
    dst.endStore()

proc encodeRaw*(
    frame: ShmFrame, rect: Rect, fmt: RfbPixelFormat, dst: var string
): bool =
  ## Append the pixels for a Raw rectangle in scanline order.
  if not validPixelFormat(fmt) or not validRectangle(frame, rect):
    return false
  let layout = pixelLayout(fmt, compact = false)
  let count = int(rect.width) * int(rect.height)
  if count > high(int) div layout.size:
    return false
  let output = appendStorage(dst, count * layout.size)
  if output == nil:
    return false
  writeRows(
    frame,
    int(rect.x),
    int(rect.y),
    int(rect.width),
    int(rect.height),
    layout,
    output,
    0,
  )
  finishStorage(dst)
  true

func solidTile(frame: ShmFrame, x, y, width, height: int, rgb: uint32): bool =
  for row in y ..< y + height:
    let start = row * frame.width + x
    for column in 0 ..< width:
      if (frame.pixels[start + column] and RgbMask) != rgb:
        return false
  true

proc writePackedPalette(
    frame: ShmFrame,
    x, y, width, height: int,
    layout: PixelLayout,
    output: ptr UncheckedArray[uint8],
): int =
  ## Return zero when Raw takes fewer bytes or the palette exceeds 16 colors.
  var palette = default(array[16, uint32])
  var slots = default(array[32, uint8])
  var indices = default(array[TileSize * TileSize, uint8])
  var colors = 0
  var index = 0
  for row in y ..< y + height:
    let start = row * frame.width + x
    for column in 0 ..< width:
      let rgb = frame.pixels[start + column] and RgbMask
      var slot = int((rgb xor (rgb shr 7) xor (rgb shr 13)) and 31)
      while slots[slot] != 0 and palette[slots[slot] - 1] != rgb:
        slot = (slot + 1) and 31
      if slots[slot] == 0:
        if colors == palette.len:
          return 0
        palette[colors] = rgb
        inc colors
        slots[slot] = uint8(colors)
      indices[index] = slots[slot] - 1
      inc index

  let bits =
    if colors == 2:
      1
    elif colors <= 4:
      2
    else:
      4
  let paletteBytes = colors * layout.size
  if paletteBytes + ((width * bits + 7) div 8) * height >= width * height * layout.size:
    return 0
  output[0] = uint8(colors)
  var position = 1
  for i in 0 ..< colors:
    writePixel(output, position, convertPixel(palette[i], layout), layout)
    position += layout.size

  index = 0
  for row in 0 ..< height:
    var value = 0'u8
    var remaining = 8
    for column in 0 ..< width:
      remaining -= bits
      value = value or (indices[index] shl remaining)
      inc index
      if remaining == 0:
        output[position] = value
        inc position
        value = 0
        remaining = 8
    if remaining != 8:
      output[position] = value
      inc position
  position

proc compress(
    stream: var ZStream,
    input: ptr uint8,
    length: int,
    flush: cint,
    output: var DeflateBuffer,
    dst: var string,
): bool =
  stream.nextIn = input
  stream.availableIn = cuint(length)
  defer:
    stream.nextIn = nil
    stream.nextOut = nil
  while true:
    stream.nextOut = addr output[0]
    stream.availableOut = cuint(output.len)
    if deflate(addr stream, flush) != ZOk:
      return false
    let written = output.len - int(stream.availableOut)
    if written != 0:
      let storage = appendStorage(dst, written)
      if storage == nil:
        return false
      copyMem(storage, addr output[0], written)
      finishStorage(dst)
    if stream.availableIn == 0 and (flush == ZNoFlush or stream.availableOut != 0):
      return true

proc encodeZrle*(
    encoder: var ZrleEncoder,
    frame: ShmFrame,
    rect: Rect,
    fmt: RfbPixelFormat,
    dst: var string,
): bool =
  ## Append a ZRLE rectangle length and payload. The caller must send encoded
  ## rectangles in order and close the connection on a compression failure.
  if encoder.failed or not validPixelFormat(fmt) or not validRectangle(frame, rect):
    return false
  let start = dst.len
  if start > high(int) - 4:
    return false
  defer:
    if not result:
      dst.setLen(start)
      encoder.close()
      encoder.failed = true
  dst.setLen(start + 4)
  if dst.len != start + 4:
    return false
  if encoder.state == nil:
    new(encoder.state)
    if encoder.state == nil or deflateInit(addr encoder.state.stream, ZBestSpeed) != ZOk:
      return false
    encoder.state.initialized = true

  let layout = pixelLayout(fmt, compact = true)
  let right = int(rect.x + rect.width)
  let bottom = int(rect.y + rect.height)
  var tile = default(array[1 + TileSize * TileSize * 4, uint8])
  var compressed = default(DeflateBuffer)
  let output = cast[ptr UncheckedArray[uint8]](addr tile[0])
  var y = int(rect.y)
  while y < bottom:
    let height = min(TileSize, bottom - y)
    var x = int(rect.x)
    while x < right:
      let width = min(TileSize, right - x)
      let rgb = frame.pixels[y * frame.width + x] and RgbMask
      var length: int
      if solidTile(frame, x, y, width, height, rgb):
        tile[0] = 1
        writePixel(output, 1, convertPixel(rgb, layout), layout)
        length = 1 + layout.size
      else:
        length = writePackedPalette(frame, x, y, width, height, layout, output)
        if length == 0:
          tile[0] = 0
          writeRows(frame, x, y, width, height, layout, output, 1)
          length = 1 + width * height * layout.size
      if not compress(
        encoder.state.stream, addr tile[0], length, ZNoFlush, compressed, dst
      ):
        return false
      x += width
    y += height
  if not compress(encoder.state.stream, nil, 0, ZSyncFlush, compressed, dst):
    return false
  let length = dst.len - start - 4
  if uint64(length) > uint64(high(uint32)):
    return false
  for i in 0 ..< 4:
    dst[start + i] = char((uint32(length) shr (24 - i * 8)) and 0xff)
  true
