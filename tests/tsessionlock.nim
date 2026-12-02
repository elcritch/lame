when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
  import ./fixtures/nimonyposix as posix
else:
  import std/[posix, tempfiles, unittest]
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[options, os, tables]
import lame/[server, transport, wire]
import fixtures/localclient

const
  managerName = "ext_session_lock_manager_v1"
  compositorId = 3'u32
  outputId = 4'u32
  seatId = 5'u32
  pixelManager = 6'u32
  managerId = 7'u32
  desktopManager = 7'u32
  lockId = 8'u32
  lockCore = 9'u32
  lockRole = 10'u32
  viewportManager = 11'u32
  viewportId = 12'u32
  pixelBuffer = 13'u32
  pointerId = 14'u32
  keyboardId = 15'u32
  black = 0xff00_0000'u32
  red = 0xffff_0000'u32
  green = 0xff00_8000'u32

template withDisplay(host, path, body: untyped) {.untypedTemplate.} =
  block:
    let directory = createTempDir("lame-lock-", "")
    defer:
      removeDir(directory)
    let path = directory / "display"
    let host = newDisplayServer(
      path, 12, 8, experimentalXdgShell = true, enableInput = true, manageWindows = true
    )
    defer:
      host.close()
    body

proc connectLocker(host: DisplayServer): Transport {.lameRaises.} =
  var pair = default(array[2, cint])
  check socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
  host.attachSessionLocker(pair[0])
  newTransport(pair[1])

proc configure(peer: Transport, role, width, height: uint32): uint32 {.lameRaises.} =
  let bytes = peer.event(role, 0)
  var pos = HeaderSize
  result = bytes.readUint(pos)
  check result != 0
  check bytes.readUint(pos) == width
  check bytes.readUint(pos) == height

proc bindPeer(
    peer: Transport, host: DisplayServer, globals: Table[string, uint32], trusted: bool
) {.lameRaises.} =
  let role = if trusted: managerName else: "zwlr_layer_shell_v1"
  for (name, id) in [
    ("wl_compositor", compositorId),
    ("wl_output", outputId),
    ("wl_seat", seatId),
    ("wp_single_pixel_buffer_manager_v1", pixelManager),
    (role, managerId),
  ]:
    peer.bindGlobal(globals.globalId(name), name, id)
  peer.exchange(host)
  discard peer.event(outputId, 0)
  discard peer.event(outputId, 1)
  discard peer.event(seatId, 0)

proc lockSurface(peer: Transport, host: DisplayServer): uint32 {.lameRaises.} =
  peer.request(managerId, 1, [lockId])
  peer.request(compositorId, 0, [lockCore])
  peer.request(lockId, 1, [lockRole, lockCore, outputId])
  peer.exchange(host)
  peer.configure(lockRole, 12, 8)

proc assertColor(host: DisplayServer, color: uint32) {.lameRaises.} =
  let frame = host.compose(includeCursor = false)
  check frame.pixels.len == frame.width * frame.height
  for i in 0 ..< frame.pixels.len:
    check frame.pixels[i] == color

proc expectError(peer: Transport, id, code: uint32) {.lameRaises.} =
  let bytes = peer.event(1, 0)
  var pos = HeaderSize
  check bytes.readUint(pos) == id
  check bytes.readUint(pos) == code

proc solid(
    peer: Transport,
    globals: Table[string, uint32],
    core, width, height, r, g, b, a: uint32,
) {.lameRaises.} =
  peer.bindGlobal(globals.globalId("wp_viewporter"), "wp_viewporter", viewportManager)
  peer.request(viewportManager, 1, [viewportId, core])
  peer.request(viewportId, 2, [width, height])
  peer.request(pixelManager, 1, [pixelBuffer, r, g, b, a])
  peer.request(core, 1, [pixelBuffer, 0, 0])
  peer.request(core, 6)

proc initializeSeat(host: DisplayServer) {.lameRaises.} =
  let (file, path) = createTempFile("lame-lock-keymap-", "")
  defer:
    file.close()
  removeFile(path)
  host.sendInput(
    InputEvent(kind: seatCapabilities, capabilities: SeatPointer or SeatKeyboard)
  )
  host.sendInput(
    InputEvent(kind: keyboardKeymap, format: 1, fd: getFileHandle(file), size: 1)
  )
  host.sendInput(InputEvent(kind: keyboardEnter))
  host.sendInput(InputEvent(kind: pointerEnter, x: WireFixed(256), y: WireFixed(256)))

proc bindInput(peer: Transport, host: DisplayServer) {.lameRaises.} =
  peer.request(seatId, 0, [pointerId])
  peer.request(seatId, 1, [keyboardId])
  peer.exchange(host)

proc drain(peer: Transport) {.lameRaises.} =
  while peer.peekHeader().isSome:
    let h = peer.peekHeader().get()
    let n = if h.objectId == keyboardId and h.opcode == 0: 1 else: 0
    check peer.popMessage(n).isSome

suite "ext-session-lock-v1":
  test "public clients cannot discover or bind the trusted manager":
    withDisplay(host, path):
      let trusted = host.connectLocker()
      defer:
        trusted.close()
      let public = connectClient(path)
      defer:
        public.close()
      let known = trusted.discover(host).globalId(managerName)
      check managerName notin public.discover(host)
      public.bindGlobal(known, managerName, compositorId)
      public.exchange(host)
      public.expectError(2, 0)
      check not host.sessionLocked()

  test "acknowledges presentation before mapping and isolates desktop rendering and input":
    withDisplay(host, path):
      host.initializeSeat()
      let public = connectClient(path)
      defer:
        public.close()
      let globals = public.discover(host)
      public.bindPeer(host, globals, trusted = false)
      public.request(compositorId, 0, [lockId])
      var layerRequest = initWireMessage(desktopManager, 0)
      for word in [lockCore, lockId, outputId, 2'u32]:
        layerRequest.addUint(word)
      layerRequest.addString("test desktop")
      layerRequest.finishMessage()
      public.enqueue(layerRequest.bytes)
      public.request(lockCore, 1, [15'u32])
      public.request(lockCore, 4, [1'u32])
      public.request(lockId, 6)
      public.exchange(host)
      public.request(lockCore, 6, [public.configure(lockCore, 12, 8)])
      public.request(compositorId, 0, [lockRole])
      public.solid(globals, lockId, 12, 8, high(uint32), 0, 0, high(uint32))
      public.exchange(host)
      public.drain()
      public.bindInput(host)
      public.drain()
      host.assertColor(red)

      let locker = host.connectLocker()
      defer:
        locker.close()
      let lockerGlobals = locker.discover(host)
      locker.bindPeer(host, lockerGlobals, trusted = true)
      let serial = locker.lockSurface(host)
      check locker.peekHeader().isNone
      locker.request(lockRole, 1, [serial])
      locker.solid(
        lockerGlobals,
        lockCore,
        12,
        8,
        0,
        high(uint32) div 2 + 1,
        0,
        high(uint32) div 2 + 1,
      )
      locker.exchange(host)
      locker.drain()
      locker.bindInput(host)
      locker.drain()
      check host.sessionLocked()
      let token = host.sessionLockFrame()
      check token != 0
      host.confirmSessionLock(0)
      locker.exchange(host)
      check locker.peekHeader().isNone
      host.assertColor(black)
      check not host.pointerState().visible

      host.confirmSessionLock(token)
      locker.exchange(host)
      discard locker.event(lockId, 0)
      discard locker.event(pointerId, 0)
      discard locker.event(keyboardId, 1)
      discard locker.event(keyboardId, 4)
      check host.sessionLockFrame() == 0
      host.assertColor(green)
      public.exchange(host)
      public.drain()

      public.request(lockId, 3, [16'u32])
      public.request(lockId, 6)
      public.exchange(host)
      check not host.hasPendingFrames()
      host.repaint(100)
      host.sendInput(InputEvent(kind: pointerButton, code: 272, state: 1))
      host.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 1))
      public.exchange(host)
      locker.exchange(host)
      check public.peekHeader().isNone
      discard locker.event(pointerId, 3)
      discard locker.event(keyboardId, 3)

      locker.request(lockId, 2)
      locker.exchange(host)
      check not host.sessionLocked()
      host.assertColor(red)
      check host.hasPendingFrames()
      public.exchange(host)
      discard public.event(pointerId, 0)
      let entered = public.event(keyboardId, 1)
      var pos = HeaderSize + 8
      check entered.readArray(pos).len == 0 # Lock keystrokes stay out of keyboard.enter.
      discard public.event(keyboardId, 4)

  test "drops stale presentations after a resize and stays black on disconnect":
    withDisplay(host, path):
      let locker = host.connectLocker()
      let globals = locker.discover(host)
      locker.bindPeer(host, globals, trusted = true)
      let oldSerial = locker.lockSurface(host)
      let oldToken = host.sessionLockFrame()
      host.setOutputMode(16, 10)
      locker.exchange(host)
      discard locker.event(outputId, 1)
      let newSerial = locker.configure(lockRole, 16, 10)
      check oldSerial != newSerial
      let newToken = host.sessionLockFrame()
      check oldToken != newToken
      host.confirmSessionLock(oldToken)
      locker.exchange(host)
      check locker.peekHeader().isNone
      locker.request(lockRole, 1, [newSerial])
      locker.solid(globals, lockCore, 16, 10, high(uint32), 0, 0, high(uint32))
      locker.exchange(host)
      locker.drain()
      host.assertColor(black)
      host.confirmSessionLock(newToken)
      locker.exchange(host)
      discard locker.event(lockId, 0)
      host.assertColor(red)
      locker.close()
      host.step(0)
      check host.sessionLocked()
      check host.sessionLockFrame() == 0
      host.assertColor(black)

      let replacement = host.connectLocker()
      defer:
        replacement.close()
      replacement.bindPeer(host, replacement.discover(host), trusted = true)
      replacement.request(managerId, 1, [lockId])
      replacement.request(lockId, 0)
        # Cancelling recovery cannot unlock an abandoned lock.
      replacement.exchange(host)
      check host.sessionLocked()
      replacement.request(managerId, 1, [lockId])
      replacement.exchange(host)
      host.confirmSessionLock(host.sessionLockFrame())
      replacement.exchange(host)
      discard replacement.event(1, 1)
      discard replacement.event(lockId, 0)
      replacement.request(lockId, 2)
      replacement.exchange(host)
      check not host.sessionLocked()

  test "rejects premature unlock and remains locked on the resulting disconnect":
    withDisplay(host, path):
      let locker = host.connectLocker()
      defer:
        locker.close()
      locker.bindPeer(host, locker.discover(host), trusted = true)
      locker.request(managerId, 1, [lockId])
      locker.request(lockId, 2)
      locker.exchange(host)
      locker.expectError(lockId, 1)
      check host.sessionLocked()
      host.assertColor(black)

  test "rejects a null buffer, wrong dimensions and a repeated configure serial":
    for invalid in 0'u32 .. 3'u32:
      withDisplay(host, path):
        let locker = host.connectLocker()
        defer:
          locker.close()
        let globals = locker.discover(host)
        locker.bindPeer(host, globals, trusted = true)
        let serial = locker.lockSurface(host)
        if invalid != 0:
          locker.request(lockRole, 1, [serial])
        case invalid
        of 2:
          locker.solid(globals, lockCore, 1, 1, 0, 0, 0, high(uint32))
        of 3:
          locker.request(lockRole, 1, [serial])
        else:
          locker.request(lockCore, 6)
        locker.exchange(host)
        locker.expectError(lockRole, invalid)
        check host.sessionLocked()
        host.assertColor(black)

  test "rejects a second locker and blanks the output when the active surface is destroyed":
    withDisplay(host, path):
      let locker = host.connectLocker()
      defer:
        locker.close()
      let globals = locker.discover(host)
      locker.bindPeer(host, globals, trusted = true)
      let serial = locker.lockSurface(host)
      locker.request(lockRole, 1, [serial])
      locker.solid(globals, lockCore, 12, 8, high(uint32), 0, 0, high(uint32))
      locker.exchange(host)
      locker.drain()
      host.confirmSessionLock(host.sessionLockFrame())
      locker.exchange(host)
      discard locker.event(lockId, 0)
      host.assertColor(red)

      let second = host.connectLocker()
      defer:
        second.close()
      second.bindPeer(host, second.discover(host), trusted = true)
      second.request(managerId, 1, [lockId])
      second.exchange(host)
      discard second.event(lockId, 1)
      second.request(lockId, 0)
      second.exchange(host)
      check host.sessionLocked()
      host.assertColor(red)

      locker.request(lockRole, 0)
      locker.exchange(host)
      check host.sessionLocked()
      host.assertColor(black)
      locker.request(lockId, 0)
      locker.exchange(host)
      locker.drain()
      check host.sessionLocked()
