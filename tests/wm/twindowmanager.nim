when defined(nimony):
  include ../fixtures/nimonytest
  include ../fixtures/nimonyfiles
  import ../fixtures/nimonyposix as posix
else:
  import std/[posix, tempfiles, unittest]
  from lame/private/errors import WireError
  {.pragma: untypedTemplate.}

import std/[options, os]
import lame/[server, transport, windowindex, windowmanager, wire]
import lame/private/[unixsocket, windowmanagerwire]
import ../fixtures/localclient
include ../../src/lame/private/errorpragmas

when defined(bsd) or defined(macosx):
  from std/strutils import repeat

proc connectManager(path: string): cint {.lameRaises.} =
  var address = makeUnixAddress(path)
  let fd = posix.socket(AF_UNIX, SOCK_STREAM, 0)
  check cint(fd) >= 0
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

proc sendRequest(fd: cint, data: string) =
  fd.sendBytes("\0\0\0" & char(data.len) & data)

proc expectsNoReply(fd: cint): bool =
  var status = TPollfd(fd: fd, events: POLLIN)
  poll(addr status, 1, 0) == 0

proc exchange(
    manager: WindowManagerHost, display: DisplayServer, fd: cint, request: string
): string =
  fd.sendRequest(request)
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

proc mapPanel(
    peer: Transport, display: DisplayServer, output: OutputId
) {.lameRaises.} =
  let globals = peer.discover(display)
  for (name, id) in [
    ("wl_compositor", 3'u32),
    ("zwlr_layer_shell_v1", 4'u32),
    ("wp_single_pixel_buffer_manager_v1", 5'u32),
  ]:
    peer.bindGlobal(globals.globalId(name), name, id)
  peer.bindGlobal(output, "wl_output", 6)
  peer.request(3, 0, [7'u32])
  var role = initWireMessage(4, 0)
  for word in [8'u32, 7, 6, 2]:
    role.addUint(word)
  role.addString("test-panel")
  role.finishMessage()
  peer.enqueue(role.bytes)
  peer.request(8, 0, [1'u32, 1])
  peer.request(8, 1, [1'u32]) # top anchor
  peer.request(8, 2, [1'u32]) # exclusive zone
  peer.request(7, 6)
  peer.exchange(display)
  discard peer.event(6, 0)
  discard peer.event(6, 1)
  let configure = peer.event(8, 0)
  var position = HeaderSize
  peer.request(8, 6, [configure.readUint(position)])
  peer.request(5, 1, [9'u32, high(uint32), 0, 0, high(uint32)])
  peer.request(7, 1, [9'u32, 0, 0])
  peer.request(7, 6)
  peer.exchange(display)
  discard peer.event(9, 0)

template withManager(body: untyped) {.untypedTemplate.} =
  block:
    let directory = createTempDir("lame-wm-", "")
    defer:
      removeDir(directory)
    setFilePermissions(directory, {fpUserRead, fpUserWrite, fpUserExec})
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
  when defined(bsd) or defined(macosx):
    test "Unix socket paths reserve one byte for the BSD layout terminator":
      let directory = createTempDir("lame-wm-", "")
      defer:
        removeDir(directory)
      setFilePermissions(directory, {fpUserRead, fpUserWrite, fpUserExec})
      let prefix = directory & "/"
      let path = prefix & repeat('x', 103 - prefix.len)
      let manager = openWindowManager(path)
      defer:
        manager.close()
      let client = connectWindowManager(path)
      client.close()
      let tooLong = path & "x"
      expect WireError:
        discard openWindowManager(tooLong)
      expect WireError:
        discard connectWindowManager(tooLong)
      check not fileExists(tooLong & ".lock")

  test "CBOR commands require the version, shape, and full frame":
    try:
      check encodeStateRequest() == "\x82\x01\x00"
      check encodeWaitRequest(10) == "\x83\x01\x02\x0a"
      check decodeManagerCommand(encodeWaitRequest(10)) ==
        ManagerCommand(kind: waitForState, revision: 10)
      check encodeOutputStateRequest() == "\x82\x01\x03"
      check decodeManagerCommand(encodeOutputStateRequest()) ==
        ManagerCommand(kind: requestOutputState)
      check encodeOutputWaitRequest(10) == "\x83\x01\x04\x0a"
      check decodeManagerCommand(encodeOutputWaitRequest(10)) ==
        ManagerCommand(kind: waitForOutputState, revision: 10)
      let rect = Rect(x: -1, y: 1, width: 3, height: 2)
      let encoded = encodePlacementRequest(1, 2, rect)
      check encoded == "\x85\x01\x01\x01\x02\x84\x20\x01\x03\x02"
      check decodeManagerCommand(encoded) ==
        ManagerCommand(kind: requestPlacement, revision: 1, id: 2, bounds: rect)
      check encodePlacementStatus(placementLocked) == "\x83\x01\x01\x03"
    except CborException as error:
      quit error.msg, 1
    for malformed in [
      "\x82\x02\x00", "\x82\x01\x00\x00", "\x83\x01\x03\x00", "\x9f\x01\x00\xff",
      "\x82\x01\x02", "\x83\x01\x02\x20", "\x82\x01\x04", "\x83\x01\x04\x20",
    ]:
      expect CborException:
        discard decodeManagerCommand(malformed)
    when defined(nimony):
      expect CborException:
        discard decodeManagerCommand("\x85\x01\x01")
    else:
      expect IOError:
        discard decodeManagerCommand("\x85\x01\x01")

  test "output-aware state validates its wire shape and preserves logical coordinates":
    let bounds = Rect(x: -2, y: 1, width: 6, height: 5)
    let area = Rect(x: -2, y: 2, width: 6, height: 4)
    let state = WindowManagerState(
      revision: 8,
      workArea: area,
      outputs: @[ManagedOutput(id: 4, bounds: bounds, workArea: area)],
    )
    let encoded =
      "\x86\x01\x03\x08\xf4\x81\x83\x04\x84\x21\x01\x06\x05\x84\x21\x02\x06\x04\x80"
    try:
      check encodeManagerState(state, includeOutputs = true) == encoded
      check decodeManagerState(encoded, includeOutputs = true) == state
    except CborException as error:
      quit error.msg, 1
    expect CborException:
      discard decodeManagerState(encoded)
    for malformed in [
      encoded & "\x00", "\x86\x01\x03\x08\xf4\x9a\xff\xff\xff\xff",
      "\x86\x01\x03\x08\xf4\x81\x82\x04\x80\x80",
      "\x86\x01\x03\x08\xf4\x81\x83\x20\x80\x80",
      "\x86\x01\x03\x08\xf4\x81\x83\x04\x83\x01\x01\x01\x80\x80",
      "\x86\x01\x03\x08\xf4\x81\x83\x04\x84\x21\x01\x06\x05\x84\x21\x02\x06\x05\x80",
    ]:
      expect CborException:
        discard decodeManagerState(malformed, includeOutputs = true)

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

  test "a watch coalesces changes and ignores unrelated display activity":
    withManager:
      let fd = connectManager(managerPath)
      defer:
        discard posix.close(fd)
      let initial =
        decodeManagerState(manager.exchange(display, fd, encodeWaitRequest(0)))
      fd.sendRequest(encodeWaitRequest(initial.revision))
      manager.step(display)
      check fd.expectsNoReply()
      peer.request(6, 6)
      peer.exchange(display)
      manager.step(display)
      check fd.expectsNoReply()
      for value in ["intermediate", "latest"]:
        var title = initWireMessage(8, 2)
        title.addString(value)
        title.finishMessage()
        peer.enqueue(title.bytes)
      peer.exchange(display)
      manager.step(display)
      let renamed = decodeManagerState(fd.readReply())
      check renamed.revision > initial.revision and renamed.windows[0].title == "latest"
      display.setOutputMode(16, 10, 60_000)
      let resized = decodeManagerState(
        manager.exchange(display, fd, encodeWaitRequest(renamed.revision))
      )
      check resized.workArea == Rect(width: 16, height: 10)
      let stale = decodeManagerState(
        manager.exchange(display, fd, encodeWaitRequest(initial.revision))
      )
      check stale == resized
      fd.sendRequest(encodeWaitRequest(resized.revision))
      manager.step(display)
      check fd.expectsNoReply()
      peer.request(6, 1, [0'u32, 0, 0])
      peer.request(6, 6)
      peer.exchange(display)
      manager.step(display)
      check decodeManagerState(fd.readReply()).windows.len == 0

  test "a pending watch wakes on lock and unlock and releases a disconnected manager":
    withManager:
      let fd = connectManager(managerPath)
      let initial =
        decodeManagerState(manager.exchange(display, fd, encodeStateRequest()))
      fd.sendRequest(encodeWaitRequest(initial.revision))
      manager.step(display)
      let locker = display.connectLocker()
      defer:
        locker.close()
      locker.request(3, 1, [4'u32])
      locker.exchange(display)
      manager.step(display)
      let hidden = decodeManagerState(fd.readReply())
      check hidden.locked and hidden.windows.len == 0 and hidden.workArea == Rect()
      fd.sendRequest(encodeWaitRequest(hidden.revision))
      manager.step(display)
      display.confirmSessionLock(display.sessionLockFrame())
      locker.exchange(display)
      discard locker.event(4, 0)
      manager.step(display)
      check fd.expectsNoReply()
      locker.request(4, 2)
      locker.exchange(display)
      manager.step(display)
      let restored = decodeManagerState(fd.readReply())
      check restored.revision > hidden.revision and restored.windows == initial.windows
      fd.sendRequest(encodeWaitRequest(restored.revision))
      manager.step(display)
      discard posix.close(fd)
      manager.step(display)
      let replacement = connectManager(managerPath)
      defer:
        discard posix.close(replacement)
      let fresh =
        decodeManagerState(manager.exchange(display, replacement, encodeWaitRequest(1)))
      check fresh.windows == initial.windows

  test "output watches detect secondary layout and reservation changes":
    withManager:
      let primary = display.outputIds()[0]
      let secondary = display.addOutput(12, 8, x = -6, y = 2, scale = 240)
      let fd = connectManager(managerPath)
      defer:
        discard posix.close(fd)
      let initial = decodeManagerState(
        manager.exchange(display, fd, encodeOutputStateRequest()), includeOutputs = true
      )
      check initial.outputs.len == 2
      check initial.outputs[0].id == primary and initial.outputs[1].id == secondary
      check initial.outputs[1].bounds == Rect(x: -6, y: 2, width: 6, height: 4)
      check initial.outputs[1].workArea == initial.outputs[1].bounds
      let id = initial.windows[0].id
      display.configureOutput(secondary, 12, 8, x = -6, y = -2, scale = 240)
      let placement = manager.exchange(
        display,
        fd,
        encodePlacementRequest(initial.revision, id, initial.windows[0].bounds),
      )
      check decodePlacementStatus(placement) == placementStale
      let moved = decodeManagerState(
        manager.exchange(display, fd, encodeOutputWaitRequest(initial.revision)),
        includeOutputs = true,
      )
      check moved.revision > initial.revision and moved.windows == initial.windows
      check moved.outputs[1].bounds == Rect(x: -6, y: -2, width: 6, height: 4)
      fd.sendRequest(encodeOutputWaitRequest(moved.revision))
      manager.step(display)
      check fd.expectsNoReply()
      let panel = connectClient(managerPath.parentDir / "display")
      defer:
        panel.close()
      panel.mapPanel(display, secondary)
      manager.step(display)
      let reserved = decodeManagerState(fd.readReply(), includeOutputs = true)
      check reserved.revision > moved.revision and reserved.windows == moved.windows
      check reserved.outputs[0] == moved.outputs[0]
      check reserved.outputs[1].bounds == moved.outputs[1].bounds
      check reserved.outputs[1].workArea == Rect(x: -6, y: -1, width: 6, height: 3)

      let legacy =
        decodeManagerState(manager.exchange(display, fd, encodeStateRequest()))
      check legacy.outputs.len == 0 and legacy.workArea == reserved.workArea
      fd.sendRequest(encodeWaitRequest(legacy.revision))
      manager.step(display)
      display.removeOutput(secondary)
      manager.step(display)
      check fd.expectsNoReply()
      display.setOutputMode(16, 10)
      manager.step(display)
      check decodeManagerState(fd.readReply()).workArea == Rect(width: 16, height: 10)

  test "output watches hide the layout on lock and restore it on unlock":
    withManager:
      discard display.addOutput(12, 8, x = 12)
      let fd = connectManager(managerPath)
      defer:
        discard posix.close(fd)
      let initial = decodeManagerState(
        manager.exchange(display, fd, encodeOutputWaitRequest(0)), includeOutputs = true
      )
      check initial.outputs.len == 2 and initial.windows.len == 1
      fd.sendRequest(encodeOutputWaitRequest(initial.revision))
      manager.step(display)
      let locker = display.connectLocker()
      defer:
        locker.close()
      locker.request(3, 1, [4'u32])
      locker.exchange(display)
      manager.step(display)
      let hidden = decodeManagerState(fd.readReply(), includeOutputs = true)
      check hidden.revision > initial.revision and hidden.locked
      check hidden.outputs.len == 0 and hidden.windows.len == 0 and
        hidden.workArea == Rect()
      fd.sendRequest(encodeOutputWaitRequest(hidden.revision))
      manager.step(display)
      let frame = display.sessionLockFrame()
      for output in initial.outputs:
        display.confirmSessionLock(output.id, frame)
      locker.exchange(display)
      discard locker.event(4, 0)
      locker.request(4, 2)
      locker.exchange(display)
      manager.step(display)
      let restored = decodeManagerState(fd.readReply(), includeOutputs = true)
      check restored.revision > hidden.revision and not restored.locked
      check restored.outputs == initial.outputs and restored.windows == initial.windows

  test "an external policy can retain and update immutable window indexes":
    var state = WindowManagerState(
      windows:
        @[ManagedWindow(id: 5, title: "five"), ManagedWindow(id: 2, title: "two")]
    )
    let original = default(WindowIndex).indexedWindows(state)
    var ordered: seq[uint64] = @[]
    for window in original.values:
      ordered.add(window.id)
    check ordered == @[2'u64, 5]
    state.windows = @[ManagedWindow(id: 5, title: "updated"), ManagedWindow(id: 3)]
    let updated = original.indexedWindows(state)
    check updated.len == 2 and updated.get(2'u64).isNone
    check updated.get(5'u64).get().title == "updated"
    check original.get(5'u64).get().title == "five" and original.get(2'u64).isSome
    check updated.indexedWindows(WindowManagerState(locked: true)).len == 0
