when defined(nimony):
  include ./fixtures/nimonytest
  import ./fixtures/nimonyposix as posix
else:
  import std/unittest
  import std/posix
  import lame/private/errors

import std/[options]

import lame/transport

when defined(nimony):
  include ../src/lame/private/errorpragmas
else:
  {.pragma: lameRaises.}

proc peers(): tuple[sender, receiver: Transport] {.lameRaises.} =
  var sockets = [0.cint, 0.cint]
  assert socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0
  (newTransport(sockets[0]), newTransport(sockets[1]))

proc wireFrame(id: uint32, size = 8): seq[byte] =
  let words = [id, uint32(size) shl 16]
  result = newSeq[byte](size)
  copyMem(addr result[0], addr words[0], sizeof(words))
  for i in 8 ..< size:
    result[i] = byte((i + int(id)) mod 251)

proc newPipe(): array[2, cint] =
  result = [0.cint, 0.cint]
  assert posix.pipe(result) == 0
  assert fcntl(result[0], F_SETFL, fcntl(result[0], F_GETFL) or O_NONBLOCK) == 0

proc readByte(fd: cint): int =
  var value = 0'u8
  let count = posix.read(fd, addr value, 1)
  if count == 0:
    -1 # EOF
  elif count == 1:
    int(value)
  else:
    -2 # would block, so another writer still owns a descriptor

proc sendByte(fd: cint, value: byte) =
  assert posix.write(fd, addr value, 1) == 1

suite "nonblocking Wayland transport":
  test "packet reads retain descriptors sent ahead of the next packet":
    let (sender, receiver) = peers()
    defer:
      sender.close()
      receiver.close()
    let first = newPipe()
    let second = newPipe()
    defer:
      discard posix.close(first[0])
      discard posix.close(second[0])
    let a = wireFrame(7)
    let b = wireFrame(8)
    sender.enqueue(a & b, [first[1], second[1]])
    check posix.close(first[1]) == 0
    check posix.close(second[1]) == 0
    sender.flush()
    var got = newSeq[byte](8)
    for (bytes, readEnd) in [(a, first[0]), (b, second[0])]:
      require receiver.receivePacketBytes(addr got[0], got.len) == got.len
      check got == bytes
      let packet = receiver.receiveDescriptors(1)
      sendByte(packet.fds[0], 38)
      packet.closeFds()
      check readByte(readEnd) == 38
      check readByte(readEnd) == -1
    expect WireError:
      discard receiver.receiveDescriptors(1)

  test "a burst of small events fits in one bounded flush":
    let (sender, receiver) = peers()
    defer:
      sender.close()
      receiver.close()
    for id in 1'u32 .. 256'u32:
      sender.enqueue(wireFrame(id, 20))
    sender.flush()
    require not sender.wantsWrite
    require receiver.readAvailable()
    for id in 1'u32 .. 256'u32:
      check receiver.popMessage(0).get.bytes == wireFrame(id, 20)
    check receiver.peekHeader().isNone

  test "consumes the socket on both success and constructor failure":
    let (sender, receiver) = peers()
    defer:
      receiver.close()
    let socket = sender.socketFd
    check (fcntl(socket, F_GETFD) and FD_CLOEXEC) != 0
    check (fcntl(socket, F_GETFL) and O_NONBLOCK) != 0
    sender.close()
    sender.close()
    check sender.socketFd == -1
    check fcntl(socket, F_GETFD) == -1
    let fds = newPipe()
    defer:
      discard posix.close(fds[0])
    expect LameOsError:
      discard newTransport(fds[1])
    check readByte(fds[0]) == -1

  test "assembles split frames and dispatches a coalesced successor":
    let (sender, receiver) = peers()
    defer:
      sender.close()
      receiver.close()
    let a = wireFrame(7, 16)
    let b = wireFrame(2)
    sender.enqueue(a.toOpenArray(0, 3))
    sender.flush()
    check receiver.readAvailable()
    check receiver.peekHeader.isNone
    sender.enqueue(a.toOpenArray(4, 11))
    sender.flush()
    check receiver.readAvailable()
    check receiver.peekHeader.get.objectId == 7
    check receiver.popMessage(0).isNone
    sender.enqueue(a[12 .. ^1] & b)
    sender.flush()
    check shutdown(SocketHandle(sender.socketFd), SHUT_WR) == 0
    check not receiver.readAvailable()
    check receiver.popMessage(0).get.bytes == a
    check receiver.popMessage(0).get.bytes == b
    check receiver.peekHeader.isNone

  test "waits for late descriptors and carries early ones to the next message":
    let (sender, receiver) = peers()
    defer:
      sender.close()
      receiver.close()
    let a = wireFrame(3)
    let b = wireFrame(4)
    sender.enqueue(a)
    sender.flush()
    check receiver.readAvailable()
    check receiver.popMessage(1).isNone
    let first = newPipe()
    let second = newPipe()
    defer:
      discard posix.close(first[0])
      discard posix.close(second[0])
    sender.enqueue(b.toOpenArray(0, 0), [first[1], second[1]])
    check posix.close(first[1]) == 0
    check posix.close(second[1]) == 0
    sender.flush()
    check receiver.readAvailable()
    let msg = receiver.popMessage(1).get
    check msg.bytes == a
    check (fcntl(msg.fds[0], F_GETFD) and FD_CLOEXEC) != 0
    let fd = msg.takeFd(0)
    defer:
      discard posix.close(fd)
    msg.closeFds()
    sendByte(fd, 42)
    check readByte(first[0]) == 42
    check receiver.peekHeader.isNone
    sender.enqueue(b.toOpenArray(1, b.high))
    sender.flush()
    check receiver.readAvailable()
    let next = receiver.popMessage(1).get
    check next.bytes == b
    sendByte(next.fds[0], 73)
    check readByte(second[0]) == 73
    let alias = next
    next.closeFds()
    alias.closeFds()
    check readByte(second[0]) == -1

  test "a short send transfers descriptors once and resumes at the remaining byte":
    let (sender, receiver) = peers()
    defer:
      sender.close()
      receiver.close()
    var limit = 4096.cint
    require setsockopt(
      SocketHandle(sender.socketFd),
      SOL_SOCKET,
      SO_SNDBUF,
      addr limit,
      SockLen(sizeof(limit)),
    ) == 0
    let pipe = newPipe()
    defer:
      discard posix.close(pipe[0])
    let a = wireFrame(5, 65532)
    let b = wireFrame(6, 65532)
    sender.enqueue(a & b, [pipe[1]])
    check posix.close(pipe[1]) == 0
    sender.flush()
    require sender.wantsWrite
    sender.flush() # the reader has not made any space yet
    var count = 0
    for i in 0 ..< 512:
      check receiver.readAvailable()
      if count == 0:
        let msg = receiver.popMessage(1)
        if msg.isSome:
          check msg.get.bytes == a
          sendByte(msg.get.fds[0], 19)
          msg.get.closeFds()
          count = 1
      if count == 1:
        let msg = receiver.popMessage(0)
        if msg.isSome:
          check msg.get.bytes == b
          count = 2
      if count == 2:
        break
      sender.flush()
    check count == 2
    check not sender.wantsWrite
    check shutdown(SocketHandle(sender.socketFd), SHUT_WR) == 0
    check not receiver.readAvailable()
    check receiver.peekHeader.isNone # an extra SCM_RIGHTS at EOF would fail
    check readByte(pipe[0]) == 19
    check readByte(pipe[0]) == -1

  test "drops pending descriptors on rollback, close and message destruction":
    let frame = wireFrame(8)
    for stage in 0 .. 3:
      let (sender, receiver) = peers()
      defer:
        sender.close()
        receiver.close()
      let pipe = newPipe()
      defer:
        discard posix.close(pipe[0])
      if stage == 0:
        expect LameOsError:
          sender.enqueue(frame, [pipe[1], -1.cint])
        check not sender.wantsWrite
        check posix.close(pipe[1]) == 0
      else:
        sender.enqueue(frame, [pipe[1]])
        check posix.close(pipe[1]) == 0
        if stage == 1:
          sender.close()
        else:
          sender.flush()
          check receiver.readAvailable()
          if stage == 2:
            receiver.close()
          else:
            block:
              let msg = receiver.popMessage(1).get
              check msg.fds.len == 1
      check readByte(pipe[0]) == -1

  test "bounds queues and reports incomplete frames and missing descriptors at EOF":
    let (sender, receiver) = peers()
    defer:
      sender.close()
      receiver.close()
    expect WireError:
      sender.enqueue(newSeq[byte](1024 * 1024 + 1))
    expect WireError:
      sender.enqueue([], [0.cint])
    check not sender.wantsWrite
    sender.enqueue(wireFrame(7))
    sender.flush()
    sender.close()
    check not receiver.readAvailable()
    expect WireError:
      discard receiver.popMessage(1)
    for size in [3, 10]:
      let (writer, reader) = peers()
      defer:
        reader.close()
      let frame = wireFrame(6, 12)
      writer.enqueue(frame[0 ..< size])
      writer.flush()
      writer.close()
      check not reader.readAvailable()
      expect WireError:
        discard reader.popMessage(0)

  test "an input overflow closes both queued and newly received descriptors":
    let (sender, receiver) = peers()
    defer:
      sender.close()
      receiver.close()
    let first = newPipe()
    let second = newPipe()
    defer:
      discard posix.close(first[0])
      discard posix.close(second[0])
    sender.enqueue(newSeq[byte](1024 * 1024), [first[1]])
    check posix.close(first[1]) == 0
    for i in 0 ..< 512:
      sender.flush()
      check receiver.readAvailable()
      if not sender.wantsWrite:
        break
    require not sender.wantsWrite
    sender.enqueue([0'u8], [second[1]])
    check posix.close(second[1]) == 0
    sender.flush()
    expect WireError:
      discard receiver.readAvailable()
    check receiver.socketFd == -1
    check readByte(first[0]) == -1
    check readByte(second[0]) == -1

  test "a full socket leaves the event loop available to another connection":
    let (stalled, slowReader) = peers()
    let (healthy, fastReader) = peers()
    defer:
      stalled.close()
      slowReader.close()
      healthy.close()
      fastReader.close()
    stalled.enqueue(newSeq[byte](1024 * 1024))
    stalled.flush()
    check stalled.wantsWrite
    healthy.enqueue(wireFrame(9))
    healthy.flush()
    check fastReader.readAvailable()
    check fastReader.popMessage(0).get.bytes == wireFrame(9)
    slowReader.close()
    expect LameOsError:
      stalled.flush()
    check stalled.socketFd == -1
