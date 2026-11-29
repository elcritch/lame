## A small client for testing the display over a real Unix socket.

import std/[endians, options, os, oserrors, posix, tables, tempfiles]
from std/nativesockets import makeUnixAddr
import lame/[server, shm, transport, wire]

proc connectClient*(path: string): Transport =
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  if cint(fd) < 0:
    raiseOSError(osLastError())
  var address = makeUnixAddr(path)
  if connect(fd, cast[ptr SockAddr](addr address), SockLen(sizeof(address))) < 0:
    let error = osLastError()
    discard posix.close(cint(fd))
    raiseOSError(error)
  newTransport(cint(fd))

proc request*(
    peer: Transport,
    id: uint32,
    opcode: uint16,
    words: openArray[uint32] = [],
    fds: openArray[cint] = [],
) =
  var message = initWireMessage(id, opcode)
  for word in words:
    message.addUint(word)
  message.finishMessage()
  peer.enqueue(message.bytes, fds)

proc bindGlobal*(
    peer: Transport, name: uint32, iface: string, id: uint32, version = 1'u32
) =
  var message = initWireMessage(2, 0)
  message.addUint(name)
  message.addString(iface)
  message.addUint(version)
  message.addUint(id)
  message.finishMessage()
  peer.enqueue(message.bytes)

proc exchange*(peer: Transport, server: DisplayServer) =
  peer.flush()
  server.step(0) # accept new connections
  server.step(0) # dispatch their queued requests
  discard peer.readAvailable()

proc event*(peer: Transport, id: uint32, opcode: uint16): seq[byte] =
  let packet = peer.popMessage(0).get()
  let h = peekHeader(packet.bytes).get()
  doAssert h.objectId == id and h.opcode == opcode, "unexpected event " & $h
  packet.bytes

proc discover*(peer: Transport, server: DisplayServer): Table[string, uint32] =
  peer.request(1, 1, [2'u32]) # get_registry
  peer.request(1, 0, [3'u32]) # sync
  peer.exchange(server)
  while peer.peekHeader().get.objectId == 2:
    let bytes = peer.event(2, 0)
    var pos = HeaderSize
    let name = readUint(bytes, pos)
    let iface = readString(bytes, pos)
    doAssert readUint(bytes, pos) == 1
    result[iface] = name
  discard peer.event(3, 0) # callback.done
  let deleted = peer.event(1, 1)
  var pos = HeaderSize
  doAssert readUint(deleted, pos) == 3

const
  fixtureWidth* = 64
  fixtureHeight* = 32

proc fixturePixel*(x, y: int): uint32 =
  if y < fixtureHeight div 2:
    if x < fixtureWidth div 2: 0xff243447'u32 else: 0xffeb792d'u32
  else:
    if x < fixtureWidth div 2: 0xff297d7f'u32 else: 0xfff0dfb2'u32

proc attachFixture*(peer: Transport, server: DisplayServer) =
  let globals = peer.discover(server)
  peer.bindGlobal(globals["wl_compositor"], "wl_compositor", 3)
  peer.bindGlobal(globals["wl_shm"], "wl_shm", 4)
  peer.request(3, 0, [5'u32]) # wl_compositor.create_surface
  let (file, path) = createTempFile("lame-pixels-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var pixels: array[fixtureWidth * fixtureHeight, uint32]
  for y in 0 ..< fixtureHeight:
    for x in 0 ..< fixtureWidth:
      let pixel = fixturePixel(x, y)
      littleEndian32(addr pixels[y * fixtureWidth + x], addr pixel)
  doAssert file.writeBuffer(addr pixels[0], sizeof(pixels)) == sizeof(pixels)
  file.flushFile()
  peer.request(4, 0, [6'u32, uint32(sizeof(pixels))], [getFileHandle(file)])
  peer.request(
    6, 0, [7'u32, 0, fixtureWidth, fixtureHeight, fixtureWidth * 4, ShmArgb8888]
  )
  peer.request(6, 1) # destroy the pool before attaching the buffer
  peer.request(5, 1, [7'u32, 0, 0])
  peer.exchange(server)
  discard peer.event(4, 0) # ARGB8888
  discard peer.event(4, 0) # XRGB8888
  let deleted = peer.event(1, 1)
  var pos = HeaderSize
  doAssert readUint(deleted, pos) == 6

proc captureFixtureFrame*(): ShmFrame =
  let dir = createTempDir("lame-", "")
  defer:
    removeDir(dir)
  let path = dir / "display"
  var captured: Option[ShmFrame]
  let server = newDisplayServer(
    path,
    onCommit = proc(commit: SurfaceCommit) =
      doAssert commit.surfaceId == 5
      captured = commit.frame,
  )
  defer:
    server.close()
  let peer = connectClient(path)
  defer:
    peer.close()
  peer.attachFixture(server)
  doAssert captured.isNone
  peer.request(5, 6) # wl_surface.commit
  peer.exchange(server)
  discard peer.event(7, 0) # wl_buffer.release
  result = captured.get()
  doAssert result.width == fixtureWidth and result.height == fixtureHeight
  for y in 0 ..< result.height:
    for x in 0 ..< result.width:
      doAssert result.pixels[y * result.width + x] == fixturePixel(x, y)
