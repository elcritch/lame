## Nonblocking Wayland traffic on a connected Unix stream socket.
## Each connection belongs to one event loop. Bytes and descriptors have
## separate FIFO queues because their positions in the stream can differ.

when defined(nimony):
  {.feature: "lenientnils".}

import std/[assertions, deques, options, oserrors]
when defined(nimony):
  import ./private/posixcompat as systemPosix
else:
  import std/posix as systemPosix
when not defined(nimony):
  import ./private/errors
include ./private/errorpragmas
import ./private/oscompat
import ./wire

const
  MaxQueuedBytes = 1024 * 1024
  MaxQueuedFds = 256
  MaxOutgoingChunks = 4096
  MaxSendFds = 253 # Linux SCM_MAX_FD per sendmsg.
  # XNU externalizes rights before copying the control message to userspace.
  # Receive its full UIPC_MAX_CMSG_FD batch before applying our queue limit.
  MaxReceiveFds = 512
  ChunkSize = 16 * 1024
  PumpBytes = 64 * 1024
  PumpCalls = 32

# Machine-word alignment is sufficient for cmsghdr on Darwin and Linux.
type ControlBuffer =
  array[MaxReceiveFds * sizeof(cint) div sizeof(csize_t) + 8, csize_t]

when defined(linux):
  let recvFlags {.importc: "MSG_CMSG_CLOEXEC", header: "<sys/socket.h>".}: cint
else:
  const recvFlags = 0.cint

type OwnedFd = object
  number: cint
  active: bool

proc `=destroy`(fd: OwnedFd) =
  if fd.active:
    discard systemPosix.close(fd.number)

proc `=wasMoved`(fd: var OwnedFd) =
  fd.active = false

proc `=copy`(target: var OwnedFd, source: OwnedFd) {.error.}
proc `=dup`(fd: OwnedFd): OwnedFd {.error.}

func own(fd: cint): OwnedFd =
  OwnedFd(number: fd, active: fd >= 0)

type
  IncomingMessage* = ref object
    ## Complete wire frame. The message keeps its descriptors alive until
    ## closeFds, takeFd, or destruction of the last handle.
    bytes*: seq[byte]
    descriptors: seq[OwnedFd]

  OutgoingChunk = object
    bytes: seq[byte]
    offset: int
    descriptors: seq[OwnedFd]

  Transport* = ref object
    socket: OwnedFd
    eof, writeBlocked: bool
    input: seq[byte]
    head: int
    descriptors: Deque[OwnedFd]
    output: Deque[OutgoingChunk]
    queuedBytes, queuedFds: int

template retryEintr(call: untyped): untyped =
  block:
    var n = call
    while n == -1 and lastErrno() == EINTR:
      n = call
    n

proc closeOnExec(fd: cint) {.lameRaises.} =
  let flags = retryEintr(fcntl(fd, F_GETFD))
  if flags < 0 or retryEintr(fcntl(fd, F_SETFD, flags or FD_CLOEXEC)) < 0:
    failOs(osLastError())

proc newTransport*(fd: cint): Transport {.lameRaises.} =
  ## Takes ownership of a connected Unix stream socket, including on failure.
  var socket = own(fd)
  closeOnExec(fd)
  var
    kind = 0.cint
    kindLen = SockLen(sizeof(kind))
    peer = default(Sockaddr_storage)
    peerLen = SockLen(sizeof(peer))
  if retryEintr(
    getsockopt(SocketHandle(fd), SOL_SOCKET, SO_TYPE, addr kind, addr kindLen)
  ) < 0 or
      retryEintr(
        getpeername(SocketHandle(fd), cast[ptr SockAddr](addr peer), addr peerLen)
      ) < 0:
    failOs(osLastError())
  if kind != SOCK_STREAM or cint(peer.ss_family) != AF_UNIX:
    failWire("Wayland transport requires a connected Unix stream socket")
  let flags = retryEintr(fcntl(fd, F_GETFL))
  if flags < 0 or retryEintr(fcntl(fd, F_SETFL, flags or O_NONBLOCK)) < 0:
    failOs(osLastError())
  when defined(macosx):
    var enabled = 1.cint
    if retryEintr(
      setsockopt(
        SocketHandle(fd),
        SOL_SOCKET,
        SO_NOSIGPIPE,
        addr enabled,
        SockLen(sizeof(enabled)),
      )
    ) < 0:
      failOs(osLastError())
  Transport(socket: move(socket))

func socketFd*(t: Transport): cint =
  ## Borrows the socket for poll. Returns -1 after close.
  if t != nil and t.socket.active: t.socket.number else: -1

when defined(linux):
  type PeerCredentials {.importc: "struct ucred", header: "<sys/socket.h>".} = object
    pid: cint

  let peerCredentials {.importc: "SO_PEERCRED", header: "<sys/socket.h>".}: cint

proc peerPid*(t: Transport): int32 =
  ## The pid of the process at the other end, 0 where the system does not
  ## say (only Linux does, through SO_PEERCRED).
  result = 0'i32
  when defined(linux):
    var credentials = default(PeerCredentials)
    var size = SockLen(sizeof(credentials))
    if getsockopt(
      SocketHandle(t.socketFd), SOL_SOCKET, peerCredentials, addr credentials, addr size
    ) == 0:
      result = int32(credentials.pid)

proc close*(t: Transport) =
  ## Closes the socket and all descriptors still queued in either direction.
  if t != nil:
    t.socket = default(OwnedFd)
    t.descriptors.clear()
    t.output.clear()
    t.queuedBytes = 0
    t.queuedFds = 0
    t.input.setLen(0)
    t.head = 0
    t.eof = true

proc fds*(message: IncomingMessage): seq[cint] =
  ## Borrows descriptor numbers in wire order. A transferred entry is -1.
  result = @[]
  for i in 0 ..< message.descriptors.len:
    result.add(
      if message.descriptors[i].active:
        message.descriptors[i].number
      else:
        -1
    )

proc takeFd*(message: IncomingMessage, index: int): cint {.lameRaises.} =
  ## Transfers one descriptor to the caller.
  if index < 0 or index >= message.descriptors.len or
      not message.descriptors[index].active:
    failWire("descriptor is unavailable")
  result = message.descriptors[index].number
  message.descriptors[index].active = false

proc closeFds*(message: IncomingMessage) =
  ## Closes this message's remaining descriptors. Safe to call repeatedly.
  message.descriptors.setLen(0)

proc collectDescriptors(message: var Tmsghdr): seq[OwnedFd] {.lameRaises.} =
  # Adopt all complete SCM_RIGHTS entries before reporting truncation or
  # making any fallible fcntl calls.
  let headerBytes = int(CMSG_LEN(0))
  let controlEnd = cast[uint](message.msg_control) + uint(message.msg_controllen)
  var complete = (message.msg_flags and MSG_CTRUNC) == 0
  result = @[]
  var header = CMSG_FIRSTHDR(addr message)
  while header != nil:
    let remaining = int(controlEnd - cast[uint](header))
    if remaining < headerBytes or int(header.cmsg_len) < headerBytes:
      complete = false
      break
    let length = min(int(header.cmsg_len), remaining)
    if header.cmsg_level == SOL_SOCKET and header.cmsg_type == SCM_RIGHTS:
      let dataBytes = length - headerBytes
      let data = cast[ptr UncheckedArray[cint]](CMSG_DATA(header))
      for i in 0 ..< dataBytes div sizeof(cint):
        result.add(own(data[i]))
      if dataBytes mod sizeof(cint) != 0:
        complete = false
    if int(header.cmsg_len) > remaining:
      complete = false
      break
    header = CMSG_NXTHDR(addr message, header)
  if not complete:
    failWire("truncated socket control data")
  when not defined(linux):
    for fd in result:
      closeOnExec(fd.number)

proc receivePacketBytes*(t: Transport, dest: pointer, size: int): int {.lameRaises.} =
  ## Read no farther than the current protocol packet. Descriptors may arrive
  ## ahead of the request that consumes them, so save them in stream order.
  var control = default(ControlBuffer)
  var iov = IOVec(iov_base: dest, iov_len: csize_t(size))
  var message = Tmsghdr(msg_iov: addr iov, msg_iovlen: 1, msg_control: addr control[0])
  message.msg_controllen = typeof(message.msg_controllen)(sizeof(control))
  result = recvmsg(SocketHandle(t.socketFd), addr message, recvFlags)
  if result >= 0:
    var delivered = collectDescriptors(message)
    if delivered.len > MaxQueuedFds - t.descriptors.len:
      failWire("too many queued socket descriptors")
    for fd in delivered.mitems:
      t.descriptors.addLast(move(fd))

proc receiveDescriptors*(t: Transport, count: int): IncomingMessage {.lameRaises.} =
  if count < 0 or count > t.descriptors.len:
    failWire("missing socket descriptors")
  result = IncomingMessage()
  for i in 0 ..< count:
    result.descriptors.add(t.descriptors.popFirst())

proc appendInput(t: Transport, bytes: openArray[byte]) {.lameRaises.} =
  let pending = t.input.len - t.head
  if bytes.len > MaxQueuedBytes - pending:
    failWire("Wayland input queue is full")
  if t.head > 0 and (t.head >= pending or t.input.len + bytes.len > MaxQueuedBytes):
    moveMem(addr t.input[0], addr t.input[t.head], pending)
    t.input.setLen(pending)
    t.head = 0
  let start = t.input.len
  t.input.setLen(start + bytes.len)
  if bytes.len > 0:
    copyMem(addr t.input[start], addr bytes[0], bytes.len)

proc readAvailable*(t: Transport): bool {.lameRaises.} =
  ## Reads a bounded batch without waiting. False means EOF. Dispatch buffered
  ## frames before disconnecting. Socket errors and queue overflow are fatal.
  if t.eof:
    return false
  var buffer = default(array[ChunkSize, byte])
  var receivedBytes = 0
  try:
    for attempt in 0 ..< PumpCalls:
      var control = default(ControlBuffer)
      var iov = IOVec(
        iov_base: addr buffer[0],
        iov_len: csize_t(min(buffer.len, PumpBytes - receivedBytes)),
      )
      var message =
        Tmsghdr(msg_iov: addr iov, msg_iovlen: 1, msg_control: addr control[0])
      message.msg_controllen = typeof(message.msg_controllen)(sizeof(control))
      let count = recvmsg(SocketHandle(t.socketFd), addr message, recvFlags)
      if count < 0:
        let error = osLastError()
        if error == OSErrorCode(EINTR):
          continue
        if error == OSErrorCode(EAGAIN) or error == OSErrorCode(EWOULDBLOCK):
          break
        failOs(error)
      var delivered = collectDescriptors(message)
      if count == 0 and delivered.len == 0:
        t.eof = true
        return false
      if delivered.len > MaxQueuedFds - t.descriptors.len:
        failWire("too many queued Wayland descriptors")
      if count > 0:
        t.appendInput(buffer.toOpenArray(0, count - 1))
      for fd in delivered.mitems:
        t.descriptors.addLast(move(fd))
      receivedBytes += count
      if receivedBytes == PumpBytes:
        break
  except LameError:
    t.close()
    raise
  true

proc peekHeader*(t: Transport): Option[MessageHeader] {.lameRaises.} =
  ## Inspects the next frame without consuming bytes or descriptors.
  let available = t.input.len - t.head
  if available < HeaderSize:
    if t.eof and (available != 0 or t.descriptors.len != 0):
      failWire("trailing Wayland bytes or descriptors at EOF")
    return default(Option[MessageHeader])
  wire.peekHeader(t.input.toOpenArray(t.head, t.head + HeaderSize - 1))

proc popMessage*(t: Transport, fdCount: int): Option[IncomingMessage] {.lameRaises.} =
  ## Takes the next frame once its bytes and the signature's descriptors have
  ## arrived. Raises ValueError if EOF makes completion impossible.
  if fdCount < 0 or fdCount > MaxQueuedFds:
    failWire("invalid Wayland descriptor count")
  let header = t.peekHeader()
  if header.isNone:
    return default(Option[IncomingMessage])
  let size = int(header.get.size)
  if t.input.len - t.head < size or t.descriptors.len < fdCount:
    if t.eof:
      failWire("incomplete Wayland message at EOF")
    return default(Option[IncomingMessage])
  let message = IncomingMessage(bytes: t.input[t.head ..< t.head + size])
  for i in 0 ..< fdCount:
    message.descriptors.add(t.descriptors.popFirst())
  t.head += size
  if t.head == t.input.len:
    t.input.setLen(0)
    t.head = 0
  some(message)

func wantsWrite*(t: Transport): bool =
  ## True while the socket needs writable interest in the event loop.
  t.output.len != 0

proc enqueue*(
    t: Transport, bytes: openArray[byte], fds: openArray[cint] = []
) {.lameRaises.} =
  ## Copies stream bytes and duplicates borrowed descriptors. The caller can
  ## release its originals as soon as this returns.
  if t.socketFd < 0:
    failOs(OSErrorCode(EBADF))
  if bytes.len == 0:
    if fds.len != 0:
      failWire("descriptor transfer requires a data byte")
    return
  if bytes.len > MaxQueuedBytes - t.queuedBytes or fds.len > MaxSendFds or
      fds.len > MaxQueuedFds - t.queuedFds or t.output.len >= MaxOutgoingChunks:
    failWire("Wayland output queue is full")
  # Keep adjacent small messages together (e.g. wl_pointer.motion and frame).
  # Preserve send boundaries for descriptors and partially written chunks.
  if fds.len == 0 and t.output.len > 0:
    template last(): untyped =
      t.output.peekLast()

    let start = last.bytes.len
    if last.offset == 0 and last.descriptors.len == 0 and start + bytes.len <= ChunkSize:
      last.bytes.setLen(start + bytes.len)
      copyMem(addr last.bytes[start], addr bytes[0], bytes.len)
      t.queuedBytes += bytes.len
      return
  var chunk = OutgoingChunk(bytes: newSeq[byte](bytes.len))
  copyMem(addr chunk.bytes[0], addr bytes[0], bytes.len)
  for fd in fds:
    let duplicate = duplicateFd(fd)
    if duplicate < 0:
      failOs(osLastError())
    chunk.descriptors.add(own(duplicate))
  t.output.addLast(move(chunk))
  t.queuedBytes += bytes.len
  t.queuedFds += fds.len

proc sendChunk(socket: SocketHandle, chunk: OutgoingChunk, budget: int): int =
  var iov = IOVec(
    iov_base: addr chunk.bytes[chunk.offset],
    iov_len: csize_t(min(budget, chunk.bytes.len - chunk.offset)),
  )
  var message = Tmsghdr(msg_iov: addr iov, msg_iovlen: 1)
  var control = default(ControlBuffer)
  if chunk.descriptors.len != 0:
    let size = csize_t(chunk.descriptors.len * sizeof(cint))
    let space = CMSG_SPACE(size)
    assert space <= csize_t(sizeof(control))
    message.msg_control = addr control[0]
    message.msg_controllen = typeof(message.msg_controllen)(space)
    let header = CMSG_FIRSTHDR(addr message)
    assert header != nil
    header.cmsg_len = typeof(header.cmsg_len)(CMSG_LEN(size))
    header.cmsg_level = SOL_SOCKET
    header.cmsg_type = SCM_RIGHTS
    let data = cast[ptr UncheckedArray[cint]](CMSG_DATA(header))
    for i in 0 ..< chunk.descriptors.len:
      data[i] = chunk.descriptors[i].number
  sendmsg(socket, addr message, MSG_NOSIGNAL)

proc flush*(t: Transport) {.lameRaises.} =
  ## Sends a bounded batch. EAGAIN leaves bytes queued for the next writable
  ## notification. A successful short send transfers its descriptors once.
  t.writeBlocked = false
  var sentBytes = 0
  for attempt in 0 ..< PumpCalls:
    if t.output.len == 0 or sentBytes == PumpBytes:
      break
    let n = sendChunk(SocketHandle(t.socketFd), t.output[0], PumpBytes - sentBytes)
    if n < 0:
      let error = osLastError()
      if error == OSErrorCode(EINTR):
        continue
      if error == OSErrorCode(EAGAIN) or error == OSErrorCode(EWOULDBLOCK):
        t.writeBlocked = true
        break
      t.close()
      failOs(error)
    if n == 0:
      t.close()
      failIo("sendmsg made no progress on a nonempty stream")
    sentBytes += n
    t.queuedFds -= t.output[0].descriptors.len
    t.output[0].descriptors.setLen(0)
    t.output[0].offset += n
    if t.output[0].offset == t.output[0].bytes.len:
      t.queuedBytes -= t.output[0].bytes.len
      discard t.output.popFirst()

proc flushInput*(t: Transport) {.lameRaises.} =
  ## Avoid retrying a full socket on every pointer sample. The display loop
  ## resumes normal flushing when the socket becomes writable.
  if t.wantsWrite and not t.writeBlocked:
    t.flush()
