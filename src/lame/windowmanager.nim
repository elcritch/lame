## Private window manager connection, separate from the Wayland display socket.

when defined(nimony):
  {.feature: "lenientnils".}
  import ./private/posixcompat as posix
else:
  import std/[nativesockets, posix]
  import ./private/errors

import std/[algorithm, os, oserrors]
import ./server
import ./private/[displaysocket, oscompat, windowmanagerwire]
include ./private/errorpragmas

export WindowManagerState, PlacementStatus

const FrameHeaderSize = 4

type
  Peer = object
    fd: cint = -1

  Frame = object
    header: array[FrameHeaderSize, char]
    received: int
    data: string

  WindowManagerHost* = ref object
    endpoint: DisplaySocket
    peer: Peer
    incoming: Frame
    outgoing: string
    sent: int
    wasLocked: bool
    state: WindowManagerState
    issuedRevision, activityToken: uint64
    waiting: bool

  WindowManagerClient* = ref object
    peer: Peer

proc readSocket(
  fd: cint, data: pointer, size: csize_t, flags: cint
): int {.importc: "recv", header: "<sys/socket.h>".}

proc writeSocket(
  fd: cint, data: pointer, size: csize_t, flags: cint
): int {.importc: "send", header: "<sys/socket.h>".}

proc isDirectory(mode: Mode): cint {.importc: "S_ISDIR", header: "<sys/stat.h>".}
proc setMode(
  path: cstring, mode: Mode
): cint {.importc: "chmod", header: "<sys/stat.h>".}

proc `=destroy`(peer: Peer) =
  if peer.fd >= 0:
    discard posix.close(peer.fd)

proc `=wasMoved`(peer: var Peer) =
  peer.fd = -1

proc `=copy`(dest: var Peer, source: Peer) {.error.}
proc `=dup`(source: Peer): Peer {.error.}

proc prepare(peer: Peer, nonblocking: bool) {.lameRaises.} =
  let fd = peer.fd
  if fcntl(fd, F_SETFD, FD_CLOEXEC) < 0:
    failOs(osLastError())
  if nonblocking:
    let flags = fcntl(fd, F_GETFL)
    if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0:
      failOs(osLastError())
  when defined(macosx):
    var enabled = 1.cint
    if setsockopt(
      SocketHandle(fd), SOL_SOCKET, SO_NOSIGPIPE, addr enabled, SockLen(sizeof(enabled))
    ) < 0:
      failOs(osLastError())

proc validatePath(path: string) {.lameRaises.} =
  if not path.isAbsolute or '\0' in path or path.len >= default(Sockaddr_un).sun_path.len:
    failWire(
      "expected an absolute window manager socket path that fits in a Unix address"
    )
  var directory = path.parentDir()
  var info = default(Stat)
  if lstat(directory.cPath, info) < 0:
    failOs(osLastError(), directory)
  if isDirectory(info.st_mode) == 0 or info.st_uid != geteuid() or
      (info.st_mode and Mode(0o777)) != Mode(0o700):
    failWire("the window manager socket needs a user-owned directory with mode 0700")

proc openWindowManager*(path: string): WindowManagerHost {.lameRaises.} =
  ## Listens for one local manager in a user-owned private runtime directory.
  validatePath(path)
  let endpoint = openDisplaySocket(path)
  var nativePath = path
  if setMode(nativePath.cPath, Mode(0o600)) < 0:
    let error = osLastError()
    endpoint.close()
    failOs(error, path)
  WindowManagerHost(endpoint: endpoint)

proc dropPeer(host: WindowManagerHost) =
  host.peer = Peer()
  host.incoming = Frame()
  host.outgoing = ""
  host.sent = 0
  host.state = WindowManagerState()
  host.issuedRevision = 0
  host.waiting = false

proc close*(host: WindowManagerHost) =
  if host != nil:
    host.dropPeer()
    host.endpoint.close()

proc connectWindowManager*(path: string): WindowManagerClient {.lameRaises.} =
  ## Connects to the local manager endpoint and starts a fresh revision sequence.
  validatePath(path)
  var peer = Peer(fd: cint(posix.socket(AF_UNIX, SOCK_STREAM, 0)))
  if peer.fd < 0:
    failOs(osLastError())
  peer.prepare(nonblocking = false)
  var address = makeUnixAddr(path)
  if connect(
    SocketHandle(peer.fd), cast[ptr SockAddr](addr address), SockLen(sizeof(address))
  ) < 0:
    failOs(osLastError(), path)
  WindowManagerClient(peer: move(peer))

proc close*(client: WindowManagerClient) =
  if client != nil:
    client.peer = Peer()

proc transferred(count: int): int {.lameRaises.} =
  if count > 0:
    return count
  if count < 0:
    let error = osLastError()
    if cint(error) == EINTR or cint(error) == EAGAIN or cint(error) == EWOULDBLOCK:
      return 0
    failOs(error)
  failIo("window manager socket closed")

proc receive(peer: Peer, frame: var Frame, limit: int): bool {.lameRaises.} =
  if frame.received < FrameHeaderSize:
    let count = readSocket(
      peer.fd,
      addr frame.header[frame.received],
      csize_t(FrameHeaderSize - frame.received),
      0,
    )
    frame.received += transferred(count)
    if frame.received < FrameHeaderSize:
      return false
    var size = 0'u32
    for octet in frame.header:
      size = (size shl 8) or uint32(ord(octet))
    if size == 0 or size > uint32(limit):
      failWire("invalid window manager frame size")
    frame.data = newString(int(size))
  let offset = frame.received - FrameHeaderSize
  let length = frame.data.len
  when defined(nimony):
    let dest = beginStore(frame.data, length, offset)
    if dest == nil:
      failIo("unable to allocate a window manager frame")
    let count = readSocket(peer.fd, dest, csize_t(length - offset), 0)
    endStore(frame.data)
  else:
    let count =
      readSocket(peer.fd, addr frame.data[offset], csize_t(length - offset), 0)
  frame.received += transferred(count)
  frame.received == FrameHeaderSize + frame.data.len

proc framed(data: sink string): string =
  let size = uint32(data.len)
  result = newString(FrameHeaderSize)
  for i in 0 ..< FrameHeaderSize:
    result[i] = char((size shr ((FrameHeaderSize - 1 - i) * 8)) and 0xff)
  result.add(data)

proc transmit(peer: Peer, data: string, sent: var int): bool {.lameRaises.} =
  let start =
    when defined(nimony):
      data.readRawData(sent)
    else:
      unsafeAddr data[sent]
  let count = writeSocket(peer.fd, start, csize_t(data.len - sent), MSG_NOSIGNAL)
  sent += transferred(count)
  sent == data.len

proc refreshState(host: WindowManagerHost, display: DisplayServer) =
  let locked = display.sessionLocked()
  let workArea = display.windowWorkArea()
  let token = display.windowActivityToken()
  if host.state.revision != 0 and host.activityToken == token and
      host.state.locked == locked and host.state.workArea == workArea:
    return
  host.activityToken = token
  var windows = display.managedWindows()
  windows.sort(
    proc(a, b: ManagedWindow): int =
      cmp(a.id, b.id)
  )
  if host.state.revision == 0 or host.state.locked != locked or
      host.state.workArea != workArea or host.state.windows != windows:
    host.state = WindowManagerState(
      revision: host.state.revision + 1,
      locked: locked,
      workArea: workArea,
      windows: windows,
    )

proc queueState(host: WindowManagerHost) {.lameRaises.} =
  try:
    host.outgoing = framed(encodeManagerState(host.state))
    host.issuedRevision = host.state.revision
    host.waiting = false
  except CborException as error:
    failWire(error.msg)

proc respond(host: WindowManagerHost, display: DisplayServer) {.lameRaises.} =
  try:
    let command = decodeManagerCommand(move host.incoming.data)
    host.incoming = Frame()
    host.refreshState(display)
    case command.kind
    of requestPlacement:
      let status =
        if host.state.locked:
          placementLocked
        elif host.issuedRevision == 0 or command.revision != host.issuedRevision or
          command.revision != host.state.revision:
          placementStale
        elif display.placeWindow(command.id, command.bounds):
          placementAccepted
        else:
          placementUnavailable
      host.outgoing = framed(encodePlacementStatus(status))
    of requestState, waitForState:
      if command.kind == waitForState and command.revision == host.issuedRevision and
          command.revision == host.state.revision:
        host.waiting = true
      else:
        host.queueState()
  except CborException as error:
    failWire(error.msg)

proc service(host: WindowManagerHost, display: DisplayServer) {.lameRaises.} =
  if host.waiting:
    # While the sole request is pending, readability means the manager left
    # or sent another request before the response.
    var status = TPollfd(fd: host.peer.fd, events: POLLIN)
    let ready = poll(addr status, 1, 0)
    if ready < 0 and cint(osLastError()) != EINTR:
      failOs(osLastError())
    if ready > 0:
      host.dropPeer()
      return
    host.refreshState(display)
    if host.issuedRevision == host.state.revision:
      return
    host.queueState()
  elif host.outgoing.len == 0:
    if not host.peer.receive(host.incoming, MaxManagerRequest):
      return
    host.respond(display)
    if host.waiting:
      return
  if host.peer.transmit(host.outgoing, host.sent):
    host.outgoing = ""
    host.sent = 0

proc step*(host: WindowManagerHost, display: DisplayServer) =
  ## Pumps the manager after a display step. Peer I/O never blocks the display.
  if host == nil or host.endpoint.fd < 0:
    return
  let locked = display.sessionLocked()
  if locked != host.wasLocked:
    host.issuedRevision = 0
    if locked:
      # A slow reader must not receive the rest of an unlocked snapshot on lock.
      if host.outgoing.len != 0:
        host.dropPeer()
      host.state = WindowManagerState(revision: host.state.revision + 1, locked: true)
  host.wasLocked = locked
  try:
    if host.peer.fd < 0:
      let fd = cint(posix.accept(SocketHandle(host.endpoint.fd), nil, nil))
      if fd < 0:
        return
      host.peer = Peer(fd: fd)
      host.peer.prepare(nonblocking = true)
    host.service(display)
  except LameError:
    host.dropPeer()

proc exchange(
    client: WindowManagerClient, request: sink string
): string {.lameRaises.} =
  if client.peer.fd < 0:
    failIo("window manager connection is closed")
  let data = framed(request)
  var sent = 0
  while not client.peer.transmit(data, sent):
    discard
  var frame = Frame()
  while not client.peer.receive(frame, MaxManagerResponse):
    discard
  move frame.data

proc snapshot*(client: WindowManagerClient): WindowManagerState {.lameRaises.} =
  ## Requests and waits for the current revision, work area, and mapped windows.
  try:
    decodeManagerState(client.exchange(encodeStateRequest()))
  except CborException as error:
    failWire(error.msg)

proc waitForChange*(
    client: WindowManagerClient, revision: uint64
): WindowManagerState {.lameRaises.} =
  ## Waits for a different snapshot. Pass zero to get the first snapshot.
  try:
    decodeManagerState(client.exchange(encodeWaitRequest(revision)))
  except CborException as error:
    failWire(error.msg)

proc place*(
    client: WindowManagerClient, revision, id: uint64, bounds: Rect
): PlacementStatus {.lameRaises.} =
  ## Requests placement based on a snapshot from this connection and waits for its status.
  try:
    decodePlacementStatus(client.exchange(encodePlacementRequest(revision, id, bounds)))
  except CborException as error:
    failWire(error.msg)
