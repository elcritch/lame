when defined(nimony):
  include ../fixtures/nimonytest
else:
  import std/unittest

import lame/shm
import lame/private/[rfbpixels, xdgshell]

type Inflater {.importc: "z_stream", header: "<zlib.h>", bycopy.} = object
  nextIn {.importc: "next_in".}: ptr uint8
  availIn {.importc: "avail_in".}: cuint
  nextOut {.importc: "next_out".}: ptr uint8
  availOut {.importc: "avail_out".}: cuint

proc inflateInit(stream: ptr Inflater): cint {.importc, cdecl, header: "<zlib.h>".}
proc inflate(
  stream: ptr Inflater, flush: cint
): cint {.importc, cdecl, header: "<zlib.h>".}

proc inflateEnd(stream: ptr Inflater): cint {.importc, cdecl, header: "<zlib.h>".}

proc decode(decoder: var Inflater, packet: string, start, expectedSize: int): string =
  require packet.len > start + 4
  var encodedSize = 0'u32
  for i in start ..< start + 4:
    encodedSize = (encodedSize shl 8) or uint32(ord(packet[i]))
  require int(encodedSize) == packet.len - start - 4
  let input =
    when defined(nimony):
      packet.readRawData(start + 4)
    else:
      unsafeAddr packet[start + 4]
  var output = newSeq[uint8](expectedSize + 1)
  decoder.nextIn = cast[ptr uint8](input)
  decoder.availIn = cuint(encodedSize)
  decoder.nextOut = addr output[0]
  decoder.availOut = cuint(output.len)
  require inflate(addr decoder, 2) == 0 # Z_SYNC_FLUSH
  check decoder.availIn == 0
  require decoder.availOut == 1
  result = newString(expectedSize)
  for i in 0 ..< expectedSize:
    result[i] = char(output[i])

func rgb565(bigEndian: bool): RfbPixelFormat =
  RfbPixelFormat(
    bitsPerPixel: 16,
    depth: 16,
    trueColor: true,
    bigEndian: bigEndian,
    redMax: 31,
    greenMax: 63,
    blueMax: 31,
    redShift: 11,
    greenShift: 5,
  )

suite "RFB Raw pixel rectangles":
  test "clip rows and write little and big endian RGB888 without alpha":
    let frame = ShmFrame(
      width: 4,
      height: 3,
      pixels: @[
        0'u32, 0, 0, 0, 0, 0x80102030'u32, 0xffa0b0c0'u32, 0, 0, 0xffe0f010'u32,
        0x80405060'u32, 0,
      ],
    )
    let rect = Rect(x: 1, y: 1, width: 2, height: 2)
    var fmt = defaultRfbPixelFormat()
    var packet = "prefix"
    let saved = packet
    require encodeRaw(frame, rect, fmt, packet)
    check saved == "prefix"
    check packet == "prefix\x30\x20\x10\0\xc0\xb0\xa0\0\x10\xf0\xe0\0\x60\x50\x40\0"
    fmt.bigEndian = true
    packet = ""
    require encodeRaw(frame, rect, fmt, packet)
    check packet == "\0\x10\x20\x30\0\xa0\xb0\xc0\0\xe0\xf0\x10\0\x40\x50\x60"

  test "scale colors into 8-bit and 16-bit pixel fields":
    let frame =
      ShmFrame(width: 3, height: 1, pixels: @[0'u32, 0xff123456'u32, 0xffffffff'u32])
    let rect = Rect(width: 3, height: 1)
    let rgb332 = RfbPixelFormat(
      bitsPerPixel: 8,
      depth: 8,
      trueColor: true,
      redMax: 7,
      greenMax: 7,
      blueMax: 3,
      redShift: 5,
      greenShift: 2,
    )
    var packet = ""
    require encodeRaw(frame, rect, rgb332, packet)
    check packet == "\0\x05\xff"
    packet.setLen(0)
    require encodeRaw(frame, rect, rgb565(false), packet)
    check packet == "\0\0\xaa\x11\xff\xff"
    packet.setLen(0)
    require encodeRaw(frame, rect, rgb565(true), packet)
    check packet == "\0\0\x11\xaa\xff\xff"

  test "reject non-true-color and invalid layouts or rectangle bounds":
    let frame = ShmFrame(width: 1, height: 1, pixels: @[0xffff_0000'u32])
    let rect = Rect(width: 1, height: 1)
    let fmt = defaultRfbPixelFormat()
    var encoder = default(ZrleEncoder)
    var packet = "prefix"
    for badRect in [
      Rect(width: 0, height: 1),
      Rect(width: high(int64), height: 1),
      Rect(x: -1, width: 1, height: 1),
      Rect(x: high(int64), width: 2, height: 1),
      Rect(y: 1, width: 1, height: 1),
    ]:
      check not encodeRaw(frame, badRect, fmt, packet)
      check not encodeZrle(encoder, frame, badRect, fmt, packet)
    var modified = fmt
    modified.bitsPerPixel = 24
    check not validPixelFormat(modified)
    modified = fmt
    modified.depth = 23
    check not validPixelFormat(modified)
    modified = fmt
    modified.trueColor = false
    check not validPixelFormat(modified)
    modified = fmt
    modified.redMax = 254
    check not validPixelFormat(modified)
    modified = fmt
    modified.redShift = 25
    check not validPixelFormat(modified)
    modified = fmt
    modified.redShift = 15
    check not validPixelFormat(modified)
    check not encodeRaw(frame, rect, modified, packet)
    check not encodeZrle(encoder, frame, rect, modified, packet)
    let badFrame = ShmFrame(width: 2, height: 1, pixels: @[0'u32])
    check not encodeRaw(badFrame, rect, fmt, packet)
    check not encodeZrle(encoder, badFrame, rect, fmt, packet)
    check packet == "prefix"

suite "RFB ZRLE rectangle stream":
  test "encode compact pixels in either three-byte region and both byte orders":
    let frame = ShmFrame(width: 1, height: 1, pixels: @[0xff123456'u32])
    let rect = Rect(width: 1, height: 1)
    var encoder = default(ZrleEncoder)
    defer:
      encoder.close()
    var decoder = default(Inflater)
    require inflateInit(addr decoder) == 0
    defer:
      discard inflateEnd(addr decoder)
    var fmt = defaultRfbPixelFormat()
    for highBytes in [false, true]:
      if highBytes:
        fmt.redShift = 24
        fmt.greenShift = 16
        fmt.blueShift = 8
      for bigEndian in [false, true]:
        fmt.bigEndian = bigEndian
        var packet = "old data"
        require encodeZrle(encoder, frame, rect, fmt, packet)
        check packet[0 ..< 8] == "old data"
        let expected = if bigEndian: "\x01\x12\x34\x56" else: "\x01\x56\x34\x12"
        check decode(decoder, packet, 8, expected.len) == expected

    let expectedWide = "\x01\x12\0\x34\x56"
    fmt.greenShift = 8
    fmt.blueShift = 0
    var packet = ""
    require encodeZrle(encoder, frame, rect, fmt, packet)
    check decode(decoder, packet, 0, expectedWide.len) == expectedWide

    fmt = defaultRfbPixelFormat()
    fmt.depth = 32
    packet.setLen(0)
    require encodeZrle(encoder, frame, rect, fmt, packet)
    check decode(decoder, packet, 0, 5) == "\x01\x56\x34\x12\0"

    fmt = rgb565(false)
    packet.setLen(0)
    require encodeZrle(encoder, frame, rect, fmt, packet)
    check decode(decoder, packet, 0, 3) == "\x01\xaa\x11"

    fmt.bitsPerPixel = 32
    fmt.redShift += 8
    fmt.greenShift += 8
    fmt.blueShift += 8
    packet.setLen(0)
    require encodeZrle(encoder, frame, rect, fmt, packet)
    check decode(decoder, packet, 0, 4) == "\x01\0\xaa\x11"

  test "decode all packed palette index widths with byte padding on each row":
    const width = 13
    const height = 4
    let rect = Rect(width: width, height: height)
    var frame =
      ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
    var encoder = default(ZrleEncoder)
    defer:
      encoder.close()
    var decoder = default(Inflater)
    require inflateInit(addr decoder) == 0
    defer:
      discard inflateEnd(addr decoder)
    for (colors, bits) in [(2, 1), (3, 2), (4, 2), (5, 4), (16, 4)]:
      for i in 0 ..< frame.pixels.len:
        let color = uint32(i mod colors)
        frame.pixels[i] =
          0xff000000'u32 or (color * 3 shl 16) or (color * 7 shl 8) or color * 11

      var packet = ""
      require encodeZrle(encoder, frame, rect, defaultRfbPixelFormat(), packet)
      let rowBytes = (width * bits + 7) div 8
      let start = 1 + colors * 3
      let tile = decode(decoder, packet, 0, start + rowBytes * height)
      check ord(tile[0]) == colors
      let indexMask = (1 shl bits) - 1
      for y in 0 ..< height:
        let rowStart = start + y * rowBytes
        for x in 0 ..< width:
          let packed = ord(tile[rowStart + x * bits div 8])
          let index = (packed shr (8 - bits - (x * bits mod 8))) and indexMask
          require index < colors
          let entry = 1 + index * 3
          let pixel =
            uint32(ord(tile[entry])) or (uint32(ord(tile[entry + 1])) shl 8) or
            (uint32(ord(tile[entry + 2])) shl 16)
          check pixel == (frame.pixels[y * width + x] and 0xffffff'u32)
        let paddingMask = (1 shl (8 - (width * bits mod 8))) - 1
        check (ord(tile[rowStart + rowBytes - 1]) and paddingMask) == 0

  test "decode mixed tiles at a nonzero offset across independent client streams":
    const width = 203
    const height = 140
    let rect = Rect(x: 3, y: 5, width: 195, height: 133)
    var frame =
      ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
    var random = 1'u32
    for pixel in frame.pixels.mitems:
      random = random xor (random shl 13)
      random = random xor (random shr 17)
      random = random xor (random shl 5)
      pixel = random or 0xff000000'u32
    # The rightmost tile in the last row is both short and narrow.
    for y in 133 ..< 138:
      for x in 195 ..< 198:
        frame.pixels[y * width + x] = 0xff123456'u32

    var expected = ""
    for tileY in [5, 69, 133]:
      for tileX in [3, 67, 131, 195]:
        if tileY == 133 and tileX == 195:
          expected.add("\x01\x56\x34\x12")
        else:
          expected.add('\0')
          for y in tileY ..< min(tileY + 64, 138):
            for x in tileX ..< min(tileX + 64, 198):
              let pixel = frame.pixels[y * width + x]
              expected.add(char(pixel and 255))
              expected.add(char((pixel shr 8) and 255))
              expected.add(char((pixel shr 16) and 255))

    var first = default(ZrleEncoder)
    var second = default(ZrleEncoder)
    defer:
      first.close()
      second.close()
    var a = default(Inflater)
    var b = default(Inflater)
    require inflateInit(addr a) == 0
    require inflateInit(addr b) == 0
    defer:
      discard inflateEnd(addr a)
      discard inflateEnd(addr b)
    let fmt = defaultRfbPixelFormat()
    for i in 0 ..< 3:
      var updateA = ""
      var updateB = ""
      require encodeZrle(first, frame, rect, fmt, updateA)
      require encodeZrle(
        second, frame, Rect(x: 195, y: 133, width: 3, height: 5), fmt, updateB
      )
      check decode(a, updateA, 0, expected.len) == expected
      check decode(b, updateB, 0, 4) == "\x01\x56\x34\x12"
