## Shared-memory toplevel presentation for the Wayland examples.
## Adapted from the Weston simple-shm port.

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

{.feature: "lenientnils".}

import std/[envvars, files, options, oserrors, paths, syncio, tempfiles]
import ./[shm, transport, wire]
import ./private/[oscompat, posixcompat, shmpixels]
include ./private/errorpragmas

const Display = 1'u32

type
  Buffer = object
    id: uint32
    file: File
    width, height: int
    busy: bool

  WaylandWindow* = ref object
    peer: Transport
    runtime: string
    format: uint32
    nextId: uint32
    recycled: seq[uint32]
    registry, sync, compositor, shm, wmBase, surface, shell, toplevel, callback: uint32
    buffers: array[2, Buffer]
    scaled: seq[uint32]
    width, height, pendingWidth, pendingHeight: int
    hasFormat, configured, closed: bool
    time: uint32
    frames: int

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

proc allocateId(client: WaylandWindow): uint32 =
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
    client: WaylandWindow, sender: uint32, opcode: uint16, value: string
) {.lameRaises.} =
  var msg = initWireMessage(sender, opcode)
  msg.addString(value)
  client.peer.send(msg)

proc bindGlobal(
    client: WaylandWindow, global: uint32, interfaceName: string
): uint32 {.lameRaises.} =
  let id = client.allocateId()
  var msg = initWireMessage(client.registry, 0)
  msg.addUint(global)
  msg.addString(interfaceName)
  msg.addUint(1)
  msg.addObjectId(id)
  client.peer.send(msg)
  id

proc handleEvent(client: WaylandWindow, bytes: seq[byte]) {.lameRaises.} =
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
    if bytes.readUint(pos) == client.format:
      client.hasFormat = true
  elif sender == client.wmBase and opcode == 0:
    client.peer.request(client.wmBase, 3, [bytes.readUint(pos)])
  elif sender == client.toplevel:
    case opcode
    of 0:
      let width = int(cast[int32](bytes.readUint(pos)))
      let height = int(cast[int32](bytes.readUint(pos)))
      if width < 0 or height < 0 or width > MaxShmDimension or height > MaxShmDimension:
        failWire("Compositor requested an unsupported window size")
      let nextWidth = if width > 0: width else: client.pendingWidth
      let nextHeight = if height > 0: height else: client.pendingHeight
      if int64(nextWidth) * int64(nextHeight) > MaxShmFrameBytes div sizeof(uint32):
        failWire("Compositor requested a window that exceeds the frame size limit")
      client.pendingWidth = nextWidth
      client.pendingHeight = nextHeight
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
    for i in 0 ..< client.buffers.len:
      if sender == client.buffers[i].id:
        client.buffers[i].busy = false

proc dispatch*(client: WaylandWindow, timeoutMs = 0'i32) {.lameRaises.} =
  ## Flushes requests and receives events from the host compositor.
  if client.closed:
    return
  client.peer.flush()
  var watch = TPollfd(fd: client.peer.socketFd, events: POLLIN)
  if client.peer.wantsWrite:
    watch.events = watch.events or POLLOUT
  let ready = poll(addr watch, Tnfds(1), timeoutMs)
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

proc roundTrip(client: WaylandWindow) {.lameRaises.} =
  client.sync = client.allocateId()
  client.peer.request(Display, 0, [client.sync])
  while client.sync != 0 and not client.closed:
    client.dispatch(100)

proc retire(peer: Transport, buffer: var Buffer) {.lameRaises.} =
  if buffer.id != 0:
    peer.request(buffer.id, 0)
    buffer.file.close()
    buffer = Buffer()

proc createBuffer(client: WaylandWindow): Buffer {.lameRaises.} =
  let size = client.width * client.height * 4
  let temp =
    try:
      createTempFile("lame-window-", "", path(client.runtime))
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
      client.format,
    ],
  )
  client.peer.request(pool, 1)
  complete = true
  Buffer(id: buffer, file: temp.cfile, width: client.width, height: client.height)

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

proc openWaylandWindow*(
    width, height: Positive, title, appId: string, format = ShmArgb8888
): WaylandWindow {.lameRaises.} =
  ## Opens a toplevel on the Wayland display named in the environment.
  if width > MaxShmDimension or height > MaxShmDimension or
      int64(width) * int64(height) > MaxShmFrameBytes div sizeof(uint32):
    failWire("Requested window exceeds the frame size limit")
  if format != ShmArgb8888 and format != ShmXrgb8888:
    failWire("Requested window format is unsupported")
  let runtime = getEnv("XDG_RUNTIME_DIR")
  let client = WaylandWindow(
    peer: connectDisplay(runtime),
    runtime: runtime,
    format: format,
    nextId: 2,
    width: int(width),
    height: int(height),
    pendingWidth: int(width),
    pendingHeight: int(height),
  )
  var opened = false
  defer:
    if not opened:
      client.peer.close()

  client.registry = client.allocateId()
  client.peer.request(Display, 1, [client.registry])
  client.roundTrip()
  if client.compositor == 0 or client.shm == 0 or client.wmBase == 0:
    failWire("Compositor must advertise wl_compositor, wl_shm, and xdg_wm_base")
  client.roundTrip()
  if not client.hasFormat:
    failWire("Compositor does not advertise the requested shared-memory format")

  client.surface = client.allocateId()
  client.shell = client.allocateId()
  client.toplevel = client.allocateId()
  client.peer.request(client.compositor, 0, [client.surface])
  client.peer.request(client.wmBase, 2, [client.shell, client.surface])
  client.peer.request(client.shell, 1, [client.toplevel])
  client.textRequest(client.toplevel, 2, title)
  client.textRequest(client.toplevel, 3, appId)
  client.peer.request(client.surface, 6)
  opened = true
  result = client

func width*(client: WaylandWindow): int =
  client.width
func height*(client: WaylandWindow): int =
  client.height
func closed*(client: WaylandWindow): bool =
  client.closed
func frames*(client: WaylandWindow): int =
  client.frames
func frameTime*(client: WaylandWindow): uint32 =
  client.time

func availableBuffer(client: WaylandWindow): int =
  if client.configured and not client.closed and client.callback == 0:
    for i in 0 ..< client.buffers.len:
      if not client.buffers[i].busy:
        return i
  -1

func canPresent*(client: WaylandWindow): bool =
  ## True when a frame can be submitted without waiting for a host callback.
  client.availableBuffer() >= 0

proc present*(client: WaylandWindow, frame: ShmFrame): bool {.lameRaises.} =
  ## Submits a premultiplied ARGB snapshot, scaled to the current host size.
  ## Returns false while the host is preparing the next frame.
  let index = client.availableBuffer()
  if index < 0:
    return false
  if frame.width <= 0 or frame.height <= 0 or frame.width > MaxShmDimension or
      frame.height > MaxShmDimension or frame.pixels.len != frame.width * frame.height:
    failWire("Invalid frame dimensions")

  if client.buffers[index].width != client.width or
      client.buffers[index].height != client.height:
    client.peer.retire(client.buffers[index])
    client.buffers[index] = client.createBuffer()
  let buffer = client.buffers[index]
  if frame.width == client.width and frame.height == client.height and
      not defined(bigEndian):
    buffer.writePixels(frame.pixels)
  else:
    if not scaleShmPixels(frame, client.width, client.height, client.scaled):
      failWire("Unable to allocate the scaled framebuffer")
    buffer.writePixels(client.scaled)

  client.peer.request(client.surface, 1, [buffer.id, 0, 0])
  client.peer.request(
    client.surface, 2, [0'u32, 0, uint32(client.width), uint32(client.height)]
  )
  client.callback = client.allocateId()
  client.peer.request(client.surface, 3, [client.callback])
  client.peer.request(client.surface, 6)
  client.buffers[index].busy = true
  client.peer.flush()
  true

proc close*(client: WaylandWindow) =
  ## Releases the window and its shared-memory resources.
  if client == nil:
    return
  defer:
    for i in 0 ..< client.buffers.len:
      if client.buffers[i].id != 0:
        client.buffers[i].file.close()
        client.buffers[i] = Buffer()
    client.peer.close()
    client.closed = true
  if client.peer.socketFd >= 0:
    try:
      client.peer.request(client.toplevel, 0)
      client.peer.request(client.shell, 0)
      client.peer.request(client.surface, 0)
      let peer = client.peer
      for i in 0 ..< client.buffers.len:
        peer.retire(client.buffers[i])
      client.peer.request(client.wmBase, 0)
      client.peer.flush()
    except LameError:
      discard # The host can disconnect before processing window teardown.
