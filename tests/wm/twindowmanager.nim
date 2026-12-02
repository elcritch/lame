when defined(nimony):
  include ../fixtures/nimonytest
  include ../fixtures/nimonyfiles
  import ../fixtures/nimonyposix as posix
else:
  import std/[nativesockets, posix, tempfiles, unittest]
  {.pragma: untypedTemplate.}

import std/os
import lame/[server, transport, windowmanager, wire]
import lame/private/windowmanagerwire
import ../fixtures/localclient
include ../../src/lame/private/errorpragmas

proc connectManager(path: string): cint =
  let fd = posix.socket(AF_UNIX, SOCK_STREAM, 0)
  check cint(fd) >= 0
  var address = makeUnixAddr(path)
  check connect(fd, cast[ptr SockAddr](addr address), SockLen(sizeof(address))) == 0
  cint(fd)

proc sendBytes(fd: cint, data: string) =
  let start =
    when defined(nimony):
      data.readRawData()
    else:
      unsafeAddr data[0]
  check posix.write(fd, start, data.len) == data.len

proc readReply(fd: cint): string =
  result = ""
  var received = 0
  var expected = 4
  var buffer = default(array[1024, char])
  while received < expected:
    var status = TPollfd(fd: fd, events: POLLIN)
    check poll(addr status, 1, 1000) == 1
    let count = posix.read(fd, addr buffer[received], expected - received)
    check count > 0
    received += count
    if received == 4:
      var length = 0
      for i in 0 ..< 4:
        length = length * 256 + ord(buffer[i])
      expected = length + 4
      check expected > 4 and expected <= buffer.len
  for i in 4 ..< expected:
    result.add(buffer[i])

proc closedByHost(fd: cint): bool =
  var status = TPollfd(fd: fd, events: POLLIN)
  if poll(addr status, 1, 1000) != 1:
    return false
  var octet = '\0'
  posix.read(fd, addr octet, 1) == 0

proc exchange(
    manager: WindowManagerHost, display: DisplayServer, fd: cint, request: string
): string =
  fd.sendBytes("\0\0\0" & char(request.len) & request)
  manager.step(display)
  fd.readReply()

proc connectLocker(display: DisplayServer): Transport {.lameRaises.} =
  var pair = default(array[2, cint])
  check socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
  display.attachSessionLocker(pair[0])
  let locker = newTransport(pair[1])
  let globals = locker.discover(display)
  let interfaceName = "ext_session_lock_manager_v1"
  locker.bindGlobal(globals.globalId(interfaceName), interfaceName, 3)
  locker

proc mapWindow(peer: Transport, display: DisplayServer) {.lameRaises.} =
  let globals = peer.discover(display)
  for (name, id) in [
    ("wl_compositor", 3'u32),
    ("xdg_wm_base", 4'u32),
    ("wp_single_pixel_buffer_manager_v1", 5'u32),
  ]:
    peer.bindGlobal(globals.globalId(name), name, id)
  peer.request(3, 0, [6'u32])
  peer.request(4, 2, [7'u32, 6])
  peer.request(7, 1, [8'u32])
  var title = initWireMessage(8, 2)
  title.addString("Private terminal")
  title.finishMessage()
  peer.enqueue(title.bytes)
  peer.request(6, 6)
  peer.exchange(display)
  discard peer.event(8, 0)
  let configure = peer.event(7, 0)
  var position = HeaderSize
  peer.request(7, 4, [configure.readUint(position)])
  peer.request(5, 1, [9'u32, high(uint32), 0, 0, high(uint32)])
  peer.bindGlobal(globals.globalId("wp_viewporter"), "wp_viewporter", 10)
  peer.request(10, 1, [11'u32, 6])
  peer.request(6, 1, [9'u32, 0, 0])
  peer.request(6, 6)
  peer.exchange(display)
  discard peer.event(9, 0)

template withManager(body: untyped) {.untypedTemplate.} =
  block:
    let directory = createTempDir("lame-wm-", "")
    defer:
      removeDir(directory)
    let display {.inject.} = newDisplayServer(
      directory / "display", 12, 8, experimentalXdgShell = true, enableInput = true
    )
    defer:
      display.close()
    let managerPath {.inject.} = directory / "wm"
    let manager {.inject.} = openWindowManager(managerPath)
    defer:
      manager.close()
    let peer {.inject.} = connectClient(directory / "display")
    defer:
      peer.close()
    peer.mapWindow(display)
    try:
      body
    except CborException as error:
      quit error.msg, 1

suite "Private window manager":
  test "CBOR commands require the version, shape, and full frame":
    try:
      check encodeStateRequest() == "\x82\x01\x00"
      let rect = Rect(x: -1, y: 1, width: 3, height: 2)
      let encoded = encodePlacementRequest(1, 2, rect)
      check encoded == "\x85\x01\x01\x01\x02\x84\x20\x01\x03\x02"
      check decodeManagerCommand(encoded) ==
        ManagerCommand(placement: true, revision: 1, id: 2, bounds: rect)
      check encodePlacementStatus(placementLocked) == "\x83\x01\x01\x03"
    except CborException as error:
      quit error.msg, 1
    for malformed in [
      "\x82\x02\x00", "\x82\x01\x00\x00", "\x85\x01\x01", "\x82\x01\x03",
      "\x9f\x01\x00\xff",
    ]:
      expect CborException:
        discard decodeManagerCommand(malformed)

  test "oversized and invalid frames disconnect only the manager and clear partial input":
    withManager:
      let oversize = connectManager(managerPath)
      oversize.sendBytes("\0\0\0\x81")
      manager.step(display)
      check oversize.closedByHost()
      discard posix.close(oversize)
      let invalid = connectManager(managerPath)
      invalid.sendBytes("\0\0\0\x03\x82\x02\x00")
      manager.step(display)
      check invalid.closedByHost()
      discard posix.close(invalid)
      let partial = connectManager(managerPath)
      partial.sendBytes("\0\0\0\x03\x82")
      manager.step(display)
      discard posix.close(partial)
      manager.step(display)
      let replacement = connectManager(managerPath)
      defer:
        discard posix.close(replacement)
      replacement.sendBytes("\0\0")
      manager.step(display)
      replacement.sendBytes("\0\x03\x82\x01\x00")
      manager.step(display)
      let snapshot = decodeManagerState(replacement.readReply())
      check snapshot.windows.len == 1
      check snapshot.windows[0].title == "Private terminal"
      check display.clientCount == 1

  test "placement uses the current inventory and waits for an acknowledged commit":
    withManager:
      let fd = connectManager(managerPath)
      defer:
        discard posix.close(fd)
      let bounds = Rect(x: 2, y: 1, width: 3, height: 2)
      let id = display.managedWindows()[0].id
      let guessed = manager.exchange(display, fd, encodePlacementRequest(1, id, bounds))
      check decodePlacementStatus(guessed) == placementStale
      let initial =
        decodeManagerState(manager.exchange(display, fd, encodeStateRequest()))
      check initial.workArea == Rect(width: 12, height: 8)
      check initial.windows.len == 1 and initial.windows[0].id == id
      let missing = manager.exchange(
        display, fd, encodePlacementRequest(initial.revision, id + 1, bounds)
      )
      check decodePlacementStatus(missing) == placementUnavailable
      let accepted = manager.exchange(
        display, fd, encodePlacementRequest(initial.revision, id, bounds)
      )
      check decodePlacementStatus(accepted) == placementAccepted
      peer.exchange(display)
      let size = peer.event(8, 0)
      var position = HeaderSize
      check size.readUint(position) == 3
      check size.readUint(position) == 2
      let configure = peer.event(7, 0)
      position = HeaderSize
      check display.managedWindows()[0].bounds == initial.windows[0].bounds
      peer.request(7, 4, [configure.readUint(position)])
      peer.request(11, 2, [3'u32, 2])
      peer.request(6, 6)
      peer.exchange(display)
      check display.managedWindows()[0].bounds == bounds
      let stale = manager.exchange(
        display, fd, encodePlacementRequest(initial.revision, id, bounds)
      )
      check decodePlacementStatus(stale) == placementStale

  test "lock hides state and invalidates revisions even without manager requests":
    withManager:
      let fd = connectManager(managerPath)
      defer:
        discard posix.close(fd)
      let before =
        decodeManagerState(manager.exchange(display, fd, encodeStateRequest()))
      let id = before.windows[0].id
      let bounds = Rect(width: 2, height: 2)
      let locker = display.connectLocker()
      defer:
        locker.close()
      locker.request(3, 1, [4'u32])
      locker.exchange(display)
      manager.step(display)
      check display.sessionLocked()
      display.confirmSessionLock(display.sessionLockFrame())
      locker.exchange(display)
      discard locker.event(4, 0)
      locker.request(4, 2)
      locker.exchange(display)
      manager.step(display)
      check not display.sessionLocked()
      let stale = manager.exchange(
        display, fd, encodePlacementRequest(before.revision, id, bounds)
      )
      check decodePlacementStatus(stale) == placementStale
      let after =
        decodeManagerState(manager.exchange(display, fd, encodeStateRequest()))
      check before.windows == after.windows and before.revision != after.revision
      locker.request(3, 1, [5'u32])
      locker.exchange(display)
      let locked = manager.exchange(
        display, fd, encodePlacementRequest(after.revision, id, bounds)
      )
      check decodePlacementStatus(locked) == placementLocked
      let hidden =
        decodeManagerState(manager.exchange(display, fd, encodeStateRequest()))
      check hidden.locked and hidden.windows.len == 0 and hidden.workArea == Rect()
