when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
  import ./fixtures/nimonyposix as posix
else:
  import std/[posix, tempfiles, unittest]
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[endians, options, os]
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

template withSeatOutput(
    display, path, width, height, manage, body: untyped
) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-seat-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(
      path,
      width,
      height,
      experimentalXdgShell = true,
      enableInput = true,
      manageWindows = manage,
    )
    defer:
      display.close()
    body

template withSeat(display, path, body: untyped) {.untypedTemplate.} =
  withSeatOutput(display, path, 8, 8, false):
    body

proc mapWindow(
    peer: Transport,
    display: DisplayServer,
    width, capabilities: uint32,
    height = 1'u32,
    color = 0'u32,
    outputId = 0'u32,
    seatVersion = 1'u32,
) {.lameRaises.} =
  let globals = peer.discover(display)
  peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", compositor)
  peer.bindGlobal(globalId(globals, "wl_shm"), "wl_shm", shmId)
  peer.bindGlobal(globalId(globals, "xdg_wm_base"), "xdg_wm_base", wmBase)
  peer.bindGlobal(
    globalId(globals, "wl_seat"), "wl_seat", seatId, version = seatVersion
  )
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
  if seatVersion >= 2:
    let name = peer.event(seatId, 1)
    pos = HeaderSize
    check name.readString(pos) == "seat0"
  discard peer.event(toplevel, 0)
  let config = peer.event(shell, 0)
  pos = HeaderSize
  peer.request(shell, 4, [config.readUint(pos)])

  let (file, path) = createTempFile("lame-seat-pixels-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var pixels = newSeq[uint32](int(width * height))
  for i in 0 ..< pixels.len:
    littleEndian32(addr pixels[i], addr color)
  check file.writeBuffer(addr pixels[0], pixels.len * 4) == pixels.len * 4
  file.flushFile()
  peer.request(shmId, 0, [pool, width * height * 4], [getFileHandle(file)])
  peer.request(pool, 0, [buffer, 0, width, height, width * 4, ShmArgb8888])
  peer.request(core, 1, [buffer, 0, 0])
  peer.request(core, 6)
  peer.request(seatId, 0, [pointerId])
  peer.exchange(display)
  discard peer.event(buffer, 0)
  if outputId != 0:
    peer.bindGlobal(globalId(globals, "wl_output"), "wl_output", outputId, version = 2)
    peer.exchange(display)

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

proc installKeymap(display: DisplayServer) {.lameRaises.} =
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

      display.installKeymap()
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

proc point(kind: InputKind, x, y: int32): InputEvent =
  if kind == pointerEnter:
    InputEvent(kind: pointerEnter, x: WireFixed(x * 256), y: WireFixed(y * 256))
  else:
    InputEvent(kind: pointerMotion, x: WireFixed(x * 256), y: WireFixed(y * 256))

proc click(display: DisplayServer, state: uint32) {.lameRaises.} =
  display.sendInput(InputEvent(kind: pointerButton, code: 272, state: state))

proc expectConfigure(
    peer: Transport, width, height: uint32, expectedStates: openArray[uint32]
): uint32 {.lameRaises.} =
  let config = peer.event(toplevel, 0)
  var pos = HeaderSize
  check config.readUint(pos) == width
  check config.readUint(pos) == height
  let states = config.readArray(pos)
  check states.len == expectedStates.len * 4
  pos = 0
  for i in 0 ..< expectedStates.len:
    check states.readUint(pos) == expectedStates[i]
  let surfaceConfig = peer.event(shell, 0)
  pos = HeaderSize
  surfaceConfig.readUint(pos)

proc pixel(display: DisplayServer, x, y: int): uint32 {.lameRaises.} =
  let frame = display.compose()
  frame.pixels[y * frame.width + x]

suite "nested window management":
  test "cascade windows and click an exposed window to raise and activate it":
    withSeatOutput(display, path, 240, 180, true):
      const red = 0xffff0000'u32
      const blue = 0xff0000ff'u32
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 120, caps, 100, red)
      upper.mapWindow(display, 120, caps, 100, blue)
      check display.pixel(30, 20) == red
      check display.pixel(60, 50) == blue
      check display.pixel(140, 50) == blue

      display.installKeymap()
      display.sendInput(point(pointerEnter, 60, 50))
      display.sendInput(InputEvent(kind: keyboardEnter))
      upper.receive(display)
      let enter = upper.event(pointerId, 0)
      var pos = HeaderSize + 8
      check enter.readUint(pos) == 12'u32 * 256
      check enter.readUint(pos) == 18'u32 * 256
      discard upper.expectConfigure(0, 0, [4'u32])

      display.sendInput(point(pointerMotion, 30, 20))
      display.click(1)
      display.click(0)
      upper.receive(display)
      lower.receive(display)
      discard upper.event(pointerId, 1)
      discard upper.expectConfigure(0, 0, [])
      discard lower.event(pointerId, 0)
      discard lower.expectConfigure(0, 0, [4'u32])
      discard lower.event(pointerId, 3)
      discard lower.event(pointerId, 3)
      check display.pixel(60, 50) == red
      check display.pixel(140, 50) == blue

  test "anchor a top-left resize to committed geometry with later configures pending":
    withSeatOutput(display, path, 240, 180, true):
      const color = 0xff455667'u32
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 120, SeatPointer, 100, color)
      display.sendInput(point(pointerEnter, 28, 24))
      display.click(1)
      peer.receive(display)
      discard peer.event(pointerId, 0)
      let button = peer.event(pointerId, 3)
      var pos = HeaderSize
      let pressed = button.readUint(pos)

      peer.request(toplevel, 6, [seatId, pressed + 1, 5])
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(toplevel, 6, [seatId, pressed, 5])
      peer.exchange(display)
      let first = peer.expectConfigure(120, 100, [3'u32])
      discard peer.event(pointerId, 1)

      display.sendInput(point(pointerMotion, 48, 36))
      display.sendInput(point(pointerMotion, 58, 44))
      peer.receive(display)
      let middle = peer.expectConfigure(100, 88, [3'u32])
      discard peer.expectConfigure(90, 80, [3'u32])
      check display.pixel(0, 0) == color
      check display.pixel(119, 99) == color

      peer.request(pool, 0, [keyboardId, 0, 96, 82, 96'u32 * 4, ShmArgb8888])
      peer.request(shell, 4, [middle])
      peer.request(core, 1, [keyboardId, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(keyboardId, 0)
      check display.pixel(23, 18) == 0
      check display.pixel(24, 17) == 0
      check display.pixel(24, 18) == color
      check display.pixel(119, 99) == color

      display.click(0)
      peer.receive(display)
      let finished = peer.expectConfigure(90, 80, [])
      discard peer.event(pointerId, 0)
      peer.request(shell, 4, [finished])
      peer.request(core, 6)
      peer.exchange(display)
      check display.pixel(119, 99) == color
      peer.request(shell, 4, [first])
      peer.exchange(display)
      let err = peer.event(1, 0)
      pos = HeaderSize
      check err.readUint(pos) == shell
      check err.readUint(pos) == 4

  test "commit size limits together and reject inconsistent bounds":
    withSeatOutput(display, path, 240, 180, true):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 120, SeatPointer, 100)
      peer.request(toplevel, 8, [80'u32, 50])
      peer.request(toplevel, 7, [70'u32, 0])
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(toplevel, 7, [100'u32, 0])
      peer.request(core, 6)
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(toplevel, 7, [70'u32, 0])
      peer.request(core, 6)
      peer.exchange(display)
      let err = peer.event(1, 0)
      var pos = HeaderSize
      check err.readUint(pos) == toplevel
      check err.readUint(pos) == 2

proc expectOutputMode(
    peer: Transport, outputId, width, height, refreshMilliHz: uint32
) {.lameRaises.} =
  let mode = peer.event(outputId, 1)
  var pos = HeaderSize
  check mode.readUint(pos) == 3
  check mode.readUint(pos) == width
  check mode.readUint(pos) == height
  check mode.readUint(pos) == refreshMilliHz
  discard peer.event(outputId, 2)

suite "live output mode":
  test "update a bound output in place and keep mapped buffers and frame callbacks":
    withSeatOutput(display, path, 240, 180, true):
      const red = 0xffff0000'u32
      const blue = 0xff0000ff'u32
      const outputId = keyboardId
      const frameId = 15'u32
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 120, SeatPointer, 100, red)
      upper.mapWindow(display, 120, SeatPointer, 100, blue, outputId)

      discard upper.event(outputId, 0)
      let scale = upper.event(outputId, 3)
      var pos = HeaderSize
      check scale.readUint(pos) == 1
      upper.expectOutputMode(outputId, 240, 180, 60_000)
      let entered = upper.event(core, 0)
      pos = HeaderSize
      check entered.readUint(pos) == outputId
      check display.pixel(48, 32) == blue

      upper.request(core, 3, [frameId])
      upper.request(core, 6)
      upper.exchange(display)
      check upper.peekHeader().isNone
      display.setOutputMode(64, 48, 59_940)
      upper.receive(display)
      upper.expectOutputMode(outputId, 64, 48, 59_940)
      let resized = display.compose()
      check resized.width == 64 and resized.height == 48
      check resized.pixels[23 * 64 + 31] == red
      check resized.pixels[24 * 64 + 32] == blue
      check display.clientCount == 2

      display.setOutputMode(64, 48, 59_940)
      upper.receive(display)
      check upper.peekHeader().isNone
      display.repaint(625)
      discard upper.readAvailable()
      let complete = upper.event(frameId, 0)
      pos = HeaderSize
      check complete.readUint(pos) == 625
      discard upper.event(1, 1)

      upper.request(core, 1, [0'u32, 0, 0])
      upper.request(core, 6)
      upper.exchange(display)
      let left = upper.event(core, 1)
      pos = HeaderSize
      check left.readUint(pos) == outputId

suite "seat capability recovery":
  test "retire v5 pointer objects after capability loss and focus a replacement":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 6, SeatPointer, seatVersion = 5)
      display.sendInput(location(pointerEnter, 1))
      peer.receive(display)
      peer.expectEnter(1)
      discard peer.event(pointerId, 5)

      display.sendInput(InputEvent(kind: seatCapabilities))
      peer.receive(display)
      discard peer.event(pointerId, 1)
      discard peer.event(pointerId, 5)
      let paused = peer.event(seatId, 0)
      var pos = HeaderSize
      check paused.readUint(pos) == 0

      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      display.sendInput(location(pointerEnter, 2))
      peer.receive(display)
      let resumed = peer.event(seatId, 0)
      pos = HeaderSize
      check resumed.readUint(pos) == SeatPointer
      check peer.peekHeader().isNone

      peer.request(pointerId, 1)
      peer.request(seatId, 0, [keyboardId])
      peer.exchange(display)
      let deleted = peer.event(1, 1)
      pos = HeaderSize
      check deleted.readUint(pos) == pointerId
      discard peer.event(keyboardId, 0)
      discard peer.event(keyboardId, 5)
      peer.request(seatId, 3)
      peer.exchange(display)
      discard peer.event(1, 1)
      display.sendInput(location(pointerMotion, 3))
      peer.receive(display)
      discard peer.event(keyboardId, 2)
      discard peer.event(keyboardId, 5)
