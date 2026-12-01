when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
  import ./fixtures/nimonyposix as posix
else:
  import std/[posix, tempfiles, unittest]
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[options, os]
import lame/[server, shm, transport, wire]
import fixtures/localclient

const
  compositor = 4'u32
  shmId = 5'u32
  wmBase = 6'u32
  seatId = 7'u32
  core = 8'u32
  shell = 9'u32
  toplevel = 10'u32
  pool = 11'u32
  buffer = 12'u32
  pointerId = 13'u32
  keyboardId = 14'u32

template withSeat(display, path, body: untyped) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-seat-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display =
      newDisplayServer(path, 8, 8, experimentalXdgShell = true, enableInput = true)
    defer:
      display.close()
    body

proc mapWindow(
    peer: Transport, display: DisplayServer, width, capabilities: uint32
) {.lameRaises.} =
  let globals = peer.discover(display)
  peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", compositor)
  peer.bindGlobal(globalId(globals, "wl_shm"), "wl_shm", shmId)
  peer.bindGlobal(globalId(globals, "xdg_wm_base"), "xdg_wm_base", wmBase)
  peer.bindGlobal(globalId(globals, "wl_seat"), "wl_seat", seatId)
  peer.request(compositor, 0, [core])
  peer.request(wmBase, 2, [shell, core])
  peer.request(shell, 1, [toplevel])
  peer.request(core, 6)
  peer.exchange(display)
  discard peer.event(shmId, 0)
  discard peer.event(shmId, 0)
  let caps = peer.event(seatId, 0)
  var pos = HeaderSize
  check caps.readUint(pos) == capabilities
  discard peer.event(toplevel, 0)
  let config = peer.event(shell, 0)
  pos = HeaderSize
  peer.request(shell, 4, [config.readUint(pos)])

  let (file, path) = createTempFile("lame-seat-pixels-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var pixels = newSeq[uint32](int(width))
  check file.writeBuffer(addr pixels[0], pixels.len * 4) == pixels.len * 4
  file.flushFile()
  peer.request(shmId, 0, [pool, width * 4], [getFileHandle(file)])
  peer.request(pool, 0, [buffer, 0, width, 1'u32, width * 4, ShmArgb8888])
  peer.request(core, 1, [buffer, 0, 0])
  peer.request(core, 6)
  peer.request(seatId, 0, [pointerId])
  peer.exchange(display)
  discard peer.event(buffer, 0)

proc receive(peer: Transport, display: DisplayServer) {.lameRaises.} =
  display.step(0)
  discard peer.readAvailable()

proc location(kind: InputKind, x: int32): InputEvent =
  if kind == pointerEnter:
    InputEvent(kind: pointerEnter, x: WireFixed(x * 256), y: WireFixed(32))
  else:
    InputEvent(
      kind: pointerMotion, x: WireFixed(x * 256), y: WireFixed(32), motionTime: 50
    )

proc expectEnter(peer: Transport, x: uint32) {.lameRaises.} =
  let event = peer.event(pointerId, 0)
  var pos = HeaderSize
  check event.readUint(pos) != 0
  check event.readUint(pos) == core
  check event.readUint(pos) == x * 256
  check event.readUint(pos) == 32

proc readKeymap(peer: Transport) {.lameRaises.} =
  let map = peer.popMessage(1).get()
  defer:
    map.closeFds()
  let header = map.bytes.peekHeader().get()
  check header.objectId == keyboardId and header.opcode == 0
  var pos = HeaderSize
  check map.bytes.readUint(pos) == 1
  check map.bytes.readUint(pos) == 4
  let fd = map.fds()[0]
  check lseek(fd, Off(0), SEEK_SET) == 0
  var contents = default(array[4, char])
  check read(fd, addr contents[0], 4) == 4
  check contents == ['m', 'a', 'p', '\0']

suite "virtual Wayland seat":
  test "send button release to the grabbed surface and then transfer pointer focus":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, SeatPointer)
      upper.mapWindow(display, 2, SeatPointer)
      display.sendInput(location(pointerEnter, 1))
      upper.receive(display)
      upper.expectEnter(1)
      display.sendInput(InputEvent(kind: pointerButton, time: 12, code: 272, state: 1))
      display.sendInput(location(pointerMotion, 4))
      display.sendInput(
        InputEvent(kind: pointerAxis, axisTime: 55, axis: 0, value: WireFixed(256))
      )
      display.sendInput(InputEvent(kind: pointerButton, time: 13, code: 272, state: 0))
      upper.receive(display)
      lower.receive(display)
      discard upper.event(pointerId, 3)
      let motion = upper.event(pointerId, 2)
      var pos = HeaderSize
      check motion.readUint(pos) == 50
      check motion.readUint(pos) == 4'u32 * 256
      discard upper.event(pointerId, 4)
      discard upper.event(pointerId, 3)
      discard upper.event(pointerId, 1)
      lower.expectEnter(4)

  test "apply a committed region snapshot after subsequent region edits":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 6, SeatPointer)
      peer.request(compositor, 1, [keyboardId])
      peer.request(keyboardId, 1, [0'u32, 0, 6, 1])
      peer.request(core, 5, [keyboardId])
      peer.request(keyboardId, 2, [0'u32, 0, 6, 1])
      peer.request(core, 6)
      peer.exchange(display)
      display.sendInput(location(pointerEnter, 1))
      peer.receive(display)
      peer.expectEnter(1)

      peer.request(core, 5, [keyboardId])
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(pointerId, 1)
      check peer.peekHeader().isNone

  test "send leave on unmap and forget focus when a surface ID is destroyed":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 6, SeatPointer)
      display.sendInput(location(pointerEnter, 1))
      peer.receive(display)
      peer.expectEnter(1)

      peer.request(core, 1, [0'u32, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(pointerId, 1)

      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(toplevel, 0)
      let config = peer.event(shell, 0)
      var pos = HeaderSize
      peer.request(shell, 4, [config.readUint(pos)])
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      peer.expectEnter(1)

      peer.request(toplevel, 0)
      peer.request(shell, 0)
      peer.request(core, 0)
      peer.exchange(display)
      for id in [toplevel, shell, core]:
        let deleted = peer.event(1, 1)
        pos = HeaderSize
        check deleted.readUint(pos) == id
      peer.request(compositor, 0, [core])
      peer.exchange(display)
      check peer.peekHeader().isNone

  test "retain the keymap and held keys while transferring keyboard focus":
    withSeat(display, path):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, caps)
      upper.mapWindow(display, 2, caps)

      block:
        let (file, path) = createTempFile("lame-keymap-", ".bin")
        defer:
          file.close()
        removeFile(path)
        let bytes = ['m', 'a', 'p', '\0']
        check file.writeBuffer(addr bytes[0], 4) == 4
        file.flushFile()
        display.sendInput(
          InputEvent(kind: keyboardKeymap, format: 1, size: 4, fd: getFileHandle(file))
        )
      lower.request(seatId, 1, [keyboardId])
      lower.exchange(display)
      lower.readKeymap()
      upper.request(seatId, 1, [keyboardId])
      upper.exchange(display)
      upper.readKeymap()

      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      display.sendInput(InputEvent(kind: keyboardKey, time: 1, code: 42, state: 1))
      display.sendInput(InputEvent(kind: keyboardModifiers, depressed: 1))
      upper.receive(display)
      upper.expectEnter(1)
      discard upper.event(keyboardId, 1)
      discard upper.event(keyboardId, 4)
      discard upper.event(keyboardId, 3)
      discard upper.event(keyboardId, 4)

      display.sendInput(location(pointerMotion, 4))
      display.sendInput(InputEvent(kind: pointerButton, time: 42, code: 272, state: 1))
      upper.receive(display)
      lower.receive(display)
      discard upper.event(pointerId, 1)
      discard upper.event(keyboardId, 2)
      lower.expectEnter(4)
      let enter = lower.event(keyboardId, 1)
      var pos = HeaderSize
      check enter.readUint(pos) != 0
      check enter.readUint(pos) == core
      let held = enter.readArray(pos)
      var key = 0'u32
      check held.len == 4
      copyMem(addr key, addr held[0], 4)
      check key == 42
      let modifiers = lower.event(keyboardId, 4)
      pos = HeaderSize + 4
      check modifiers.readUint(pos) == 1
      discard lower.event(pointerId, 3)

      display.sendInput(InputEvent(kind: keyboardLeave))
      display.sendInput(InputEvent(kind: keyboardKey, time: 43, code: 42, state: 0))
      lower.receive(display)
      discard lower.event(keyboardId, 2)
      check lower.peekHeader().isNone
