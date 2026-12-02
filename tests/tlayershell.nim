when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
  import ./fixtures/nimonyposix as posix
else:
  import std/[posix, tempfiles, unittest]
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[endians, options, os, tables]
import lame/[server, shm, transport, wire]
import fixtures/localclient

const
  compositor = 3'u32
  shmId = 4'u32
  manager = 5'u32
  wmBase = 6'u32
  seat = 7'u32
  first = 8'u32
  top = 1'u32
  bottom = 2'u32
  left = 4'u32
  right = 8'u32
  allEdges = 15'u32
  red = 0xffaa_0000'u32
  green = 0xff00_aa00'u32
  blue = 0xff00_00aa'u32
  yellow = 0xffaa_aa00'u32
  gray = 0xff44_4444'u32
  minusOne = high(uint32)

template withHostPath(peer, host, path, body: untyped) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-layer-shell-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let host = newDisplayServer(
      path, 12, 8, experimentalXdgShell = true, enableInput = true, manageWindows = true
    )
    defer:
      host.close()
    host.sendInput(
      InputEvent(kind: seatCapabilities, capabilities: SeatPointer or SeatKeyboard)
    )
    let peer = connectClient(path)
    defer:
      peer.close()
    body

template withHost(peer, host, body: untyped) {.untypedTemplate.} =
  withHostPath(peer, host, layerSocket):
    body

proc bindLayerHost(
    peer: Transport, host: DisplayServer, version = 5'u32
) {.lameRaises.} =
  let globals = peer.discover(host)
  for (name, id, boundVersion) in [
    ("wl_compositor", compositor, 4'u32),
    ("wl_shm", shmId, 1'u32),
    ("zwlr_layer_shell_v1", manager, version),
    ("xdg_wm_base", wmBase, 1'u32),
    ("wl_seat", seat, 1'u32),
  ]:
    peer.bindGlobal(globalId(globals, name), name, id, boundVersion)
  peer.exchange(host)
  discard peer.event(shmId, 0)
  discard peer.event(shmId, 0)
  discard peer.event(seat, 0)
  check peer.peekHeader().isNone

proc eventWord(peer: Transport, id: uint32, opcode: uint16): uint32 {.lameRaises.} =
  let bytes = peer.event(id, opcode)
  var pos = HeaderSize
  bytes.readUint(pos)

proc expectError(peer: Transport, id, code: uint32) {.lameRaises.} =
  let bytes = peer.event(1, 0)
  var pos = HeaderSize
  check bytes.readUint(pos) == id
  check bytes.readUint(pos) == code

proc getLayer(
    peer: Transport, core, role, band: uint32, outputId = 0'u32
) {.lameRaises.} =
  var request = initWireMessage(manager, 0)
  request.addUint(role)
  request.addUint(core)
  request.addUint(outputId)
  request.addUint(band)
  request.addString("lame-test")
  request.finishMessage()
  peer.enqueue(request.bytes)

proc createLayer(
    peer: Transport, core, role, band, width, height, anchor: uint32, zone = 0'u32
) {.lameRaises.} =
  peer.request(compositor, 0, [core])
  peer.getLayer(core, role, band)
  peer.request(role, 0, [width, height])
  peer.request(role, 1, [anchor])
  peer.request(role, 2, [zone])

proc expectConfigure(
    peer: Transport, role, width, height: uint32
): uint32 {.lameRaises.} =
  let bytes = peer.event(role, 0)
  var pos = HeaderSize
  let serial = bytes.readUint(pos)
  check serial != 0
  check bytes.readUint(pos) == width
  check bytes.readUint(pos) == height
  serial

proc createBuffer(
    peer: Transport, pool, buffer, width, height, color: uint32
) {.lameRaises.} =
  let (file, path) = createTempFile("lame-layer-buffer-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var pixels = newSeq[uint32](int(width * height))
  let pixel = color
  for i in 0 ..< pixels.len:
    littleEndian32(addr pixels[i], addr pixel)
  let length = pixels.len * sizeof(uint32)
  check file.writeBuffer(addr pixels[0], length) == length
  file.flushFile()
  peer.request(shmId, 0, [pool, uint32(length)], [getFileHandle(file)])
  peer.request(pool, 0, [buffer, 0, width, height, width * 4, ShmArgb8888])

proc attach(peer: Transport, core, buffer: uint32) {.lameRaises.} =
  peer.request(core, 1, [buffer, 0, 0])
  peer.request(core, 6)

proc mapLayer(
    peer: Transport,
    host: DisplayServer,
    core, role, pool, buffer, width, height, color: uint32,
) {.lameRaises.} =
  peer.request(core, 6)
  peer.exchange(host)
  peer.request(role, 6, [peer.expectConfigure(role, width, height)])
  peer.createBuffer(pool, buffer, width, height, color)
  peer.attach(core, buffer)
  peer.exchange(host)
  discard peer.event(buffer, 0)

proc createWindow(
    peer: Transport, core, shell, role: uint32, maximize = false
) {.lameRaises.} =
  peer.request(compositor, 0, [core])
  peer.request(wmBase, 2, [shell, core])
  peer.request(shell, 1, [role])
  if maximize:
    peer.request(role, 9)
  peer.request(core, 6)

proc configureWindow(peer: Transport, shell, role, w, h: uint32) {.lameRaises.} =
  let bytes = peer.event(role, 0)
  var pos = HeaderSize
  check bytes.readUint(pos) == w
  check bytes.readUint(pos) == h
  peer.request(shell, 4, [peer.eventWord(shell, 0)])

func pixelAt(frame: ShmFrame, x, y: int): uint32 =
  frame.pixels[y * frame.width + x]

proc ackPopup(peer: Transport, popup, shell, x, y: uint32) {.lameRaises.} =
  let bytes = peer.event(popup, 0)
  var pos = HeaderSize
  for word in [x, y, 2'u32, 2'u32]:
    check bytes.readUint(pos) == word
  peer.request(shell, 4, [peer.eventWord(shell, 0)])

proc setupKeymap(host: DisplayServer) {.lameRaises.} =
  let (file, path) = createTempFile("lame-layer-keymap-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var bytes = ['m', 'a', 'p', '\0']
  check file.writeBuffer(addr bytes[0], bytes.len) == bytes.len
  file.flushFile()
  host.sendInput(
    InputEvent(kind: keyboardKeymap, format: 1, size: 4, fd: getFileHandle(file))
  )

proc expectKeyboardFocus(
    peer: Transport, keyboard: uint32, core: uint32, leaving = 0'u32
) {.lameRaises.} =
  if leaving != 0:
    let leave = peer.event(keyboard, 2)
    var pos = HeaderSize
    discard leave.readUint(pos)
    check leave.readUint(pos) == leaving
  let enter = peer.event(keyboard, 1)
  var pos = HeaderSize
  discard enter.readUint(pos)
  check enter.readUint(pos) == core
  discard peer.event(keyboard, 4)

suite "wlr-layer-shell desktop surfaces":
  test "an assigned panel reserves only its output and closes when that output is removed":
    withHost(peer, host):
      peer.bindLayerHost(host)
      let primary = host.outputIds()[0]
      let second = host.addOutput(6, 5, x = 12, y = 3)
      peer.exchange(host)
      check peer.eventWord(2, 0) == second
      peer.bindGlobal(second, "wl_output", first, 3)
      peer.request(compositor, 0, [9'u32])
      peer.getLayer(9, 10, 2, outputId = first)
      peer.request(10, 0, [0'u32, 1])
      peer.request(10, 1, [top or left or right])
      peer.request(10, 2, [1'u32])
      peer.exchange(host)
      discard peer.event(first, 0)
      discard peer.event(first, 3)
      discard peer.event(first, 1)
      discard peer.event(first, 2)
      peer.mapLayer(host, 9, 10, 11, 12, 6, 1, blue)
      check peer.eventWord(9, 0) == first
      check host.compose(second).pixelAt(0, 0) == blue
      check host.compose(primary).pixelAt(0, 0) == 0

      peer.request(compositor, 0, [13'u32])
      peer.request(wmBase, 2, [14'u32, 13])
      peer.request(14, 1, [15'u32])
      peer.request(15, 11, [first])
      peer.request(13, 6)
      peer.exchange(host)
      peer.configureWindow(14, 15, 6, 5)
      peer.createBuffer(16, 17, 6, 5, green)
      peer.attach(13, 17)
      peer.exchange(host)
      discard peer.event(17, 0)
      check peer.eventWord(13, 0) == first
      check host.compose(second).pixelAt(0, 4) == green
      check host.compose(primary).pixelAt(0, 4) == 0

      peer.request(15, 12)
      peer.exchange(host)
      peer.configureWindow(14, 15, 0, 0)
      peer.request(13, 6)
      peer.request(15, 9)
      peer.exchange(host)
      peer.configureWindow(14, 15, 6, 4)
      peer.createBuffer(18, 19, 6, 4, red)
      peer.attach(13, 19)
      peer.exchange(host)
      discard peer.event(19, 0)
      check host.compose(second).pixelAt(0, 0) == blue
      check host.compose(second).pixelAt(0, 1) == red
      check host.compose(primary).pixelAt(0, 1) == 0

      host.removeOutput(second)
      peer.exchange(host)
      check peer.eventWord(9, 1) == first
      check peer.eventWord(13, 1) == first
      discard peer.event(10, 1) # The layer surface has closed.
      check peer.eventWord(2, 1) == second
      peer.configureWindow(14, 15, 12, 8)
      peer.request(10, 6, [0'u32]) # Requests to the closed role are ignored.
      peer.request(10, 7)
      peer.exchange(host)
      check peer.eventWord(1, 1) == 10
      check peer.peekHeader().isNone

  test "configure omitted sizes and center smaller buffers between opposite anchors":
    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 2, 0, 2, top or left or right)
      peer.request(9, 3, [1'u32, 2, 0, 1])
      peer.request(first, 6)
      peer.exchange(host)
      peer.request(9, 6, [peer.expectConfigure(9, 9, 2)])
      peer.createBuffer(10, 11, 7, 2, blue)
      peer.attach(first, 11)
      peer.exchange(host)
      discard peer.event(11, 0)
      let frame = host.compose()
      check frame.pixelAt(1, 1) == 0
      check frame.pixelAt(2, 1) == blue
      check frame.pixelAt(8, 2) == blue
      check frame.pixelAt(9, 2) == 0

      peer.request(manager, 1)
      peer.request(9, 1, [bottom or left or right])
      peer.exchange(host)
      check peer.eventWord(1, 1) == manager
      check host.compose().pixels == frame.pixels
      peer.request(first, 6)
      peer.exchange(host)
      check host.compose().pixelAt(2, 6) == blue
      host.setOutputMode(16, 9)
      peer.exchange(host)
      let serial = peer.expectConfigure(9, 13, 2)
      check host.compose().pixelAt(4, 7) == blue
      peer.request(9, 6, [serial])
      peer.createBuffer(12, 13, 13, 2, blue)
      peer.attach(first, 13)
      peer.exchange(host)
      discard peer.event(13, 0)
      check host.compose().pixelAt(1, 7) == blue
      check host.compose().pixelAt(0, 7) == 0

  test "keep background and bottom below windows and top and overlay above them":
    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 0, 12, 8, allEdges, minusOne)
      peer.mapLayer(host, first, 9, 10, 11, 12, 8, gray)
      peer.createLayer(12, 13, 1, 4, 2, top or left, minusOne)
      peer.mapLayer(host, 12, 13, 14, 15, 4, 2, red)
      peer.createWindow(16, 17, 18)
      peer.exchange(host)
      peer.configureWindow(17, 18, 0, 0)
      peer.createBuffer(19, 20, 4, 2, green)
      peer.attach(16, 20)
      peer.exchange(host)
      discard peer.event(20, 0)
      check host.compose().pixelAt(0, 0) == green
      check host.compose().pixelAt(5, 0) == gray

      peer.createLayer(21, 22, 2, 4, 2, top or left, minusOne)
      peer.mapLayer(host, 21, 22, 23, 24, 4, 2, blue)
      peer.createLayer(25, 26, 3, 4, 2, top or left, minusOne)
      peer.mapLayer(host, 25, 26, 27, 28, 4, 2, yellow)
      check host.compose().pixelAt(0, 0) == yellow
      peer.request(26, 8, [1'u32])
      peer.exchange(host)
      check host.compose().pixelAt(0, 0) == yellow
      peer.request(25, 6)
      peer.exchange(host)
      check host.compose().pixelAt(0, 0) == blue
      peer.request(22, 7)
      peer.exchange(host)
      check peer.eventWord(1, 1) == 22
      check host.compose().pixelAt(0, 0) == green

  test "reservation affects other clients and maximized windows until the panel unmaps":
    withHostPath(panel, host, layerSocket):
      panel.bindLayerHost(host)
      panel.createLayer(first, 9, 2, 12, 2, top or left or right, 2)
      panel.request(9, 3, [1'u32, 0, 0, 0])
      panel.mapLayer(host, first, 9, 10, 11, 12, 2, blue)
      check host.compose().pixelAt(0, 1) == blue

      let window = connectClient(layerSocket)
      defer:
        window.close()
      window.bindLayerHost(host)
      window.createWindow(first, 9, 10, maximize = true)
      window.exchange(host)
      window.configureWindow(9, 10, 12, 5)
      window.createBuffer(11, 12, 12, 5, green)
      window.attach(first, 12)
      window.exchange(host)
      discard window.event(12, 0)
      check host.compose().pixelAt(0, 2) == blue
      check host.compose().pixelAt(0, 3) == green

      panel.attach(first, 0)
      panel.exchange(host)
      check panel.peekHeader().isNone
      window.exchange(host)
      window.configureWindow(9, 10, 12, 8)
      window.createBuffer(13, 14, 12, 8, green)
      window.attach(first, 14)
      window.exchange(host)
      discard window.event(14, 0)
      check host.compose().pixelAt(0, 0) == green

      panel.request(9, 0, [12'u32, 2])
      panel.request(9, 1, [top or left or right])
      panel.request(first, 6)
      panel.exchange(host)
      check panel.expectConfigure(9, 12, 2) != 0

  test "corner reservation uses the version 5 edge and negative zones cover the output":
    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 2, 2, 2, top or left, 2)
      peer.request(9, 9, [left])
      peer.mapLayer(host, first, 9, 10, 11, 2, 2, blue)
      peer.createLayer(12, 13, 2, 2, 2, top or left)
      peer.mapLayer(host, 12, 13, 14, 15, 2, 2, red)
      peer.createLayer(16, 17, 0, 0, 0, allEdges, minusOne)
      peer.mapLayer(host, 16, 17, 18, 19, 12, 8, gray)
      let pixels = host.compose()
      check pixels.pixelAt(0, 0) == blue
      check pixels.pixelAt(2, 0) == red
      check pixels.pixelAt(0, 7) == gray

  test "a layer-owned xdg_popup uses the layer origin and is dismissed on unmap":
    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 2, 4, 2, top or left)
      peer.request(9, 3, [1'u32, 0, 0, 2])
      peer.mapLayer(host, first, 9, 10, 11, 4, 2, blue)
      peer.request(wmBase, 1, [12'u32])
      peer.request(12, 1, [2'u32, 2])
      peer.request(12, 2, [1'u32, 1, 1, 1])
      peer.request(12, 3, [8'u32])
      peer.request(12, 4, [8'u32])
      peer.request(compositor, 0, [13'u32])
      peer.request(wmBase, 2, [14'u32, 13])
      peer.request(14, 2, [15'u32, 0, 12])
      peer.request(9, 5, [15'u32])
      peer.request(13, 6)
      peer.exchange(host)
      peer.ackPopup(15, 14, 2, 2)
      peer.createBuffer(16, 17, 2, 2, yellow)
      peer.attach(13, 17)
      peer.exchange(host)
      discard peer.event(17, 0)
      check host.compose().pixelAt(4, 3) == yellow
      check host.compose().pixelAt(3, 2) == blue

      peer.attach(first, 0)
      peer.exchange(host)
      discard peer.event(15, 1)
      check host.compose().pixelAt(4, 3) == 0

  test "exclusive layers take keyboard focus and on-demand layers take it on click":
    withHost(peer, host):
      peer.bindLayerHost(host)
      const pointer = 8'u32
      const keyboard = 9'u32
      const window = 10'u32
      const panel = 15'u32
      peer.request(seat, 0, [pointer])
      peer.request(seat, 1, [keyboard])
      peer.createWindow(window, 11, 12)
      peer.exchange(host)
      peer.configureWindow(11, 12, 0, 0)
      peer.createBuffer(13, 14, 4, 4, green)
      peer.attach(window, 14)
      peer.exchange(host)
      discard peer.event(14, 0)

      peer.createLayer(panel, 16, 2, 3, 2, top or left)
      peer.mapLayer(host, panel, 16, 17, 18, 3, 2, blue)
      host.setupKeymap()
      host.sendInput(
        InputEvent(kind: pointerEnter, x: WireFixed(256), y: WireFixed(256))
      )
      host.sendInput(InputEvent(kind: keyboardEnter))
      peer.exchange(host)
      let keymap = peer.popMessage(1).get()
      keymap.closeFds()
      discard peer.event(pointer, 0)
      discard peer.event(12, 0)
      discard peer.event(11, 0)
      peer.expectKeyboardFocus(keyboard, window)

      peer.request(16, 4, [1'u32])
      peer.exchange(host)
      check peer.peekHeader().isNone
      peer.request(panel, 6)
      peer.exchange(host)
      discard peer.event(keyboard, 2)
      discard peer.event(12, 0)
      discard peer.event(11, 0)
      peer.expectKeyboardFocus(keyboard, panel)

      peer.request(16, 4, [2'u32])
      peer.request(panel, 6)
      peer.exchange(host)
      discard peer.event(keyboard, 2)
      discard peer.event(12, 0)
      discard peer.event(11, 0)
      peer.expectKeyboardFocus(keyboard, window)

      host.sendInput(InputEvent(kind: pointerButton, code: 272, state: 1))
      peer.exchange(host)
      discard peer.event(keyboard, 2)
      discard peer.event(12, 0)
      discard peer.event(11, 0)
      peer.expectKeyboardFocus(keyboard, panel)
      discard peer.event(pointer, 3)

  test "reject early buffers, invalid anchors and role destruction order":
    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 2, 4, 2, top or left)
      peer.createBuffer(10, 11, 4, 2, blue)
      peer.attach(first, 11)
      peer.exchange(host)
      peer.expectError(9, 0)

    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 2, 0, 2, top)
      peer.request(first, 6)
      peer.exchange(host)
      peer.expectError(9, 1)

    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 2, 4, 2, top or left, 2)
      peer.request(9, 9, [right])
      peer.request(first, 6)
      peer.exchange(host)
      peer.expectError(9, 4)

    withHost(peer, host):
      peer.bindLayerHost(host)
      peer.createLayer(first, 9, 2, 4, 2, top or left)
      peer.request(first, 0)
      peer.exchange(host)
      peer.expectError(first, 4)
