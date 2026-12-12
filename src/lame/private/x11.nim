## Experimental local X11 core protocol frontend. All state belongs to the
## display event loop. Each connection owns one root-child window and its GCs.

when defined(nimony):
  {.feature: "lenientnils".}
  import ./posixcompat as systemPosix
else:
  import std/posix as systemPosix
  import ./errors
import ../[shm, transport]
import ./[displaysocket, oscompat, scene, x11socket]
from ./xdgshell import Rect, intersect
include ./errorpragmas

const
  root = 0x100'u32
  visual = 0x101'u32
  colormap = 0x102'u32
  idBase = 0x200000'u32
  idMask = 0x1fffff'u32
  maxRequest = 16384 # Including the request header, in bytes.
  maxWindowSize = 1024
  maxDrawPixels = maxWindowSize * maxWindowSize
  exposureMask = 1'u32 shl 15

type
  GraphicsContext = object
    id, foreground: uint32

  Peer = ref object
    transport: Transport
    input: array[maxRequest, byte]
    received: int
    ready: bool
    serial: uint16
    gcs: array[8, GraphicsContext]
    window, events: uint32
    x, y: int
    frame: ShmFrame
    layer: Layer
    mapped, dirty: bool

  X11Server* = ref object
    lock: DisplayLock
    endpoint: DisplaySocket
    peer: Peer

func u16(data: openArray[byte], i: int): int =
  int(data[i]) or (int(data[i + 1]) shl 8)

func s16(data: openArray[byte], i: int): int =
  let n = u16(data, i)
  if n < 32768:
    n
  else:
    n - 65536

func u32(data: openArray[byte], i: int): uint32 =
  uint32(u16(data, i)) or (uint32(u16(data, i + 2)) shl 16)

proc put16(data: var openArray[byte], i: int, n: int) =
  data[i] = byte(n and 255)
  data[i + 1] = byte((n shr 8) and 255)

proc put32(data: var openArray[byte], i: int, n: uint32) =
  put16(data, i, int(n and 65535))
  put16(data, i + 2, int(n shr 16))

proc setup(p: Peer, scene: Scene) {.lameRaises.} =
  var data = default(array[124, byte])
  data[0] = 1
  data.put16(2, 11)
  data.put16(6, (data.len - 8) div 4)
  data.put32(8, 1)
  data.put32(12, idBase)
  data.put32(16, idMask)
  data.put16(24, 4)
  data.put16(26, maxRequest div 4)
  data[28] = 1 # One screen and one pixmap format.
  data[29] = 1
  data[32] = 32 # Little endian, 32-bit bitmap scanline unit/pad.
  data[33] = 32
  data[34] = 8
  data[35] = 255
  for i, ch in "LAME":
    data[40 + i] = byte(ch)
  data[44] = 24
  data[45] = 32
  data[46] = 32
  data.put32(52, root)
  data.put32(56, colormap)
  data.put32(60, 0x00ffffff)
  data.put16(72, int(scene.width))
  data.put16(74, int(scene.height))
  data.put16(76, max(1, int(scene.width) div 4))
  data.put16(78, max(1, int(scene.height) div 4))
  data.put16(80, 1)
  data.put16(82, 1)
  data.put32(84, visual)
  data[90] = 24
  data[91] = 1
  data[92] = 24
  data.put16(94, 1)
  data.put32(100, visual)
  data[104] = 4 # TrueColor.
  data[105] = 8
  data.put16(106, 256)
  data.put32(108, 0xff0000)
  data.put32(112, 0x00ff00)
  data.put32(116, 0x0000ff)
  p.transport.enqueue(data)
  p.ready = true

proc packet(p: Peer, kind: byte): array[32, byte] =
  result = default(array[32, byte])
  result[0] = kind
  result.put16(2, int(p.serial))

proc error(p: Peer, code: byte, value = 0'u32) {.lameRaises.} =
  var reply = p.packet(0)
  reply[1] = code
  reply.put32(4, value)
  reply[10] = p.input[0]
  p.transport.enqueue(reply)

func gcSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.gcs.len:
    if p.gcs[i].id == id:
      return i
  -1

func available(p: Peer, id: uint32): bool =
  (id and not idMask) == idBase and id != p.window and p.gcSlot(id) < 0

func validValues(mask, supported: uint32, size, base: int): bool =
  if (mask and not supported) != 0:
    return false
  var bits = mask
  var bytes = base
  while bits != 0:
    bits = bits and (bits - 1)
    bytes += 4
  size == bytes

func value(
    data: openArray[byte], offset: int, mask, bit: uint32, fallback: uint32
): uint32 =
  if (mask and bit) == 0:
    return fallback
  var lower = mask and (bit - 1)
  var pos = offset
  while lower != 0:
    lower = lower and (lower - 1)
    pos += 4
  data.u32(pos)

proc dropWindow(p: Peer, scene: Scene) =
  if p.layer != nil and p.layer.identity != nil:
    p.layer.identity.alive = false
  scene.remove(p.layer)
  p.frame = ShmFrame()
  p.window = 0
  p.events = 0
  p.mapped = false
  p.dirty = false

proc publish(p: Peer, scene: Scene): bool =
  if p.mapped and p.dirty:
    if not scene.storeFrame(p.layer, p.frame):
      return false
    if not p.layer.mapped:
      scene.show(p.layer, nil, nil)
      if p.layer.identity == nil:
        p.layer.identity = SurfaceIdentity(surfaceId: p.window, alive: true)
      p.layer.x = int64(p.x)
      p.layer.y = int64(p.y)
      p.layer.originX = p.layer.x
      p.layer.originY = p.layer.y
      p.layer.bounds = Rect(
        x: p.layer.x,
        y: p.layer.y,
        width: int64(p.frame.width),
        height: int64(p.frame.height),
      )
    scene.markSurfaceChanged(p.layer, SurfaceDamage(full: true))
    p.dirty = false
  true

proc dispatch(p: Peer, scene: Scene, data: openArray[byte]) {.lameRaises.} =
  # Every branch checks the fixed header before inspecting variable fields.
  template require(test: bool, code: byte, bad = 0'u32) =
    if not test:
      p.error(code, bad)
      return

  template id(): uint32 =
    data.u32(4)

  template windowRequest() =
    require(data.len == 8, 16)
    require(p.window != 0 and id == p.window, 3, id)

  case data[0]
  of 1: # CreateWindow, one borderless InputOutput child of the root.
    require(data.len >= 32, 16)
    require(p.available(id), 14, id)
    require(p.window == 0, 11)
    require(data.u32(8) == root, 3, data.u32(8))
    require(
      data[1] in [0'u8, 24] and data.u16(20) == 0 and data.u16(22) in [0, 1] and
        data.u32(24) in [0'u32, visual],
      8,
    )
    let w = data.u16(16)
    let h = data.u16(18)
    require(w > 0 and h > 0, 2)
    require(w <= maxWindowSize and h <= maxWindowSize, 11)
    let mask = data.u32(28)
    require(validValues(mask, 2'u32 or 8 or 2048, data.len, 32), 2, mask)
    let events = data.value(32, mask, 2048, 0)
    require((events and not exposureMask) == 0, 2, events)
    let color = data.value(32, mask, 2, 0) or 0xff000000'u32
    p.window = id
    p.events = events
    p.x = data.s16(12)
    p.y = data.s16(14)
    p.frame = ShmFrame(width: w, height: h, pixels: newSeq[uint32](w * h))
    for i in 0 ..< p.frame.pixels.len:
      p.frame.pixels[i] = color
  of 2: # ChangeWindowAttributes: event mask only.
    require(data.len >= 12, 16)
    require(id != 0 and id == p.window, 3, id)
    let mask = data.u32(8)
    require(validValues(mask, 2048, data.len, 12), 2, mask)
    let events = data.value(12, mask, 2048, p.events)
    require((events and not exposureMask) == 0, 2, events)
    p.events = events
  of 4: # DestroyWindow
    windowRequest()
    p.dropWindow(scene)
  of 8: # MapWindow
    windowRequest()
    if not p.mapped:
      p.mapped = true
      p.dirty = true
      if (p.events and exposureMask) != 0:
        var event = p.packet(12)
        event.put32(4, id)
        event.put16(12, p.frame.width)
        event.put16(14, p.frame.height)
        p.transport.enqueue(event)
  of 10: # UnmapWindow
    windowRequest()
    p.mapped = false
    scene.hide(p.layer)
  of 20: # GetProperty: all properties are absent.
    require(data.len == 24, 16)
    require(id == root or (id != 0 and id == p.window), 3, id)
    p.transport.enqueue(p.packet(1))
  of 43: # GetInputFocus, also used by XSync.
    require(data.len == 4, 16)
    var reply = p.packet(1)
    reply.put32(8, 1) # PointerRoot.
    p.transport.enqueue(reply)
  of 55, 56: # CreateGC, ChangeGC
    let create = data[0] == 55
    let base = if create: 16 else: 12
    require(data.len >= base, 16)
    var slot = -1
    if create:
      require(p.available(id), 14, id)
      let drawable = data.u32(8)
      require(drawable == root or (drawable != 0 and drawable == p.window), 9, drawable)
      slot = p.gcSlot(0)
      require(slot >= 0, 11)
    else:
      slot = p.gcSlot(id)
      require(id != 0 and slot >= 0, 13, id)
    let mask = data.u32(base - 4)
    require(validValues(mask, 4'u32 or 8, data.len, base), 2, mask)
    let fg = data.value(base, mask, 4, p.gcs[slot].foreground)
    p.gcs[slot] = GraphicsContext(id: id, foreground: fg or 0xff000000'u32)
  of 60: # FreeGC
    require(data.len == 8, 16)
    let slot = p.gcSlot(id)
    require(id != 0 and slot >= 0, 13, id)
    p.gcs[slot] = GraphicsContext()
  of 70: # PolyFillRectangle, solid GXcopy. Clip against the window.
    require(data.len >= 12 and (data.len - 12) mod 8 == 0, 16)
    require(id != 0 and id == p.window, 9, id)
    let gc = data.u32(8)
    let slot = p.gcSlot(gc)
    require(gc != 0 and slot >= 0, 13, gc)
    var areas = default(array[16, Rect])
    let count = (data.len - 12) div 8
    require(count <= areas.len, 11)
    let bounds = Rect(width: int64(p.frame.width), height: int64(p.frame.height))
    var work = 0'i64
    for i in 0 ..< count:
      let pos = 12 + i * 8
      let area = intersect(
        bounds,
        Rect(
          x: int64(data.s16(pos)),
          y: int64(data.s16(pos + 2)),
          width: int64(data.u16(pos + 4)),
          height: int64(data.u16(pos + 6)),
        ),
      )
      areas[i] = area
      work += area.width * area.height
    require(work <= maxDrawPixels, 11)
    for i in 0 ..< count:
      let area = areas[i]
      for y in int(area.y) ..< int(area.y + area.height):
        for x in int(area.x) ..< int(area.x + area.width):
          p.frame.pixels[y * p.frame.width + x] = p.gcs[slot].foreground
    p.dirty = true
  of 72: # PutImage: the single advertised ZPixmap format.
    require(data.len >= 24, 16)
    require(id != 0 and id == p.window, 9, id)
    let gc = data.u32(8)
    require(gc != 0 and p.gcSlot(gc) >= 0, 13, gc)
    require(data[1] == 2 and data[20] == 0 and data[21] == 24, 8)
    let w = data.u16(12)
    let h = data.u16(14)
    require(int64(w) * int64(h) * 4 == data.len - 24, 16)
    let dx = data.s16(16)
    let dy = data.s16(18)
    for row in max(0, -dy) ..< min(h, p.frame.height - dy):
      for col in max(0, -dx) ..< min(w, p.frame.width - dx):
        let pixel = data.u32(24 + (row * w + col) * 4)
        p.frame.pixels[(dy + row) * p.frame.width + dx + col] = pixel or 0xff000000'u32
    p.dirty = true
  of 98: # QueryExtension: no extensions advertised.
    require(data.len >= 8 and data.len == 8 + ((data.u16(4) + 3) div 4) * 4, 16)
    p.transport.enqueue(p.packet(1))
  of 127:
    discard
  # NoOperation
  else:
    p.error(1) # BadRequest

proc recv(
  fd: cint, data: pointer, size: csize_t, flags: cint
): int {.importc, header: "<sys/socket.h>".}

proc service(p: Peer, scene: Scene, readable: bool): bool {.lameRaises.} =
  if readable:
    for attempt in 0 ..< 16:
      let header = if p.ready: 4 else: 12
      template receiveTo(target: int) =
        if p.received < target:
          let count = recv(
            p.transport.socketFd,
            addr p.input[p.received],
            csize_t(target - p.received),
            0,
          )
          if count < 0:
            if lastErrno() == EINTR:
              continue
            if lastErrno() in [EAGAIN, EWOULDBLOCK]:
              break
            return false
          if count == 0:
            return false
          p.received += count
          if p.received < target:
            continue

      receiveTo(header)
      var size = header
      if p.ready:
        size = p.input.u16(2) * 4
      else:
        if p.input[0] != byte('l') or p.input.u16(2) != 11:
          return false
        size = 12 + ((p.input.u16(6) + 3) div 4 + (p.input.u16(8) + 3) div 4) * 4
      if size < header or size > maxRequest:
        return false
      receiveTo(size)
      if p.ready:
        p.serial = uint16((int(p.serial) + 1) and 65535)
        p.dispatch(scene, p.input.toOpenArray(0, size - 1))
      else:
        if scene.width <= 0 or scene.height <= 0 or scene.width > 65535 or
            scene.height > 65535:
          return false
        p.setup(scene)
      p.received = 0
      # Yield after one allocation or raster operation so Wayland stays responsive.
      if p.input[0] in [1'u8, 70, 72]:
        break
  if not p.publish(scene):
    return false
  p.transport.flush()
  true

proc openX11*(number: int): X11Server {.lameRaises.} =
  let lock = reserveDisplay(number)
  let endpoint = listenOnDisplay(number)
  X11Server(lock: lock, endpoint: endpoint)

proc disconnect(server: X11Server, scene: Scene) =
  if server.peer != nil:
    server.peer.dropWindow(scene)
    server.peer.transport.close()
    server.peer = nil

proc close*(server: X11Server, scene: Scene) =
  if server != nil:
    server.disconnect(scene)
    server.endpoint.close()
    server.lock.close()

proc pollInterests*(server: X11Server, polls: var seq[TPollfd]) =
  polls.add(TPollfd(fd: server.endpoint.fd, events: POLLIN))
  var client = TPollfd(fd: -1)
  if server.peer != nil:
    client = TPollfd(fd: server.peer.transport.socketFd, events: POLLIN)
    if server.peer.transport.wantsWrite:
      client.events = client.events or POLLOUT
  polls.add(client)

proc dispatchX11*(server: X11Server, scene: Scene, listener, peer: cshort): bool =
  ## False asks the display loop to back off accepting after fd exhaustion.
  if peer != 0 and server.peer != nil:
    try:
      if (peer and (POLLERR or POLLNVAL)) != 0 or
          not server.peer.service(scene, (peer and (POLLIN or POLLHUP)) != 0):
        server.disconnect(scene)
    except LameError:
      server.disconnect(scene)
  if (listener and POLLIN) != 0:
    let fd = cint(accept(SocketHandle(server.endpoint.fd), nil, nil))
    if fd < 0:
      return lastErrno() != EMFILE and lastErrno() != ENFILE
    else:
      if server.peer != nil or not sameUser(fd):
        discard systemPosix.close(fd)
      else:
        try:
          server.peer = Peer(transport: newTransport(fd))
        except LameError:
          discard # newTransport takes ownership, including on failure.
  true
