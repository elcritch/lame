when defined(nimony):
  include ./fixtures/nimonytest
else:
  import std/unittest

when defined(nimony):
  const nativeLittleEndian = not defined(bigEndian)
else:
  const nativeLittleEndian = cpuEndian == littleEndian

import std/options

import lame

suite "Wayland message header":
  test "waits for all eight bytes":
    for size in 0 ..< HeaderSize:
      check peekHeader(newSeq[byte](size)).isNone

  test "recognizes get_registry before its payload arrives":
    const header =
      when nativeLittleEndian:
        [1'u8, 0, 0, 0, 1, 0, 12, 0]
      else:
        [0'u8, 0, 0, 1, 0, 12, 0, 1]
    check peekHeader(header).get == MessageHeader(objectId: 1, opcode: 1, size: 12)

  test "rejects undersized and unaligned messages":
    for size in [0'u32, 4, 9, 65535]:
      let words = [1'u32, size shl 16]
      var header = default(array[HeaderSize, byte])
      copyMem(addr header[0], addr words[0], header.len)
      expect WireError:
        discard peekHeader(header)
