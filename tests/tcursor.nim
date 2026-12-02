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
import lame/private/[outputgeometry, rendering, scene]
import fixtures/localclient

const
  compositor = 3'u32
  shmId = 4'u32
  wmBase = 5'u32
  seat = 6'u32
  manager = 7'u32
  core = 8'u32
  shell = 9'u32
  toplevel = 10'u32
  pointerId = 11'u32
  device = 12'u32
  pool = 13'u32
  buffer = 14'u32
  arrow = 0xff00_0080'u32
  textLeft = 0xff40_4040'u32
  textRight = 0x8080_0000'u32
  allResize = 0xff00_7000'u32
  window = 0xff40_2050'u32

proc eventWord(peer: Transport, id: uint32, opcode: uint16): uint32 {.lameRaises.} =
  let event = peer.event(id, opcode)
  var pos = HeaderSize
  event.readUint(pos)

proc fakeTheme(): CursorTheme =
  result = default(CursorTheme)
  result[0] = CursorImage(frame: ShmFrame(width: 1, height: 1, pixels: @[arrow]))
  result[8] = CursorImage(
    frame: ShmFrame(width: 2, height: 1, pixels: @[textLeft, textRight]), hotspotX: 1
  )
  result[35] = CursorImage(frame: ShmFrame(width: 1, height: 1, pixels: @[allResize]))

type CursorDraw = object
  x, y, width, height: int64
  draws, deletes: int

proc uploadCursor(context: pointer, pixels: ptr uint32, width, height: int32): pointer =
  context

proc deleteCursor(context, image: pointer) =
  inc cast[ptr CursorDraw](context).deletes

proc drawCursor(
    context, image: pointer,
    x, y, width, height: int64,
    scale, transform: int32,
    source: TextureRegion,
    opacity: uint32,
) =
  let draw = cast[ptr CursorDraw](context)
  draw.x = x
  draw.y = y
  draw.width = width
  draw.height = height
  inc draw.draws

template withHost(peer, host, body: untyped) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-cursor-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let host =
      newDisplayServer(path, 8, 8, experimentalXdgShell = true, enableInput = true)
    defer:
      host.close()
    host.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
    let peer = connectClient(path)
    defer:
      peer.close()
    body

template withCursorClient(
    peer, host, version, forwarded, body: untyped
) {.untypedTemplate.} =
  withHost(peer, host):
    if forwarded:
      host.enableCursorForwarding(2)
    else:
      host.setCursorTheme(fakeTheme())
    let globals = peer.discover(host)
    for (name, id, boundVersion) in [
      ("wl_compositor", compositor, 4'u32),
      ("wl_shm", shmId, 1'u32),
      ("xdg_wm_base", wmBase, 1'u32),
      ("wl_seat", seat, 3'u32),
      ("wp_cursor_shape_manager_v1", manager, version),
    ]:
      peer.bindGlobal(globalId(globals, name), name, id, boundVersion)
    peer.request(compositor, 0, [core])
    peer.request(wmBase, 2, [shell, core])
    peer.request(shell, 1, [toplevel])
    peer.request(seat, 0, [pointerId])
    peer.request(manager, 1, [device, pointerId])
    peer.request(core, 6)
    peer.exchange(host)
    discard peer.event(shmId, 0)
    discard peer.event(shmId, 0)
    discard peer.event(seat, 0)
    discard peer.event(seat, 1)
    discard peer.event(toplevel, 0)
    peer.request(shell, 4, [peer.eventWord(shell, 0)])
    let (file, filename) = createTempFile("lame-cursor-buffer-", ".bin")
    defer:
      file.close()
    removeFile(filename)
    var pixels = default(array[16, uint32])
    var pixel = window
    for i in 0 ..< pixels.len:
      littleEndian32(addr pixels[i], addr pixel)
    check file.writeBuffer(addr pixels[0], sizeof(pixels)) == sizeof(pixels)
    file.flushFile()
    peer.request(shmId, 0, [pool, 64], [getFileHandle(file)])
    peer.request(pool, 0, [buffer, 0, 4, 4, 16, ShmArgb8888])
    peer.request(core, 1, [buffer, 0, 0])
    peer.request(core, 6)
    peer.exchange(host)
    discard peer.event(buffer, 0)
    check peer.peekHeader().isNone
    body

proc enter(peer: Transport, host: DisplayServer, x, y: int32): uint32 {.lameRaises.} =
  host.sendInput(
    InputEvent(kind: pointerEnter, x: WireFixed(x * 256), y: WireFixed(y * 256))
  )
  peer.exchange(host)
  peer.eventWord(pointerId, 0)

suite "Wayland cursor shape":
  test "replacing an uploaded theme and closing a live display release its textures":
    var first = CursorDraw()
    var second = CursorDraw()
    withHost(peer, host):
      host.setRenderer(
        Renderer(context: addr first, upload: uploadCursor, delete: deleteCursor)
      )
      host.setCursorTheme(fakeTheme())
      host.setRenderer(
        Renderer(context: addr second, upload: uploadCursor, delete: deleteCursor)
      )
      check first.deletes == 3
      host.setCursorTheme(fakeTheme())
      check second.deletes == 0
      host.close()
      check second.deletes == 3
      host.close()
      check first.deletes == 3 and second.deletes == 3
      check host.clientCount == 0

  test "the texture backend draws the themed cursor at its hotspot":
    var draw = CursorDraw()
    let geometry = initOutputGeometry(8, 8, 60_000, OutputScaleUnit)
    let output = DisplayOutput(geometry: geometry, active: true)
    let scene = Scene(
      output: geometry,
      renderer: Renderer(
        context: addr draw, upload: uploadCursor, delete: deleteCursor, draw: drawCursor
      ),
    )
    scene.installCursorTheme(fakeTheme())
    scene.moveCursor(1, 2, true)
    scene.setCursorShape(9)
    scene.drawTextures(output)
    check draw.draws == 1
    check draw.x == 0 and draw.y == 2
    check draw.width == 2 and draw.height == 1
    scene.setCursorSurface(nil, nil, 0, 0, 0, 0)
    scene.drawTextures(output)
    check draw.draws == 1

  test "fractional cursor geometry matches the CPU and texture backends":
    let geometry = initOutputGeometry(9, 6, 60_000, 180)
    let output = DisplayOutput(geometry: geometry, active: true)
    let cpuScene = Scene(output: geometry)
    cpuScene.installCursorTheme(fakeTheme())
    cpuScene.moveCursor(1, 2, true)
    cpuScene.setCursorShape(9)
    let overlay = cpuScene.composeCursor(output)
    check overlay.x == 0 and overlay.y == 3
    check overlay.frame.width == 3 and overlay.frame.height == 2
    check overlay.frame.pixels ==
      @[textLeft, textRight, textRight, textLeft, textRight, textRight]
    let composed = cpuScene.compose(output, includeCursor = true)
    check composed.pixels[27] == textLeft
    check composed.pixels[28] == textRight

    var draw = CursorDraw()
    let textureScene = Scene(
      output: geometry,
      renderer: Renderer(
        context: addr draw, upload: uploadCursor, delete: deleteCursor, draw: drawCursor
      ),
    )
    textureScene.installCursorTheme(fakeTheme())
    textureScene.moveCursor(1, 2, true)
    textureScene.setCursorShape(9)
    textureScene.drawTextures(output)
    check draw.draws == 1
    check draw.x == overlay.x and draw.y == overlay.y
    check draw.width == overlay.frame.width and draw.height == overlay.frame.height

  test "an empty theme keeps the native cursor and omits the shape manager":
    withHost(peer, host):
      host.setCursorTheme(default(CursorTheme))
      check host.usesNativeCursor()
      check "wp_cursor_shape_manager_v1" notin peer.discover(host)

  test "the latest pointer-enter serial selects a themed bitmap with its hotspot":
    withCursorClient(peer, host, 2'u32, false):
      let serial = peer.enter(host, 2, 1)
      check host.composeCursor().frame.pixels == @[arrow]
      let revision = host.cursorRevision()
      peer.request(device, 1, [serial + 1'u32, 9])
      peer.exchange(host)
      check host.cursorRevision() == revision

      peer.request(manager, 0)
      peer.request(device, 1, [serial, 9])
      peer.exchange(host)
      check peer.eventWord(1, 1) == manager
      let overlay = host.composeCursor()
      check overlay.x == 1 and overlay.y == 1
      check overlay.frame.pixels == @[textLeft, textRight]
      check host.cursorRevision() > revision
      check host.compose().pixels[9] == window
      check not host.usesNativeCursor()

      host.sendInput(InputEvent(kind: pointerMotion, x: WireFixed(0), y: WireFixed(0)))
      peer.exchange(host)
      discard peer.event(pointerId, 2)
      check host.composeCursor().frame.pixels == @[textRight]
      peer.request(device, 1, [serial, 36])
      peer.exchange(host)
      check host.composeCursor().frame.pixels == @[allResize]
      peer.request(device, 0)
      peer.exchange(host)
      check peer.eventWord(1, 1) == device
      check host.composeCursor().frame.pixels == @[allResize]

      host.sendInput(InputEvent(kind: pointerLeave))
      peer.exchange(host)
      discard peer.event(pointerId, 1)
      check host.composeCursor().frame.pixels.len == 0
      discard peer.enter(host, 2, 1)
      check host.composeCursor().frame.pixels == @[arrow]

  test "a version 1 device rejects a version 2 shape":
    withCursorClient(peer, host, 1'u32, false):
      let serial = peer.enter(host, 2, 1)
      peer.request(device, 1, [serial, 35])
      peer.exchange(host)
      let error = peer.event(1, 0)
      var pos = HeaderSize
      check error.readUint(pos) == device
      check error.readUint(pos) == 1
      check host.clientCount == 0

  test "old devices stay inert after release and pointer object reuse":
    withCursorClient(peer, host, 2'u32, false):
      let serial = peer.enter(host, 2, 1)
      peer.request(pointerId, 1)
      peer.exchange(host)
      check peer.eventWord(1, 1) == pointerId
      peer.request(seat, 0, [pointerId])
      peer.request(device, 1, [serial, 9])
      peer.exchange(host)
      check peer.eventWord(pointerId, 0) == serial
      check host.composeCursor().frame.pixels == @[arrow]

  test "a shape device becomes inert when its pointer capability is removed":
    withCursorClient(peer, host, 2'u32, false):
      let serial = peer.enter(host, 2, 1)
      peer.request(device, 1, [serial, 9])
      peer.exchange(host)
      check host.composeCursor().frame.pixels == @[textLeft, textRight]
      host.sendInput(InputEvent(kind: seatCapabilities))
      peer.exchange(host)
      discard peer.event(pointerId, 1)
      discard peer.event(seat, 0)
      check host.composeCursor().frame.pixels.len == 0
      peer.request(device, 1, [serial, 0])
      peer.exchange(host)
      check peer.peekHeader().isNone
      check host.clientCount == 1

  test "themed, surface and hidden cursors replace each other":
    withCursorClient(peer, host, 2'u32, false):
      let serial = peer.enter(host, 2, 1)
      const image = 15'u32
      const callback = 16'u32
      peer.request(compositor, 0, [image])
      peer.request(pointerId, 0, [serial, image, 1, 0])
      peer.exchange(host)
      check host.composeCursor().frame.pixels.len == 0
      check not host.usesNativeCursor()
      peer.request(image, 8, [2'u32])
      peer.request(image, 1, [buffer, 1, 0])
      peer.request(image, 3, [callback])
      peer.request(image, 6)
      peer.exchange(host)
      discard peer.event(buffer, 0)
      check host.hasPendingFrames()
      host.repaint(44)
      peer.exchange(host)
      check peer.eventWord(callback, 0) == 44
      check peer.eventWord(1, 1) == callback
      let overlay = host.composeCursor()
      check overlay.x == 2 and overlay.y == 1
      check overlay.frame.width == 2 and overlay.frame.height == 2
      check overlay.frame.pixels == @[window, window, window, window]
      peer.request(device, 1, [serial, 9])
      peer.request(image, 0)
      peer.exchange(host)
      check peer.eventWord(1, 1) == image
      check host.composeCursor().frame.pixels == @[textLeft, textRight]
      peer.request(pointerId, 0, [serial, 0, 0, 0])
      peer.exchange(host)
      check host.composeCursor().frame.pixels.len == 0
      check not host.usesNativeCursor()
      peer.request(device, 1, [serial, 1])
      peer.exchange(host)
      check host.composeCursor().frame.pixels == @[arrow]

  test "a nested host selects named shapes and composites client cursor surfaces":
    withCursorClient(peer, host, 2'u32, true):
      let serial = peer.enter(host, 2, 1)
      check host.cursorShape() == 1
      peer.request(device, 1, [serial, 9])
      peer.exchange(host)
      check host.cursorShape() == 9
      check host.usesNativeCursor()

      const image = 15'u32
      peer.request(compositor, 0, [image])
      peer.request(pointerId, 0, [serial, image, 0, 0])
      peer.request(image, 1, [buffer, 0, 0])
      peer.request(image, 6)
      peer.exchange(host)
      discard peer.event(buffer, 0)
      check host.cursorShape() == 0
      check not host.usesNativeCursor()
      check host.compose().pixels[13] == 0
      check host.compose(includeCursor = true).pixels[13] == window

      peer.request(pointerId, 0, [serial, 0, 0, 0])
      peer.exchange(host)
      check host.cursorShape() == 0
      check host.compose(includeCursor = true).pixels[13] == 0
