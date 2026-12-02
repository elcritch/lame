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
  otherOutput = 16'u32
  otherCore = 17'u32
  otherRole = 18'u32
  otherViewport = 19'u32
  otherBuffer = 20'u32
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
    let global =
      if name == "wl_output":
        host.outputIds()[0]
      else:
        globals.globalId(name)
    peer.bindGlobal(global, name, id)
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

proc assertColor(
    host: DisplayServer, color: uint32, output: OutputId = 0
) {.lameRaises.} =
  let frame =
    if output == 0:
      host.compose()
    else:
      host.compose(output)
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
    viewport = viewportId,
    buffer = pixelBuffer,
) {.lameRaises.} =
  if viewport == viewportId:
    peer.bindGlobal(globals.globalId("wp_viewporter"), "wp_viewporter", viewportManager)
  peer.request(viewportManager, 1, [viewport, core])
  peer.request(viewport, 2, [width, height])
  peer.request(pixelManager, 1, [buffer, r, g, b, a])
  peer.request(core, 1, [buffer, 0, 0])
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

proc focusSurface(
    peer: Transport, device: uint32, opcode: uint16
): uint32 {.lameRaises.} =
  while peer.peekHeader().isSome:
    let h = peer.peekHeader().get()
    let n = if h.objectId == keyboardId and h.opcode == 0: 1 else: 0
    let packet = peer.popMessage(n).get()
    if h.objectId == device and h.opcode == opcode:
      var pos = HeaderSize + 4
      return packet.bytes.readUint(pos)
  0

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

  test "waits for the current token on every active output after geometry and scanout changes":
    withDisplay(host, path):
      let first = host.outputIds()[0]
      let second = host.addOutput(6, 4, x = 12)
      let locker = host.connectLocker()
      defer:
        locker.close()
      locker.bindPeer(host, locker.discover(host), trusted = true)
      locker.request(managerId, 1, [lockId])
      locker.exchange(host)
      let initial = host.sessionLockFrame()
      check initial != 0
      host.confirmSessionLock(initial) # Legacy helper submits only the primary.
      host.confirmSessionLock(first, initial)
      locker.exchange(host)
      check locker.peekHeader().isNone
      host.configureOutput(second, 8, 4, x = 12, y = 0)
      locker.exchange(host)
      locker.drain()
      let resized = host.sessionLockFrame()
      check resized != initial
      host.confirmSessionLock(second, initial)
      host.confirmSessionLock(second, resized)
      locker.exchange(host)
      check locker.peekHeader().isNone
      host.invalidateSessionLockPresentation(second)
      let recovered = host.sessionLockFrame()
      check recovered != resized
      host.confirmSessionLock(first, recovered)
      host.confirmSessionLock(second, resized)
      locker.exchange(host)
      check locker.peekHeader().isNone
      host.confirmSessionLock(second, recovered)
      locker.exchange(host)
      discard locker.event(lockId, 0)
      check host.sessionLockFrame() == 0
      check host.sessionLockConfirmed()
      host.confirmSessionLock(first, recovered)
      locker.exchange(host)
      check locker.peekHeader().isNone

  test "restarts pending presentation after hotplug and keeps a zero-output request pending":
    withDisplay(host, path):
      const emptyManager = 3'u32
      const emptyLock = 4'u32
      let first = host.outputIds()[0]
      host.removeOutput(first)
      let locker = host.connectLocker()
      defer:
        locker.close()
      let globals = locker.discover(host)
      check "wl_output" notin globals
      locker.bindGlobal(globals.globalId(managerName), managerName, emptyManager)
      locker.request(emptyManager, 1, [emptyLock])
      locker.exchange(host)
      check host.sessionLocked()
      check host.sessionLockFrame() == 0
      check locker.peekHeader().isNone
      let active = host.addOutput(6, 4)
      let activeToken = host.sessionLockFrame()
      check activeToken != 0
      let added = host.addOutput(9, 5, x = 6)
      let addedToken = host.sessionLockFrame()
      check addedToken != activeToken
      host.confirmSessionLock(active, activeToken)
      host.confirmSessionLock(added, addedToken)
      locker.exchange(host)
      discard locker.event(2, 0)
      discard locker.event(2, 0)
      check locker.peekHeader().isNone
      host.removeOutput(added)
      let removedToken = host.sessionLockFrame()
      check removedToken != addedToken
      host.confirmSessionLock(added, removedToken)
      locker.exchange(host)
      discard locker.event(2, 1)
      check locker.peekHeader().isNone
      host.confirmSessionLock(active, removedToken)
      locker.exchange(host)
      discard locker.event(emptyLock, 0)

  test "maps independent lock roles and routes focus only to the current lock surface":
    withDisplay(host, path):
      host.initializeSeat()
      let first = host.outputIds()[0]
      let second = host.addOutput(12, 8, x = -6, y = 2, scale = 240, name = "DP-lock")
      let locker = host.connectLocker()
      defer:
        locker.close()
      let globals = locker.discover(host)
      locker.bindPeer(host, globals, trusted = true)
      let serial = locker.lockSurface(host)
      locker.request(lockRole, 1, [serial])
      locker.solid(globals, lockCore, 12, 8, high(uint32), 0, 0, high(uint32))
      locker.bindInput(host)
      locker.drain()
      locker.bindGlobal(second, "wl_output", otherOutput)
      locker.request(compositorId, 0, [otherCore])
      locker.request(lockId, 1, [otherRole, otherCore, otherOutput])
      locker.exchange(host)
      discard locker.event(otherOutput, 0)
      discard locker.event(otherOutput, 1)
      let otherSerial = locker.configure(otherRole, 6, 4)
      locker.request(otherRole, 1, [otherSerial])
      locker.solid(
        globals,
        otherCore,
        6,
        4,
        0,
        high(uint32) div 2 + 1,
        0,
        high(uint32),
        viewport = otherViewport,
        buffer = otherBuffer,
      )
      locker.exchange(host)
      locker.drain()
      host.assertColor(black, first)
      host.assertColor(black, second)
      let token = host.sessionLockFrame()
      host.confirmSessionLock(second, token)
      locker.exchange(host)
      check locker.peekHeader().isNone
      host.assertColor(black, second)
      host.confirmSessionLock(first, token)
      locker.exchange(host)
      discard locker.event(lockId, 0)
      check locker.focusSurface(pointerId, 0) == lockCore
      locker.drain()
      host.assertColor(red, first)
      host.assertColor(green, second)
      host.sendInput(
        InputEvent(kind: pointerMotion, x: WireFixed(-4 * 256), y: WireFixed(4 * 256))
      )
      locker.exchange(host)
      check locker.focusSurface(pointerId, 0) == otherCore
      locker.drain()
      host.sendInput(InputEvent(kind: pointerButton, code: 272, state: 1))
      host.sendInput(InputEvent(kind: pointerButton, code: 272, state: 0))
      locker.exchange(host)
      check locker.focusSurface(keyboardId, 1) == otherCore
      locker.drain()

      host.configureOutput(second, 16, 8, x = -5, y = 2, scale = 240)
      locker.exchange(host)
      discard locker.event(otherOutput, 0)
      discard locker.event(otherOutput, 1)
      let resized = locker.configure(otherRole, 8, 4)
      check resized != otherSerial
      host.assertColor(red, first)
      host.assertColor(black, second)
      check not host.pointerState().visible
      check locker.focusSurface(keyboardId, 1) == lockCore
      locker.drain()
      locker.request(otherRole, 1, [resized])
      locker.request(otherViewport, 2, [8'u32, 4'u32])
      locker.request(otherCore, 6)
      locker.exchange(host)
      check locker.focusSurface(pointerId, 0) == otherCore
      locker.drain()
      host.assertColor(red, first)
        # The lock surfaces now overlap in desktop coordinates.
      host.assertColor(green, second)
      host.removeOutput(second)
      locker.exchange(host)
      locker.drain()
      check not host.pointerState().visible
      host.assertColor(red, first)
      check host.sessionLockConfirmed()

      let replacement =
        host.addOutput(16, 8, x = -5, y = 2, scale = 240, name = "DP-lock")
      check replacement != second
      host.assertColor(black, replacement)
      locker.exchange(host)
      discard locker.event(2, 0)
      const newOutput = 21'u32
      const newCore = 22'u32
      const newRole = 23'u32
      locker.bindGlobal(replacement, "wl_output", newOutput)
      locker.request(compositorId, 0, [newCore])
      locker.request(lockId, 1, [newRole, newCore, newOutput])
      locker.exchange(host)
      discard locker.event(newOutput, 0)
      discard locker.event(newOutput, 1)
      let newSerial = locker.configure(newRole, 8, 4)
      locker.request(newRole, 1, [newSerial])
      locker.solid(
        globals,
        newCore,
        8,
        4,
        0,
        high(uint32) div 2 + 1,
        0,
        high(uint32),
        viewport = 24,
        buffer = 25,
      )
      locker.exchange(host)
      host.assertColor(green, replacement)
      locker.close()
      host.step(0)
      check host.sessionLocked()
      host.assertColor(black, first)
      host.assertColor(black, replacement)

  test "rejects duplicate lock surfaces created via separate bindings to one output":
    withDisplay(host, path):
      const duplicateBinding = 11'u32
      const duplicateCore = 12'u32
      const duplicateRole = 13'u32
      let output = host.outputIds()[0]
      let locker = host.connectLocker()
      defer:
        locker.close()
      locker.bindPeer(host, locker.discover(host), trusted = true)
      discard locker.lockSurface(host)
      locker.bindGlobal(output, "wl_output", duplicateBinding)
      locker.exchange(host)
      discard locker.event(duplicateBinding, 0)
      discard locker.event(duplicateBinding, 1)
      locker.request(compositorId, 0, [duplicateCore])
      locker.request(lockId, 1, [duplicateRole, duplicateCore, duplicateBinding])
      locker.exchange(host)
      locker.expectError(lockId, 3)
      check host.sessionLocked()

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
