## Animated shared-memory Wayland client adapted from Weston's simple-shm 14.0.2.
## Build with Nimony and run inside a Wayland session. Pass a frame count to exit
## after that many frame callbacks.

#[
Copyright © 2011 Benjamin Franzke
Copyright © 2010 Intel Corporation

Permission is hereby granted, free of charge, to any person obtaining a
copy of this software and associated documentation files (the "Software"),
to deal in the Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice (including the next
paragraph) shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
]#

{.feature: "assumeSync".}
{.feature: "lenientnils".}

import
  std/[
    cmdline, endians, envvars, files, options, oserrors, paths, strutils, syncio,
    tempfiles, volatile,
  ]
import lame/[transport, wire]
import lame/private/[oscompat, posixcompat]
include ../src/lame/private/errorpragmas

const
  Display = 1'u32
  Xrgb8888 = 1'u32
  InitialSize = 250
  MaxDimension = 4096

type
  Buffer = object
    id: uint32
    file: File
    width, height: int
    busy: bool

  Client = object
    peer: Transport
    nextId: uint32
    recycled: seq[uint32]
    registry, sync, compositor, shm, wmBase, surface, shell, toplevel, callback: uint32
    buffers: array[2, Buffer]
    pixels: seq[uint32]
    width, height, pendingWidth, pendingHeight: int
    hasFormat, configured, closed: bool
    time: uint32
    frames: int

var stopping: Sig_atomic
proc stop(sig: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc ftruncate(fd: cint, size: Off): cint {.importc, header: "<unistd.h>".}
proc pwrite(
  fd: cint, data: pointer, size: int, offset: Off
): int {.importc, header: "<unistd.h>".}

proc connectDisplay(runtime: string): Transport {.lameRaises.} =
  let display = getEnv("WAYLAND_DISPLAY", "wayland-0")
  let socketPath =
    if display.len > 0 and display[0] == '/':
      display
    elif runtime.len > 0:
      runtime & "/" & display
    else:
      failWire("Set XDG_RUNTIME_DIR to connect to the Wayland display.")
  var address = default(Sockaddr_un)
  if socketPath.len >= address.sun_path.len or '\0' in socketPath:
    failWire("Invalid Wayland socket path")
  address = makeUnixAddr(socketPath)
  let sock = socket(AF_UNIX, SOCK_STREAM, 0)
  if cint(sock) < 0:
    failOs(osLastError())
  if connect(sock, cast[ptr SockAddr](addr address), SockLen(sizeof(address))) < 0:
    let error = osLastError()
    discard posixcompat.close(cint(sock))
    failOs(error, socketPath)
  newTransport(cint(sock))

proc allocateId(client: var Client): uint32 =
  if client.recycled.len > 0:
    result = client.recycled[client.recycled.high]
    client.recycled.setLen(client.recycled.high)
  else:
    result = client.nextId
    inc client.nextId

proc send(peer: Transport, request: var WireMessage) {.lameRaises.} =
  request.finishMessage()
  peer.enqueue(request.bytes, request.fds)

proc request(
    peer: Transport,
    sender: uint32,
    opcode: uint16,
    arguments: openArray[uint32] = [],
    descriptors: openArray[cint] = [],
) {.lameRaises.} =
  var msg = initWireMessage(sender, opcode)
  for argument in arguments:
    msg.addUint(argument)
  for fd in descriptors:
    msg.addFd(fd)
  peer.send(msg)

proc textRequest(
    client: Client, sender: uint32, opcode: uint16, value: string
) {.lameRaises.} =
  var msg = initWireMessage(sender, opcode)
  msg.addString(value)
  client.peer.send(msg)

proc bindGlobal(
    client: var Client, global: uint32, interfaceName: string
): uint32 {.lameRaises.} =
  let id = client.allocateId()
  var msg = initWireMessage(client.registry, 0)
  msg.addUint(global)
  msg.addString(interfaceName)
  msg.addUint(1)
  msg.addObjectId(id)
  client.peer.send(msg)
  id

proc handleEvent(client: var Client, bytes: seq[byte]) {.lameRaises.} =
  let header = peekHeader(bytes).get
  let sender = header.objectId
  let opcode = header.opcode
  var pos = HeaderSize
  if sender == Display:
    case opcode
    of 0:
      let objectId = bytes.readUint(pos)
      let code = bytes.readUint(pos)
      let message = bytes.readString(pos)
      failWire("Wayland error " & $code & " on object " & $objectId & ": " & message)
    of 1:
      client.recycled.add(bytes.readUint(pos))
    else:
      discard
  elif sender == client.registry and opcode == 0:
    let global = bytes.readUint(pos)
    let name = bytes.readString(pos)
    let version = bytes.readUint(pos)
    if version >= 1:
      case name
      of "wl_compositor":
        if client.compositor == 0:
          client.compositor = client.bindGlobal(global, name)
      of "wl_shm":
        if client.shm == 0:
          client.shm = client.bindGlobal(global, name)
      of "xdg_wm_base":
        if client.wmBase == 0:
          client.wmBase = client.bindGlobal(global, name)
      else:
        discard
  elif sender == client.sync and opcode == 0:
    client.sync = 0
  elif sender == client.shm and opcode == 0:
    if bytes.readUint(pos) == Xrgb8888:
      client.hasFormat = true
  elif sender == client.wmBase and opcode == 0:
    client.peer.request(client.wmBase, 3, [bytes.readUint(pos)])
  elif sender == client.toplevel:
    case opcode
    of 0:
      let width = int(cast[int32](bytes.readUint(pos)))
      let height = int(cast[int32](bytes.readUint(pos)))
      if width < 0 or height < 0 or width > MaxDimension or height > MaxDimension:
        failWire("Compositor requested an unsupported window size")
      if width > 0:
        client.pendingWidth = width
      if height > 0:
        client.pendingHeight = height
    of 1:
      client.closed = true
    else:
      discard
  elif sender == client.shell and opcode == 0:
    client.peer.request(client.shell, 4, [bytes.readUint(pos)])
    client.width = client.pendingWidth
    client.height = client.pendingHeight
    client.configured = true
  elif sender == client.callback and opcode == 0:
    client.time = bytes.readUint(pos)
    client.callback = 0
    inc client.frames
  elif opcode == 0:
    for buffer in client.buffers.mitems:
      if sender == buffer.id:
        buffer.busy = false

proc interrupted(): bool {.inline.} =
  volatileLoad(addr stopping) != Sig_atomic(0)

proc dispatch(client: var Client) {.lameRaises.} =
  client.peer.flush()
  var watch = TPollfd(fd: client.peer.socketFd, events: POLLIN)
  if client.peer.wantsWrite:
    watch.events = watch.events or POLLOUT
  let ready = poll(addr watch, Tnfds(1), 100)
  if ready < 0:
    let error = osLastError()
    if error != OSErrorCode(EINTR):
      failOs(error)
  elif ready > 0:
    if (watch.revents and (POLLERR or POLLNVAL)) != 0:
      failWire("Wayland socket error")
    if (watch.revents and (POLLIN or POLLHUP)) != 0:
      let connected = client.peer.readAvailable()
      var message = client.peer.popMessage(0)
      while message.isSome:
        client.handleEvent(message.get.bytes)
        message = client.peer.popMessage(0)
      if not connected and not client.closed:
        failWire("Wayland compositor disconnected")

proc roundTrip(client: var Client) {.lameRaises.} =
  client.sync = client.allocateId()
  client.peer.request(Display, 0, [client.sync])
  while client.sync != 0 and not interrupted():
    client.dispatch()

proc retire(peer: Transport, buffer: var Buffer) {.lameRaises.} =
  if buffer.id != 0:
    peer.request(buffer.id, 0)
    buffer.file.close()
    buffer = Buffer()

proc createBuffer(client: var Client, runtime: string): Buffer {.lameRaises.} =
  let size = client.width * client.height * 4
  let temp =
    try:
      createTempFile("simple-shm-", "", path(runtime))
    except ErrorCode as error:
      failWire("Unable to create the shared-memory file: " & $error)
  var complete = false
  defer:
    if not complete:
      temp.cfile.close()
  try:
    removeFile(temp.path)
  except ErrorCode as error:
    failWire("Unable to unlink the shared-memory file: " & $error)
  let fd = temp.cfile.getFileHandle()
  if ftruncate(fd, Off(size)) < 0:
    failOs(osLastError())
  let pool = client.allocateId()
  let buffer = client.allocateId()
  client.peer.request(client.shm, 0, [pool, uint32(size)], [fd])
  client.peer.request(
    pool,
    0,
    [
      buffer,
      0,
      uint32(client.width),
      uint32(client.height),
      uint32(client.width * 4),
      Xrgb8888,
    ],
  )
  client.peer.request(pool, 1)
  complete = true
  Buffer(id: buffer, file: temp.cfile, width: client.width, height: client.height)

proc paint(pixels: var seq[uint32], width, height: int, time: uint32) =
  let
    padding = min(20, min(width, height) div 4)
    centerX = width div 2
    centerY = height div 2
    outer = max(0, min(centerX, centerY) - 8)
    inner = max(0, outer - 32)
  for y in 0 ..< height:
    for x in 0 ..< width:
      var pixel = 0xffffffff'u32
      if x >= padding and x < width - padding and y >= padding and y < height - padding:
        let distance = (x - centerX) * (x - centerX) + (y - centerY) * (y - centerY)
        let phase =
          if distance < inner * inner:
            uint32(distance div 32) + time div 64
          elif distance < outer * outer:
            uint32(y) + time div 32
          else:
            uint32(x) + time div 16
        pixel = (phase * 0x0080401'u32) and 0x00ffffff'u32
        if abs(x - y) > 6 and abs(x + y - height) > 6:
          pixel = pixel or 0xff000000'u32
      littleEndian32(addr pixels[y * width + x], addr pixel)

proc writePixels(buffer: Buffer, pixels: seq[uint32]) {.lameRaises.} =
  let data = cast[ptr UncheckedArray[byte]](addr pixels[0])
  let size = pixels.len * 4
  let fd = buffer.file.getFileHandle()
  var written = 0
  while written < size:
    let count = pwrite(fd, addr data[written], size - written, Off(written))
    if count > 0:
      written += count
    elif count == 0:
      failIo("Shared-memory write made no progress")
    else:
      let error = osLastError()
      if error != OSErrorCode(EINTR):
        failOs(error)

proc redraw(client: var Client, runtime: string) {.lameRaises.} =
  for index in 0 ..< client.buffers.len:
    if not client.buffers[index].busy:
      let buffer = client.buffers[index]
      if buffer.width != client.width or buffer.height != client.height:
        client.peer.retire(client.buffers[index])
        client.buffers[index] = client.createBuffer(runtime)
      client.pixels.setLen(client.width * client.height)
      paint(client.pixels, client.width, client.height, client.time)
      let id = client.buffers[index].id
      client.buffers[index].writePixels(client.pixels)
      client.peer.request(client.surface, 1, [id, 0, 0])
      client.peer.request(
        client.surface, 2, [0'u32, 0, uint32(client.width), uint32(client.height)]
      )
      client.callback = client.allocateId()
      client.peer.request(client.surface, 3, [client.callback])
      client.peer.request(client.surface, 6)
      client.buffers[index].busy = true
      break

proc frameLimit(): int {.lameRaises.} =
  if paramCount() == 0:
    return 0
  if paramCount() != 1:
    failWire("Usage: simple-shm [frame-count]")
  try:
    result = parseInt(paramStr(1))
  except ErrorCode:
    failWire("Frame count must be a positive integer")
  if result <= 0:
    failWire("Frame count must be a positive integer")

proc main() {.lameRaises.} =
  let limit = frameLimit()
  let runtime = getEnv("XDG_RUNTIME_DIR")
  var client = Client(
    peer: connectDisplay(runtime),
    nextId: 2,
    width: InitialSize,
    height: InitialSize,
    pendingWidth: InitialSize,
    pendingHeight: InitialSize,
  )
  defer:
    for buffer in client.buffers.mitems:
      if buffer.id != 0:
        buffer.file.close()
    client.peer.close()

  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  client.registry = client.allocateId()
  client.peer.request(Display, 1, [client.registry])
  client.roundTrip()
  if interrupted():
    return
  if client.compositor == 0 or client.shm == 0 or client.wmBase == 0:
    failWire("Compositor must advertise wl_compositor, wl_shm, and xdg_wm_base")
  client.roundTrip()
  if interrupted():
    return
  if not client.hasFormat:
    failWire("Compositor does not advertise XRGB8888 shared-memory buffers")

  client.surface = client.allocateId()
  client.shell = client.allocateId()
  client.toplevel = client.allocateId()
  client.peer.request(client.compositor, 0, [client.surface])
  client.peer.request(client.wmBase, 2, [client.shell, client.surface])
  client.peer.request(client.shell, 1, [client.toplevel])
  client.textRequest(client.toplevel, 2, "Nimony simple-shm")
  client.textRequest(client.toplevel, 3, "org.lame.simple-shm")
  client.peer.request(client.surface, 6)

  while not interrupted() and not client.closed and (
    limit == 0 or client.frames < limit
  )
  :
    if client.configured and client.callback == 0:
      client.redraw(runtime)
    client.dispatch()

  client.peer.request(client.toplevel, 0)
  client.peer.request(client.shell, 0)
  client.peer.request(client.surface, 0)
  let peer = client.peer
  for buffer in client.buffers.mitems:
    peer.retire(buffer)
  client.peer.request(client.wmBase, 0)
  client.peer.flush()
  echo "Completed ", client.frames, " frame callbacks"

try:
  main()
except LameError as error:
  quit error.msg, 1
