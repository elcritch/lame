when defined(nimony):
  include ./fixtures/nimonytest
else:
  import std/unittest
  import lame/private/errors

when defined(nimony):
  const nativeLittleEndian = not defined(bigEndian)
else:
  const nativeLittleEndian = cpuEndian == littleEndian

import std/[options, strutils]

import lame/[protocol, wire]
when not defined(nimony):
  import ../tools/waylandscan

# Fixtures spell out the two header words and payload words independently
# of the codec. String, array and padding bytes appear in transmission order.
proc words(values: varargs[uint32]): seq[byte] =
  result = @[]
  for value in values:
    for i in 0 ..< 4:
      let shift =
        when nativeLittleEndian:
          i * 8
        else:
          (3 - i) * 8
      result.add(byte((value shr shift) and 0xff))

proc textBytes(value: string): seq[byte] =
  result = @[]
  for ch in value:
    result.add(byte(ch))

suite "pinned Wayland protocols":
  when not defined(nimony):
    test "regeneration reproduces the checked-in protocol module":
      check generateProtocol() == readFile(generatedPath)

  test "both directions preserve independent opcodes, versions and argument metadata":
    check requestInfo("wl_shm", 0).get.name == "create_pool"
    check requestInfo("wl_shm", 0).get.fdCount == 1
    check eventInfo("wl_shm", 0).get.name == "format"
    let release = requestInfo("wl_shm", 1).get
    check release.name == "release" and release.isDestructor and release.since == 2
    check eventInfo("wl_callback", 0).get.isDestructor
    check requestInfo("wl_callback", 0).isNone
    check requestInfo("wl_surface", 9).get.since == 4
    let buffer = requestInfo("wl_surface", 1).get.args[0]
    check buffer.name == "buffer" and buffer.kind == akObject
    check buffer.nullable and buffer.interfaceName == "wl_buffer"
    let format = requestInfo("wl_shm_pool", 0).get.args[^1]
    check format.kind == akUint and format.enumName == "wl_shm.format"
    check eventInfo("xdg_toplevel", 3).get.name == "wm_capabilities"
    check eventInfo("xdg_toplevel", 3).get.since == 5
    check eventInfo("unknown", 0).isNone
    check requestInfo("wl_display", high(uint16)).isNone

suite "Wayland server wire bindings":
  test "decode wl_display.sync from one possibly unaligned frame":
    let frame = words(1, 0x000c0000, 0x12345678)
    check decodeWlDisplaySync(frame).callback == 0x12345678'u32
    let stream = @[0xaa'u8] & frame & @[0xbb'u8]
    check decodeWlDisplaySync(stream.toOpenArray(1, frame.len)).callback ==
      0x12345678'u32

  test "decode the interface, version and ID in wl_registry.bind":
    let bytes = words(2, 0x00200000, 9, 7) & textBytes("wl_shm\0\xfa") & words(1, 7)
    let request = decodeWlRegistryBind(bytes)
    check request.name == 9
    check request.id == DynamicNewId(interfaceName: "wl_shm", version: 1, id: 7)

  test "decode wl_shm.create_pool with a descriptor outside the frame":
    let bytes = words(7, 0x00100000, 8, 4096)
    let request = decodeWlShmCreatePool(bytes, [31.cint])
    check request.id == 8 and request.fd == 31 and request.size == 4096
    for fds in [newSeq[cint](), @[31.cint, 32], @[-1.cint]]:
      expect WireError:
        discard decodeWlShmCreatePool(bytes, fds)

  test "encode registry globals and descriptor-bearing keyboard events":
    let global = encodeWlRegistryGlobal(2, 9, "wl_shm", 1)
    check global.bytes == words(2, 0x001c0000, 9, 7) & textBytes("wl_shm\0\0") & words(
      1
    )
    check global.fds.len == 0
    let keymap = encodeWlKeyboardKeymap(7, 1, 13.cint, 8192)
    check keymap.bytes == words(7, 0x00100000, 1, 8192)
    check keymap.fds == @[13.cint]

  test "distinguish null strings, empty strings and nullable object IDs":
    check encodeWlDataSourceTarget(2, default(Option[string])).bytes ==
      words(2, 0x000c0000, 0)
    check encodeWlDataSourceTarget(2, some("")).bytes == words(2, 0x00100000, 1, 0)
    check decodeWlDataOfferAccept(words(2, 0x00100000, 77, 0)).mimeType.isNone
    check decodeWlDataOfferAccept(words(2, 0x00140000, 77, 1, 0)).mimeType == some("")
    let attach = decodeWlSurfaceAttach(words(9, 0x00140001, 0, high(uint32), 2))
    check attach.buffer == 0 and attach.x == -1 and attach.y == 2

  test "arrays and fixed values preserve bytes, signs and field alignment":
    let states = [1'u8, 2, 3, 4, 5]
    check encodeXdgToplevelConfigure(9, -1, 2, states).bytes ==
      words(9, 0x001c0000, high(uint32), 2, 5) & @[1'u8, 2, 3, 4, 5, 0, 0, 0]
    var pos = 0
    let input = words(1) & @[1'u8, 0xaa, 0xbb, 0xcc] & words(99)
    check readArray(input, pos) == @[1'u8]
    check readUint(input, pos) == 99
    check encodeWlPointerMotion(7, 9, WireFixed(-256), WireFixed(384)).bytes ==
      words(7, 0x00140002, 9, 0xffffff00'u32, 384)

  test "reject partial, coalesced, wrong-opcode and overlong request frames":
    for invalid in [
      words(1),
      words(1, 0x000c0000),
      words(1, 0x000c0001, 2),
      words(1, 0x00100000, 2, 0),
      words(1, 0x000c0000, 2, 3),
      words(0, 0x000c0000, 2),
      words(1, 0x000c0000, 0),
    ]:
      expect WireError:
        discard decodeWlDisplaySync(invalid)
    expect WireError:
      discard decodeWlSurfaceCommit(words(9, 0x000c0006, 0))

  test "validate declared string lengths, terminators and Unicode scalar values":
    let good = words(9, 0x00140002, 5) & textBytes("λû\0\xaa\xbb\xcc")
    check decodeXdgToplevelSetTitle(good).title == "λû"
    for invalid in [
      words(9, 0x000c0002, 0),
      words(9, 0x000c0002, high(uint32)),
      words(9, 0x00100002, 5, 0),
      words(9, 0x00100002, 3) & textBytes("abc\0"),
      words(9, 0x00100002, 3) & textBytes("\0b\0\0"),
      words(9, 0x00100002, 4) & textBytes("\xed\xa0\x80\0"),
      words(9, 0x00100002, 4) & textBytes("\xe0\x80\xaf\0"),
    ]:
      expect WireError:
        discard decodeXdgToplevelSetTitle(invalid)
    expect WireError:
      discard encodeWlDataOfferOffer(9, "\xf4\x90\x80\x80")
    expect WireError:
      discard encodeWlDataOfferOffer(9, "a\0b")

  test "the longest aligned event is accepted and a larger event is rejected":
    let longest = repeat('x', MaxMessageSize - HeaderSize - 5)
    check encodeWlDataOfferOffer(9, longest).bytes.len == MaxMessageSize
    expect WireError:
      discard encodeWlDataOfferOffer(9, longest & "x")
