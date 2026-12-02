when defined(nimony):
  include ./fixtures/nimonytest
else:
  {.experimental: "views".}
  import std/unittest

import std/endians
import lame/shm
import lame/private/shmpixels

suite "packed pixel views":
  test "a packed frame lends its exact pixels to synchronous readers":
    let frame = ShmFrame(width: 2, height: 1, pixels: @[5'u32, 7'u32])
    let pixels = frame.packedPixels()
    check pixels.len == 2
    check pixels[0] == 5'u32 and pixels[1] == 7'u32

  test "invalid geometry and storage yield empty views":
    for (width, height) in [(0, 1), (-1, 1), (2, 1), (1, 2), (high(int), 2)]:
      let frame = ShmFrame(width: width, height: height, pixels: @[5'u32])
      let pixels = frame.packedPixels()
      check pixels.len == 0

suite "nested framebuffer scaling":
  test "nearest-neighbor resize preserves source rows and premultiplied channels":
    let frame = ShmFrame(
      width: 2,
      height: 2,
      pixels: @[0xff102040'u32, 0x80402010'u32, 0'u32, 0xffc08001'u32],
    )
    var packed = newSeq[uint32]()
    check scaleShmPixels(frame, 4, 3, packed)
    var expected = @[
      0xff102040'u32, 0xff102040'u32, 0x80402010'u32, 0x80402010'u32, 0xff102040'u32,
      0xff102040'u32, 0x80402010'u32, 0x80402010'u32, 0'u32, 0'u32, 0xffc08001'u32,
      0xffc08001'u32,
    ]
    for pixel in expected.mitems:
      let host = pixel
      littleEndian32(addr pixel, addr host)
    check packed == expected
    check scaleShmPixels(frame, 1, 1, packed)
    check packed == @[expected[0]]
    check frame.pixels[1] == 0x80402010'u32
