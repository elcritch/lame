## A small client for testing the display over a real Unix socket.

import std/[endians, options, os, oserrors, tables]
import lame/[server, shm, transport, wire]
import lame/private/[oscompat, unixsocket]
include ../../src/lame/private/errorpragmas

when defined(nimony):
  {.feature: "lenientnils".}
  {.feature: "autoclosures".}
  import std/assertions
  import ./nimonyposix as posix
  include ./nimonyfiles
else:
  import std/[posix, tempfiles]

proc connectClient*(path: string): Transport {.lameRaises.} =
  var address = makeUnixAddress(path)
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  if cint(fd) < 0:
    failOs(osLastError())
  if connect(fd, cast[ptr SockAddr](addr address), SockLen(sizeof(address))) < 0:
    let error = osLastError()
    discard posix.close(cint(fd))
    failOs(error)
  newTransport(cint(fd))

proc request*(
    peer: Transport,
    id: uint32,
    opcode: uint16,
    words: openArray[uint32] = [],
    fds: openArray[cint] = [],
) {.lameRaises.} =
  var message = initWireMessage(id, opcode)
  for word in words:
    message.addUint(word)
  message.finishMessage()
  peer.enqueue(message.bytes, fds)

proc bindGlobal*(
    peer: Transport, name: uint32, iface: string, id: uint32, version = 1'u32
) {.lameRaises.} =
  var message = initWireMessage(2, 0)
  message.addUint(name)
  message.addString(iface)
  message.addUint(version)
  message.addUint(id)
  message.finishMessage()
  peer.enqueue(message.bytes)

proc exchange*(peer: Transport, server: DisplayServer) {.lameRaises.} =
  peer.flush()
  server.step(0) # accept new connections
  server.step(0) # dispatch their queued requests
  discard peer.readAvailable()

proc event*(peer: Transport, id: uint32, opcode: uint16): seq[byte] {.lameRaises.} =
  let packet = peer.popMessage(0).get()
  let h = peekHeader(packet.bytes).get()
  assert h.objectId == id and h.opcode == opcode
  packet.bytes

proc discover*(
    peer: Transport, server: DisplayServer
): Table[string, uint32] {.lameRaises.} =
  result = initTable[string, uint32]()
  peer.request(1, 1, [2'u32]) # get_registry
  peer.request(1, 0, [3'u32]) # sync
  peer.exchange(server)
  while peer.peekHeader().get.objectId == 2:
    let bytes = peer.event(2, 0)
    var pos = HeaderSize
    let name = readUint(bytes, pos)
    let iface = readString(bytes, pos)
    let version = readUint(bytes, pos)
    case iface
    of "wl_compositor":
      assert version == 6
    of "wl_output":
      assert version == 4
    of "wl_shm":
      assert version == 2
    of "wl_seat", "zwlr_layer_shell_v1":
      assert version == 5
    of "wl_data_device_manager", "zxdg_output_manager_v1":
      assert version == 3
    of "zwp_pointer_gestures_v1":
      assert version in 1'u32 .. 3'u32
    of "xdg_wm_base":
      assert version == 6
    of "zwp_linux_dmabuf_v1":
      assert version == 3 or version == 5
    of "wp_presentation", "ext_idle_notifier_v1":
      assert version == 2
    of "wp_cursor_shape_manager_v1":
      assert version in 1'u32 .. 2'u32
    of "river_window_manager_v1":
      assert version == 4

    else:
      assert version == 1
    result[iface] = name
  discard peer.event(3, 0) # callback.done
  let deleted = peer.event(1, 1)
  var pos = HeaderSize
  assert readUint(deleted, pos) == 3

proc globalId*(globals: Table[string, uint32], name: string): uint32 =
  result = globals.getOrDefault(name)
  assert result != 0

const
  fixtureWidth* = 64
  fixtureHeight* = 32

proc fixturePixel*(x, y: int): uint32 =
  if y < fixtureHeight div 2:
    if x < fixtureWidth div 2: 0xff243447'u32 else: 0xffeb792d'u32
  else:
    if x < fixtureWidth div 2: 0xff297d7f'u32 else: 0xfff0dfb2'u32

proc attachFixture*(
    peer: Transport, server: DisplayServer, version = 1'u32
) {.lameRaises.} =
  let globals = peer.discover(server)
  peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", 3, version)
  peer.bindGlobal(globalId(globals, "wl_shm"), "wl_shm", 4)
  peer.request(3, 0, [5'u32]) # wl_compositor.create_surface
  let (file, path) = createTempFile("lame-pixels-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var pixels = default(array[fixtureWidth * fixtureHeight, uint32])
  for y in 0 ..< fixtureHeight:
    for x in 0 ..< fixtureWidth:
      let pixel = fixturePixel(x, y)
      littleEndian32(addr pixels[y * fixtureWidth + x], addr pixel)
  assert file.writeBuffer(addr pixels[0], sizeof(pixels)) == sizeof(pixels)
  file.flushFile()
  peer.request(4, 0, [6'u32, uint32(sizeof(pixels))], [getFileHandle(file)])
  peer.request(
    6,
    0,
    [
      7'u32,
      0,
      uint32(fixtureWidth),
      uint32(fixtureHeight),
      uint32(fixtureWidth * 4),
      ShmArgb8888,
    ],
  )
  peer.request(6, 1) # destroy the pool before attaching the buffer
  peer.request(5, 1, [7'u32, 0, 0])
  peer.exchange(server)
  discard peer.event(4, 0) # ARGB8888
  discard peer.event(4, 0) # XRGB8888
  if version >= 6:
    discard peer.event(5, 2) # preferred_buffer_scale
    discard peer.event(5, 3) # preferred_buffer_transform
  let deleted = peer.event(1, 1)
  var pos = HeaderSize
  assert readUint(deleted, pos) == 6

proc captureFixtureFrame*(): ShmFrame {.lameRaises.} =
  let dir = createTempDir("lame-", "")
  defer:
    removeDir(dir)
  let path = dir / "display"
  var captured = default(Option[ShmFrame])
  let server = newDisplayServer(
    path,
    onCommit = proc(commit: SurfaceCommit) =
      assert commit.surfaceId == 5
      captured = commit.frame,
  )
  defer:
    server.close()
  let peer = connectClient(path)
  defer:
    peer.close()
  peer.attachFixture(server)
  assert captured.isNone
  peer.request(5, 6) # wl_surface.commit
  peer.exchange(server)
  discard peer.event(7, 0) # wl_buffer.release
  result = captured.get()
  assert result.width == fixtureWidth and result.height == fixtureHeight
  for y in 0 ..< result.height:
    for x in 0 ..< result.width:
      assert result.pixels[y * result.width + x] == fixturePixel(x, y)
