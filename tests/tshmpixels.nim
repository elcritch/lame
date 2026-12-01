when defined(nimony):
  include ./fixtures/nimonytest
else:
  import std/unittest

import std/endians
import lame/shm
import lame/private/shmpixels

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
