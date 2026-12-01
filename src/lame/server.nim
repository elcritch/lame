## A single-threaded Wayland display. Call `step` from the host's event loop.

when defined(nimony):
  {.feature: "lenientnils".}

import std/[monotimes, oserrors, times]
when defined(nimony):
  import ./private/posixcompat as systemPosix
else:
  import std/posix as systemPosix
when not defined(nimony):
  import ./private/errors
include ./private/errorpragmas
import ./private/oscompat
import ./private/[client, displaysocket]
import ./transport

export SurfaceCommit, CommitHandler

type DisplayServer* = ref object
  endpoint: DisplaySocket
  clients: seq[Client]
  nextClient: uint64
  width, height: int32
  onCommit: CommitHandler
  stepping: bool
  retryAcceptAt: MonoTime

proc newDisplayServer*(
    socketPath: string,
    width: Positive = 640,
    height: Positive = 480,
    onCommit: CommitHandler = nil,
): DisplayServer {.lameRaises.} =
  ## Listens at an absolute socket path in an existing private runtime directory.
  ## `onCommit` runs inside `step` and observes copied attachments, including
  ## those on roleless surfaces. The callback may retain the frame.
  if int64(width) > high(int32) or int64(height) > high(int32):
    failWire("output dimensions exceed the Wayland integer range")
  DisplayServer(
    endpoint: openDisplaySocket(socketPath),
    width: int32(width),
    height: int32(height),
    onCommit: onCommit,
  )

proc clientCount*(server: DisplayServer): int =
  ## The number of connected clients.
  server.clients.len

proc close*(server: DisplayServer) =
  ## Disconnects clients and removes the listening socket. Safe to call again.
  if server == nil:
    return
  server.endpoint.close()
  for i in 0 ..< server.clients.len:
    server.clients[i].transport.close()
  server.clients.setLen(0)
  server.onCommit = nil

proc acceptClients(server: DisplayServer) {.lameRaises.} =
  for i in 0 ..< 16:
    let fd = cint(systemPosix.accept(SocketHandle(server.endpoint.fd), nil, nil))
    if fd < 0:
      if lastErrno() == EINTR or lastErrno() == ECONNABORTED:
        continue
      if lastErrno() == EAGAIN or lastErrno() == EWOULDBLOCK:
        break
      if lastErrno() == EMFILE or lastErrno() == ENFILE:
        # A readable listener would wake poll continuously until an FD frees up.
        server.retryAcceptAt = getMonoTime() + initDuration(milliseconds = 100)
        break
      failOs(osLastError())
    if server.clients.len >= 64:
      discard systemPosix.close(fd)
    else:
      var peer: Transport = nil
      try:
        peer = newTransport(fd)
      except LameError:
        # A peer can disconnect between accept and socket setup.
        continue
      inc server.nextClient
      server.clients.add newClient(server.nextClient, peer)

proc step*(server: DisplayServer, timeoutMs: int32 = -1) {.lameRaises.} =
  ## Waits up to `timeoutMs` milliseconds and services ready clients once.
  ## Zero polls immediately. The default waits for activity.
  if server.endpoint.fd < 0:
    failWire("display is closed")
  if timeoutMs < -1:
    failWire("invalid poll timeout")
  if server.stepping:
    failWire("a display step is already running")
  server.stepping = true
  defer:
    server.stepping = false
  var polls = newSeq[TPollfd](1 + server.clients.len)
  polls[0] = TPollfd(fd: server.endpoint.fd, events: POLLIN)
  var timeout = timeoutMs
  let retryIn = server.retryAcceptAt - getMonoTime()
  if retryIn.inNanoseconds > 0:
    polls[0].fd = -1
    let retryMs = int32(retryIn.inMilliseconds + 1)
    if timeout < 0 or retryMs < timeout:
      timeout = retryMs
  for i in 0 ..< server.clients.len:
    let c = server.clients[i]
    var events = if c.closing: 0.cshort else: POLLIN
    if c.transport.wantsWrite:
      events = events or POLLOUT
    if c.bufferedWork and not c.closing:
      timeout = 0
    polls[i + 1] = TPollfd(fd: c.transport.socketFd, events: events)
  if systemPosix.poll(addr polls[0], Tnfds(polls.len), timeout) < 0:
    if lastErrno() == EINTR:
      return
    failOs(osLastError())
  # Remove in reverse so the poll entries keep their original client indices.
  # Keep the callback alive if it closes the display during dispatch.
  when defined(nimony):
    let onCommit = server.onCommit
  else:
    let onCommit = `=dup`(server.onCommit)
  for i in countdown(server.clients.high, 0):
    let c = server.clients[i]
    let events = polls[i + 1].revents
    if events == 0 and not c.bufferedWork:
      continue
    let readable = (events and (POLLIN or POLLHUP)) != 0
    let keep =
      (events and (POLLERR or POLLNVAL)) == 0 and
      c.service(readable, server.width, server.height, onCommit)
    if server.endpoint.fd < 0:
      return # The commit handler closed the display.
    if not keep:
      c.transport.close()
      server.clients.del(i)
  if (polls[0].revents and POLLIN) != 0:
    server.acceptClients()
