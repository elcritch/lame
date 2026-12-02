## A single-threaded, owner-private RFB server (RFC 6143).

{.feature: "lenientnils".}
{.feature: "assumeSync".}

from std/os import isAbsolute, splitPath
from std/posix/posix import S_ISDIR, chmod
import lame/private/[oscompat, posixcompat, rfbpixels]
from lame/private/xdgshell import Rect
import lame/shm
import ./rfbevents

const
  protocolVersion = "RFB 003.008\n"
  rawEncoding = 0'i32
  zrleEncoding = 16'i32
  desktopSizeEncoding = -223'i32
  maxViewers = 8
  maxDamageRects = 64
  maxRequests = 32
  maxClipboardBytes = 1024 * 1024
  readBudget = 64 * 1024
  writeBudget = 512 * 1024
  stripBytes = 256 * 1024
  stripsPerDispatch = 2

type
  ClientCleanup* = proc(data: pointer) {.cdecl, raises: [].}
  KeyHandler* =
    proc(client: ptr VncClient, symbol: uint32, pressed: bool) {.cdecl, raises: [].}
  PointerHandler* =
    proc(client: ptr VncClient, x, y: uint16, buttons: uint32) {.cdecl, raises: [].}

  ClientPhase = enum
    version
    security
    clientInit
    ready

  Frame = ref ShmFrame
  Request = object
    area: Rect
    incremental: bool

  Update = object
    frame: Frame
    rects: seq[Rect]
    index, rows: int
    format: RfbPixelFormat
    encoding: int32

  VncClient* = object
    fd: cint
    phase: ClientPhase
    minor: uint8
    format: RfbPixelFormat
    encoding: int32
    desktopSize: bool
    width, height: int
    damage: seq[Rect]
    requests: seq[Request]
    update: Update
    encoder: ZrleEncoder
    input: array[8192, char]
    inputLen: int
    encodingsRemaining, skipBytes: int
    pendingEncoding: int32
    pendingDesktopSize: bool
    output: string
    sent: int
    writing, closeAfterWrite: bool
    inputContext, cleanupContext: pointer
    cleanup: ClientCleanup

  VncOutput* = object ## Owns the listener, its socket path and all client sockets.
    queue: cint = -1
    listener: cint = -1
    path, name: string
    device: Dev
    inode: Ino
    frame: Frame
    clients: array[maxViewers, ref VncClient]
    inputContext: pointer
    key: KeyHandler
    pointerEvent: PointerHandler

{.push header: "<sys/socket.h>", cdecl, raises: [].}
proc recv(fd: cint, data: pointer, size: csize_t, flags: cint): int {.importc.}
proc send(fd: cint, data: pointer, size: csize_t, flags: cint): int {.importc.}
{.pop.}

proc memmove(
  dst, src: pointer, size: csize_t
): pointer {.importc, header: "<string.h>", cdecl, raises: [].}

func empty(rect: Rect): bool =
  rect.width <= 0 or rect.height <= 0

func bounds(width, height: int): Rect =
  Rect(width: int64(width), height: int64(height))

func intersection(a, b: Rect): Rect =
  let x = max(a.x, b.x)
  let y = max(a.y, b.y)
  Rect(
    x: x,
    y: y,
    width: max(0'i64, min(a.x + a.width, b.x + b.width) - x),
    height: max(0'i64, min(a.y + a.height, b.y + b.height) - y),
  )

func boundingRect(a, b: Rect): Rect =
  if a.empty():
    return b
  let x = min(a.x, b.x)
  let y = min(a.y, b.y)
  Rect(
    x: x,
    y: y,
    width: max(a.x + a.width, b.x + b.width) - x,
    height: max(a.y + a.height, b.y + b.height) - y,
  )

proc addRect(region: var seq[Rect], x, y, width, height: int64) =
  if width > 0 and height > 0:
    region.add(Rect(x: x, y: y, width: width, height: height))

proc subtract(region: var seq[Rect], covered: Rect) =
  var remains: seq[Rect] = @[]
  for area in region:
    let hit = intersection(area, covered)
    if hit.empty():
      remains.add(area)
      continue
    let right = hit.x + hit.width
    let bottom = hit.y + hit.height
    remains.addRect(area.x, area.y, area.width, hit.y - area.y)
    remains.addRect(area.x, hit.y, hit.x - area.x, hit.height)
    remains.addRect(right, hit.y, area.x + area.width - right, hit.height)
    remains.addRect(area.x, bottom, area.width, area.y + area.height - bottom)
  region = move(remains)

proc limitDamage(region: var seq[Rect]) =
  # A fragmented region may overestimate damage, but it never forgets it.
  if region.len > maxDamageRects:
    var area = Rect()
    for rect in region:
      area = boundingRect(area, rect)
    region = @[area]

proc addDamage(region: var seq[Rect], rect: Rect) =
  region.subtract(rect)
  region.add(rect)
  region.limitDamage()

func validFrameSize*(width, height: int): bool =
  width > 0 and height > 0 and width <= MaxShmDimension and height <= MaxShmDimension and
    int64(width) * int64(height) <= int64(MaxShmFrameBytes div sizeof(uint32))

func byteAt(data: openArray[char], i: int): uint8 =
  uint8(data[i])

func read16(data: openArray[char], i: int): uint16 =
  (uint16(data.byteAt(i)) shl 8) or uint16(data.byteAt(i + 1))

func read32(data: openArray[char], i: int): uint32 =
  (uint32(data.read16(i)) shl 16) or uint32(data.read16(i + 2))

proc add16(dst: var string, value: uint16) =
  dst.add(char(value shr 8))
  dst.add(char(value and 0xff))

proc add32(dst: var string, value: uint32) =
  dst.add16(uint16(value shr 16))
  dst.add16(uint16(value and 0xffff))

proc addRectangle(dst: var string, rect: Rect, encoding: int32) =
  dst.add16(uint16(rect.x))
  dst.add16(uint16(rect.y))
  dst.add16(uint16(rect.width))
  dst.add16(uint16(rect.height))
  dst.add32(cast[uint32](encoding))

proc addUpdate(dst: var string, rects: uint16) =
  dst.add("\0\0")
  dst.add16(rects)

proc addFormat(dst: var string, fmt: RfbPixelFormat) =
  dst.add(char(fmt.bitsPerPixel))
  dst.add(char(fmt.depth))
  dst.add(char(fmt.bigEndian))
  dst.add(char(fmt.trueColor))
  dst.add16(fmt.redMax)
  dst.add16(fmt.greenMax)
  dst.add16(fmt.blueMax)
  dst.add(char(fmt.redShift))
  dst.add(char(fmt.greenShift))
  dst.add(char(fmt.blueShift))
  dst.add("\0\0\0")

func readFormat(data: openArray[char], i: int): RfbPixelFormat =
  RfbPixelFormat(
    bitsPerPixel: data.byteAt(i),
    depth: data.byteAt(i + 1),
    bigEndian: data[i + 2] != '\0',
    trueColor: data[i + 3] != '\0',
    redMax: data.read16(i + 4),
    greenMax: data.read16(i + 6),
    blueMax: data.read16(i + 8),
    redShift: data.byteAt(i + 10),
    greenShift: data.byteAt(i + 11),
    blueShift: data.byteAt(i + 12),
  )

proc configureSocket(fd: cint): bool =
  let flags = fcntl(fd, F_GETFL)
  if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0 or
      fcntl(fd, F_SETFD, FD_CLOEXEC) < 0:
    return false
  when defined(macosx):
    var one = 1.cint
    if setsockopt(
      SocketHandle(fd), SOL_SOCKET, SO_NOSIGPIPE, addr one, SockLen(sizeof(one))
    ) < 0:
      return false
  true

proc disconnect(output: VncOutput, index: int) =
  let client = output.clients[index]
  if client == nil or client.fd < 0:
    return
  discard posixcompat.close(client.fd)
  client.fd = -1
  client.encoder.close()
  if client.cleanup != nil:
    client.cleanup(client.cleanupContext)
  client.cleanup = nil

proc drop(output: var VncOutput, index: int) =
  output.disconnect(index)
  output.clients[index] = nil

proc disconnectViewers*(output: var VncOutput) =
  ## Discard every pending update, including connections still handshaking.
  for i in 0 ..< output.clients.len:
    output.drop(i)

proc removeSocket(output: VncOutput) =
  if output.path.len != 0:
    var path = output.path
    var info = default(Stat)
    if lstat(path.cPath, info) == 0 and S_ISSOCK(info.st_mode) and
        info.st_dev == output.device and info.st_ino == output.inode:
      discard unlink(path.cPath)

proc releaseSockets(output: VncOutput) =
  for i in 0 ..< output.clients.len:
    output.disconnect(i)
  if output.listener >= 0:
    output.removeSocket()
    discard posixcompat.close(output.listener)
  if output.queue >= 0:
    discard posixcompat.close(output.queue)

proc close*(output: var VncOutput) =
  output.releaseSockets()
  output.clients = default(array[maxViewers, ref VncClient])
  output.listener = -1
  output.queue = -1
  output.path = ""
  output.name = ""
  output.frame = nil
  output.inputContext = nil
  output.key = nil
  output.pointerEvent = nil

proc `=destroy`(output: VncOutput) =
  output.releaseSockets()
  `=destroy`(output.path)
  `=destroy`(output.name)
  `=destroy`(output.frame)
  `=destroy`(output.clients)

proc `=wasMoved`(output: var VncOutput) =
  output.listener = -1
  output.queue = -1
  `=wasMoved`(output.path)
  `=wasMoved`(output.name)
  `=wasMoved`(output.frame)
  `=wasMoved`(output.clients)
  output.inputContext = nil
  output.key = nil
  output.pointerEvent = nil

proc `=copy`(dest: var VncOutput, src: VncOutput) {.error.}
proc `=dup`(output: VncOutput): VncOutput {.error.}

proc openOutput*(output: var VncOutput, name = "LAME desktop"): bool =
  if output.queue >= 0 or name.len > 255:
    return false
  output.queue = openEvents()
  if output.queue < 0:
    return false
  output.name = name
  true

func isOpen*(output: VncOutput): bool =
  output.queue >= 0

func eventFd*(output: VncOutput): cint =
  output.queue

proc listenPrivate*(output: var VncOutput, path: string): bool =
  const pathCapacity = default(Sockaddr_un).sun_path.len
  if not output.isOpen() or output.listener >= 0 or output.frame == nil or
      not path.isAbsolute or '\0' in path or path.len >= pathCapacity:
    return false
  var directory = path.splitPath().head
  var info = default(Stat)
  if lstat(directory.cPath, info) != 0 or not S_ISDIR(info.st_mode) or
      info.st_uid != geteuid() or (info.st_mode and Mode(0o777)) != Mode(0o700):
    return false

  let socket = posixcompat.socket(AF_UNIX, SOCK_STREAM, 0)
  let fd = cint(socket)
  if fd < 0:
    return false
  var listening = false
  defer:
    if not listening:
      output.removeSocket()
      output.path = ""
      discard posixcompat.close(fd)
  var address = makeUnixAddr(path)
  if not configureSocket(fd) or
      bindSocket(socket, cast[ptr SockAddr](addr address), SockLen(sizeof(Sockaddr_un))) <
      0:
    return false
  var nativePath = path
  if lstat(nativePath.cPath, info) != 0 or not S_ISSOCK(info.st_mode) or
      info.st_uid != geteuid():
    return false
  output.path = path
  output.device = info.st_dev
  output.inode = info.st_ino
  if chmod(nativePath.cPath, Mode(0o600)) != 0 or listen(socket, maxViewers.cint) != 0 or
      not output.queue.watch(fd, write = false, added = false):
    return false
  output.listener = fd
  listening = true
  true

proc hasViewers*(output: VncOutput): bool =
  for i in 0 ..< output.clients.len:
    let client = output.clients[i]
    if client != nil and client.fd >= 0 and client.phase == ready:
      return true
  false

proc setInputHandlers*(
    output: var VncOutput,
    context: pointer,
    key: KeyHandler,
    pointerEvent: PointerHandler,
) =
  output.inputContext = context
  output.key = key
  output.pointerEvent = pointerEvent

proc inputContext*(client: ptr VncClient): pointer =
  client.inputContext

proc onDisconnect*(client: ptr VncClient, context: pointer, callback: ClientCleanup) =
  client.cleanupContext = context
  client.cleanup = callback

proc rowsPerStrip(rect: Rect, fmt: RfbPixelFormat): int =
  max(1, stripBytes div (int(rect.width) * (int(fmt.bitsPerPixel) div 8)))

proc beginUpdate(client: var VncClient, frame: Frame): bool =
  if client.requests.len == 0:
    return true
  if (client.width, client.height) != (frame.width, frame.height):
    if not client.desktopSize:
      return false
    client.output.addUpdate(1)
    client.output.addRectangle(bounds(frame.width, frame.height), desktopSizeEncoding)
    client.width = frame.width
    client.height = frame.height
    client.requests.setLen(0)
    return true

  let desktop = bounds(frame.width, frame.height)
  for i in 0 ..< client.requests.len:
    let request = client.requests[i]
    let area = intersection(request.area, desktop)
    var rects: seq[Rect] = @[]
    if not area.empty():
      if request.incremental:
        for damage in client.damage:
          let rect = intersection(area, damage)
          if not rect.empty():
            rects.add(rect)
        if rects.len == 0:
          continue
      else:
        rects.add(area)
      client.damage.subtract(area)
      client.damage.limitDamage()

    client.requests.delete(i)
    var count = 0
    for rect in rects:
      let rows = rowsPerStrip(rect, client.format)
      count += (int(rect.height) + rows - 1) div rows
    if count > int(high(uint16)):
      return false
    client.output.addUpdate(uint16(count))
    if rects.len > 0:
      client.update = Update(
        frame: frame,
        rects: move(rects),
        format: client.format,
        encoding: client.encoding,
      )
    return true
  true

proc nextStrip(client: var VncClient): bool =
  let i = client.update.index
  let area = client.update.rects[i]
  let rows = rowsPerStrip(area, client.update.format)
  let height = min(rows, int(area.height) - client.update.rows)
  let rect = Rect(
    x: area.x,
    y: area.y + int64(client.update.rows),
    width: area.width,
    height: int64(height),
  )
  let frame = client.update.frame
  let format = client.update.format
  let encoding = client.update.encoding
  client.output.addRectangle(rect, encoding)
  let encoded =
    if encoding == zrleEncoding:
      encodeZrle(client.encoder, frame[], rect, format, client.output)
    else:
      encodeRaw(frame[], rect, format, client.output)
  client.update.rows += height
  if client.update.rows == int(area.height):
    client.update.rows = 0
    inc client.update.index
    if client.update.index == client.update.rects.len:
      client.update = Update()
  encoded

proc wantsWrite(client: VncClient, frame: Frame): bool =
  if client.sent < client.output.len or client.update.frame != nil or
      client.closeAfterWrite:
    return true
  if frame == nil or client.requests.len == 0:
    return false
  if (client.width, client.height) != (frame.width, frame.height):
    return true
  let desktop = bounds(frame.width, frame.height)
  for request in client.requests:
    if not request.incremental or intersection(request.area, desktop).empty():
      return true
    for rect in client.damage:
      if not intersection(request.area, rect).empty():
        return true
  false

proc refreshWatch(output: var VncOutput, index: int) =
  let client = output.clients[index]
  let write = client[].wantsWrite(output.frame)
  if write != client.writing:
    if output.queue.watch(client.fd, write, added = true):
      client.writing = write
    else:
      output.drop(index)

proc publish*(output: var VncOutput, snapshot: sink ShmFrame, damage = Rect()): bool =
  if not output.isOpen() or not validFrameSize(snapshot.width, snapshot.height) or
      snapshot.packedPixels().len == 0:
    return false
  let desktop = bounds(snapshot.width, snapshot.height)
  let resized =
    output.frame == nil or
    (snapshot.width, snapshot.height) != (output.frame.width, output.frame.height)
  var changed = desktop
  if not resized and damage.x >= 0 and damage.y >= 0 and not damage.empty() and
      damage.width <= desktop.width - damage.x and
      damage.height <= desktop.height - damage.y:
    changed = damage
  output.frame = Frame()
  output.frame[] = move(snapshot)
  for i in 0 ..< output.clients.len:
    let client = output.clients[i]
    if client != nil and client.phase == ready:
      if resized:
        client.damage = @[desktop]
      else:
        client.damage.addDamage(changed)
      output.refreshWatch(i)
  true

proc publishBlack*(output: var VncOutput, width, height: int): bool =
  if not output.isOpen() or not validFrameSize(width, height):
    return false
  output.publish(
    ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
  )

proc handleRequest(client: var VncClient, offset: int): bool =
  let area = Rect(
    x: int64(client.input.read16(offset + 2)),
    y: int64(client.input.read16(offset + 4)),
    width: int64(client.input.read16(offset + 6)),
    height: int64(client.input.read16(offset + 8)),
  )
  let incremental = client.input[offset + 1] != '\0'
  for i in 0 ..< client.requests.len:
    let old = client.requests[i].area
    if (old.x, old.y, old.width, old.height) == (
      area.x, area.y, area.width, area.height
    ):
      client.requests[i].incremental = incremental and client.requests[i].incremental
      return true
  if client.requests.len >= maxRequests:
    return false
  client.requests.add(Request(area: area, incremental: incremental))
  true

func clientVersion(data: openArray[char], offset: int): uint8 =
  for i in 0 ..< protocolVersion.len:
    case i
    of 4 .. 6, 8 .. 10:
      if data[offset + i] notin {'0' .. '9'}:
        return 0
    else:
      if data[offset + i] != protocolVersion[i]:
        return 0
  if data[offset + 4] == '0' and data[offset + 5] == '0' and data[offset + 6] == '3' and
      data[offset + 8] == '0' and data[offset + 9] == '0':
    case data[offset + 10]
    of '7':
      return 7
    of '8':
      return 8
    else:
      discard
  # RFC 6143 Appendix A defines the 3.3 handshake as the fallback.
  3

proc consume(output: var VncOutput, index: int, offset: var int): bool =
  let client = output.clients[index]
  while offset < client.inputLen:
    let available = client.inputLen - offset
    case client.phase
    of version:
      if available < protocolVersion.len:
        break
      client.minor = client.input.clientVersion(offset)
      if client.minor == 0:
        return false
      if client.minor == 3:
        client.output.add32(1)
        client.phase = clientInit
      else:
        client.output.add("\1\1")
        client.phase = security
      offset += protocolVersion.len
    of security:
      if client.input[offset] != '\1':
        if client.minor == 8:
          const reason = "Unsupported security type"
          client.output.add32(1)
          client.output.add32(uint32(reason.len))
          client.output.add(reason)
          client.closeAfterWrite = true
          return true
        return false
      if client.minor == 8:
        client.output.add32(0)
      client.phase = clientInit
      inc offset
    of clientInit:
      if client.input[offset] == '\0':
        for other in 0 ..< output.clients.len:
          if other != index:
            output.drop(other)
      let frame = output.frame
      client.width = frame.width
      client.height = frame.height
      client.format = defaultRfbPixelFormat()
      client.output.add16(uint16(frame.width))
      client.output.add16(uint16(frame.height))
      client.output.addFormat(client.format)
      client.output.add32(uint32(output.name.len))
      client.output.add(output.name)
      client.damage = @[bounds(frame.width, frame.height)]
      client.phase = ready
      inc offset
    of ready:
      if client.skipBytes != 0:
        let count = min(client.skipBytes, available)
        client.skipBytes -= count
        offset += count
        continue
      if client.encodingsRemaining != 0:
        if available < 4:
          break
        let encoding = cast[int32](client.input.read32(offset))
        if encoding == desktopSizeEncoding:
          client.pendingDesktopSize = true
        elif client.pendingEncoding < 0 and
            (encoding == rawEncoding or encoding == zrleEncoding):
          client.pendingEncoding = encoding
        dec client.encodingsRemaining
        if client.encodingsRemaining == 0:
          client.desktopSize = client.pendingDesktopSize
          client.encoding = max(rawEncoding, client.pendingEncoding)
        offset += 4
        continue

      case client.input[offset]
      of '\0': # SetPixelFormat
        if available < 20:
          break
        let format = client.input.readFormat(offset + 4)
        if not validPixelFormat(format):
          return false
        client.format = format
        offset += 20
      of '\2': # SetEncodings
        if available < 4:
          break
        client.encodingsRemaining = int(client.input.read16(offset + 2))
        client.pendingEncoding = -1
        client.pendingDesktopSize = false
        if client.encodingsRemaining == 0:
          client.encoding = rawEncoding
          client.desktopSize = false
        offset += 4
      of '\3': # FramebufferUpdateRequest
        if available < 10:
          break
        if not client[].handleRequest(offset):
          return false
        offset += 10
      of '\4': # KeyEvent
        if available < 8:
          break
        if output.key != nil:
          output.key(
            addr client[],
            client.input.read32(offset + 4),
            client.input[offset + 1] != '\0',
          )
        offset += 8
      of '\5': # PointerEvent
        if available < 6:
          break
        if output.pointerEvent != nil:
          output.pointerEvent(
            addr client[],
            client.input.read16(offset + 2),
            client.input.read16(offset + 4),
            uint32(client.input.byteAt(offset + 1)),
          )
        offset += 6
      of '\6': # ClientCutText
        if available < 8:
          break
        let count = client.input.read32(offset + 4)
        if count > maxClipboardBytes.uint32:
          return false
        client.skipBytes = int(count)
        offset += 8
      else:
        return false
  true

proc serviceRead(output: var VncOutput, index: int): bool =
  let client = output.clients[index]
  var budget = readBudget
  while budget > 0:
    let capacity = min(budget, client.input.len - client.inputLen)
    let count =
      recv(client.fd, addr client.input[client.inputLen], csize_t(capacity), 0)
    if count <= 0:
      return
        count < 0 and
        (lastErrno() == EAGAIN or lastErrno() == EWOULDBLOCK or lastErrno() == EINTR)
    budget -= count
    client.inputLen += count
    var consumed = 0
    if not output.consume(index, consumed):
      return false
    if client.closeAfterWrite:
      return true
    client.inputLen -= consumed
    if client.inputLen > 0 and consumed > 0:
      discard memmove(
        addr client.input[0], addr client.input[consumed], csize_t(client.inputLen)
      )
  true

proc serviceWrite(client: var VncClient, frame: Frame): bool =
  var budget = writeBudget
  var strips = stripsPerDispatch
  while budget > 0:
    if client.sent == client.output.len:
      client.output.setLen(0)
      client.sent = 0
      if client.closeAfterWrite:
        return false
      if client.update.frame != nil:
        # A highly compressible update can cost CPU without using the wire budget.
        if strips == 0:
          return true
        dec strips
        if not client.nextStrip():
          return false
      elif client.phase == ready and not client.beginUpdate(frame):
        return false
      if client.output.len == 0:
        return true
    let capacity = min(budget, client.output.len - client.sent)
    let count = send(
      client.fd,
      client.output.readRawDataStable(client.sent),
      csize_t(capacity),
      (when defined(macosx): 0.cint else: MSG_NOSIGNAL),
    )
    if count <= 0:
      return
        count < 0 and
        (lastErrno() == EAGAIN or lastErrno() == EWOULDBLOCK or lastErrno() == EINTR)
    client.sent += count
    budget -= count
  true

proc acceptClients(output: var VncOutput) =
  for _ in 0 ..< maxViewers:
    let fd = cint(accept(SocketHandle(output.listener), nil, nil))
    if fd < 0:
      return
    var slot = -1
    for i in 0 ..< output.clients.len:
      if output.clients[i] == nil:
        slot = i
        break
    if slot < 0 or not configureSocket(fd) or
        not output.queue.watch(fd, write = true, added = false):
      discard posixcompat.close(fd)
      continue
    new(output.clients[slot])
    let client = output.clients[slot]
    client.fd = fd
    client.output = protocolVersion
    client.writing = true
    client.inputContext = output.inputContext

proc dispatch*(output: var VncOutput) =
  if output.listener < 0:
    return
  output.queue.drain()
  var watched = default(array[1 + maxViewers, TPollfd])
  watched[0] = TPollfd(fd: output.listener, events: POLLIN)
  for i in 0 ..< output.clients.len:
    let client = output.clients[i]
    watched[i + 1].fd = -1
    if client != nil:
      watched[i + 1] = TPollfd(fd: client.fd, events: POLLIN)
      if client.writing:
        watched[i + 1].events = POLLIN or POLLOUT
  if poll(addr watched[0], Tnfds(watched.len), 0) <= 0:
    return
  for i in 0 ..< output.clients.len:
    let client = output.clients[i]
    let events = watched[i + 1].revents
    if client == nil or events == 0:
      continue
    if (events and (POLLERR or POLLHUP or POLLNVAL)) != 0 or (
      (events and POLLIN) != 0 and not client.closeAfterWrite and
      not output.serviceRead(i)
    ) or not client[].serviceWrite(output.frame):
      output.drop(i)
    else:
      output.refreshWatch(i)
  if (watched[0].revents and POLLIN) != 0:
    output.acceptClients()
