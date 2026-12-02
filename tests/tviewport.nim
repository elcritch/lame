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
import lame/private/rendering
import fixtures/localclient

const
  compositor = 3'u32
  shmId = 4'u32
  wmBase = 5'u32
  viewporter = 6'u32
  scaleManager = 7'u32
  seatId = 8'u32
  subcompositor = 9'u32
  core = 10'u32
  shell = 11'u32
  toplevel = 12'u32
  viewport = 13'u32
  scale = 14'u32
  pointerId = 15'u32
  pool = 16'u32
  buffer = 17'u32
  minusOne = high(uint32)
  fixedMinusOne = cast[uint32](-256'i32)

proc eventWord(peer: Transport, id: uint32, opcode: uint16): uint32 {.lameRaises.} =
  let bytes = peer.event(id, opcode)
  var pos = HeaderSize
  bytes.readUint(pos)

proc expectError(peer: Transport, id, code: uint32) {.lameRaises.} =
  let bytes = peer.event(1, 0)
  var pos = HeaderSize
  check bytes.readUint(pos) == id
  check bytes.readUint(pos) == code

func patternPixel(x, y: int): uint32 =
  0xff00_0000'u32 or uint32(y * 16 + x + 1)

proc createBuffer(peer: Transport) {.lameRaises.} =
  let (file, path) = createTempFile("lame-viewport-pixels-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var pixels = default(array[32, uint32])
  for y in 0 ..< 4:
    for x in 0 ..< 8:
      let value = patternPixel(x, y)
      littleEndian32(addr pixels[y * 8 + x], addr value)
  check file.writeBuffer(addr pixels[0], sizeof(pixels)) == sizeof(pixels)
  file.flushFile()
  peer.request(shmId, 0, [pool, uint32(sizeof(pixels))], [getFileHandle(file)])
  peer.request(pool, 0, [buffer, 0, 8, 4, 32, ShmArgb8888])

template withViewportRenderer(
    peer, display, backend, body: untyped
) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-viewport-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display =
      newDisplayServer(path, 8, 6, experimentalXdgShell = true, enableInput = true)
    defer:
      display.close()
    display.setRenderer(backend)
    display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
    let peer = connectClient(path)
    defer:
      peer.close()

    let globals = peer.discover(display)
    for (name, id, version) in [
      ("wl_compositor", compositor, 4'u32),
      ("wl_shm", shmId, 1'u32),
      ("xdg_wm_base", wmBase, 1'u32),
      ("wp_viewporter", viewporter, 1'u32),
      ("wp_fractional_scale_manager_v1", scaleManager, 1'u32),
      ("wl_seat", seatId, 1'u32),
      ("wl_subcompositor", subcompositor, 1'u32),
    ]:
      peer.bindGlobal(globalId(globals, name), name, id, version)
    peer.request(compositor, 0, [core])
    peer.request(wmBase, 2, [shell, core])
    peer.request(shell, 1, [toplevel])
    peer.request(viewporter, 1, [viewport, core])
    peer.request(scaleManager, 1, [scale, core])
    peer.request(seatId, 0, [pointerId])
    peer.request(core, 6)
    peer.exchange(display)

    discard peer.event(shmId, 0)
    discard peer.event(shmId, 0)
    discard peer.event(seatId, 0)
    check peer.eventWord(scale, 0) == 120
    discard peer.event(toplevel, 0)
    let serial = peer.eventWord(shell, 0)
    peer.request(shell, 4, [serial])
    peer.createBuffer()
    peer.exchange(display)
    check peer.peekHeader().isNone
    body

template withViewportClient(peer, display, body: untyped) {.untypedTemplate.} =
  withViewportRenderer(peer, display, Renderer()):
    body

proc attachAndCommit(peer: Transport, surfaceId: uint32) {.lameRaises.} =
  peer.request(surfaceId, 1, [buffer, 0, 0])
  peer.request(surfaceId, 6)

suite "Wayland viewporter and fractional scale":
  test "fractional viewports rasterize to pixels while input stays logical":
    withViewportClient(peer, display):
      display.setOutputMode(9, 6)
      display.setOutputScale(180)
      let geometry = display.outputGeometry()
      check geometry.logicalWidth == 6 and geometry.logicalHeight == 4
      peer.exchange(display)
      check peer.eventWord(scale, 0) == 180
      peer.request(viewport, 2, [4'u32, 2])
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      let frame = display.compose()
      check frame.width == 9 and frame.height == 6
      let columns = [0, 2, 3, 4, 6, 7]
      let rows = [0, 2, 3]
      for y in 0 ..< frame.height:
        for x in 0 ..< frame.width:
          let expected =
            if x < columns.len and y < rows.len:
              patternPixel(columns[x], rows[y])
            else:
              0'u32
          check frame.pixels[y * frame.width + x] == expected

      let pointer = geometry.logicalPointer(5'i32 * 256, 2'i32 * 256)
      display.sendInput(InputEvent(kind: pointerEnter, x: pointer.x, y: pointer.y))
      peer.exchange(display)
      let enter = peer.event(pointerId, 0)
      var pos = HeaderSize
      discard enter.readUint(pos)
      check enter.readUint(pos) == core
      check enter.readUint(pos) == 853
      check enter.readUint(pos) == 341
      let outside = geometry.logicalPointer(6'i32 * 256, 2'i32 * 256)
      display.sendInput(InputEvent(kind: pointerMotion, x: outside.x, y: outside.y))
      peer.exchange(display)
      discard peer.event(pointerId, 1)

  test "fractional crops follow buffer transform and scale and define pointer bounds":
    withViewportClient(peer, display):
      peer.request(viewport, 1, [48'u32, 288, 384, 640])
      peer.request(viewport, 2, [6'u32, 5])
      peer.request(core, 7, [1'u32]) # rotated 90 degrees
      peer.request(core, 8, [2'u32])
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)

      let frame = display.compose()
      let sourceColumns = [0, 1, 1, 2, 2, 3]
      for y in 0 ..< 5:
        for x in 0 ..< 6:
          check frame.pixels[y * frame.width + x] ==
            patternPixel(y + 2, 3 - sourceColumns[x])
        check frame.pixels[y * frame.width + 6] == 0
      check frame.pixels[5 * frame.width] == 0

      display.sendInput(
        InputEvent(kind: pointerEnter, x: WireFixed(5 * 256), y: WireFixed(4 * 256))
      )
      peer.exchange(display)
      let enter = peer.event(pointerId, 0)
      var pos = HeaderSize
      discard enter.readUint(pos)
      check enter.readUint(pos) == core
      check enter.readUint(pos) == 1280
      check enter.readUint(pos) == 1024
      display.sendInput(
        InputEvent(kind: pointerMotion, x: WireFixed(6 * 256), y: WireFixed(4 * 256))
      )
      peer.exchange(display)
      discard peer.event(pointerId, 1)

      let revision = display.sceneRevision()
      peer.request(
        viewport, 1, [fixedMinusOne, fixedMinusOne, fixedMinusOne, fixedMinusOne]
      )
      peer.request(viewport, 2, [3'u32, 2])
      peer.exchange(display)
      check display.sceneRevision() == revision
      check display.compose().pixels == frame.pixels
      peer.request(core, 6)
      peer.exchange(display)
      check display.sceneRevision() > revision
      let scaled = display.compose()
      check scaled.pixels[0] == patternPixel(2, 3)
      check scaled.pixels[1] == patternPixel(2, 2)
      check scaled.pixels[3] == 0

      peer.request(viewport, 0)
      peer.exchange(display)
      check peer.eventWord(1, 1) == viewport
      check display.compose().pixels[0] == patternPixel(2, 3)
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels[0] == patternPixel(0, 3)
      check display.compose().pixels[3 * frame.width + 1] == patternPixel(6, 1)

  test "a synchronized subsurface keeps committed crop and destination until its parent applies them":
    withViewportClient(peer, display):
      const child = 18'u32
      const childRole = 19'u32
      const childViewport = 20'u32
      peer.attachAndCommit(core)
      peer.request(compositor, 0, [child])
      peer.request(subcompositor, 1, [childRole, child, core])
      peer.request(childRole, 1, [3'u32, 1])
      peer.request(viewporter, 1, [childViewport, child])
      peer.request(childViewport, 1, [896'u32, 256, 512, 512])
      peer.attachAndCommit(child)
      peer.request(childViewport, 2, [1'u32, 1])
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check peer.peekHeader().isNone
      check display.compose().pixels[11] == patternPixel(3, 1)

      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.compose().pixels[11] == patternPixel(4, 1)
      check display.compose().pixels[12] == patternPixel(5, 1)
      check display.compose().pixels[19] == patternPixel(4, 2)

      peer.request(child, 6)
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels[11] == patternPixel(4, 2)
      check display.compose().pixels[12] == patternPixel(4, 1)
      check display.compose().pixels[19] == patternPixel(3, 2)

  test "null attachments ignore crop bounds and explicit destination removal restores its source size":
    withViewportClient(peer, display):
      peer.request(viewport, 1, [100_000'u32, 0, 256, 256])
      peer.request(viewport, 2, [1'u32, 1])
      peer.request(core, 6) # no buffer to validate the source against
      peer.exchange(display)
      check peer.peekHeader().isNone
      check display.compose().pixels[0] == 0
      peer.request(viewport, 1, [512'u32, 256, 512, 512])
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.compose().pixels[0] == patternPixel(3, 2)
      check display.compose().pixels[1] == 0
      peer.request(viewport, 2, [minusOne, minusOne])
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels[0] == patternPixel(2, 1)
      check display.compose().pixels[1] == patternPixel(3, 1)
      check display.compose().pixels[2] == 0

  test "viewport errors distinguish bad requests from invalid committed buffer coordinates":
    for (source, destination, bufferScale, error) in [
      ([fixedMinusOne, 0'u32, 256, 256], [1'u32, 1], 1'u32, 0'u32),
      ([0'u32, 0, 256, 256], [minusOne, 2'u32], 1'u32, 0'u32),
      ([0'u32, 0, 128, 256], [minusOne, minusOne], 1'u32, 1'u32),
      ([0'u32, 0, 1280, 256], [1'u32, 1], 2'u32, 2'u32),
      ([uint32(high(int32)), 0'u32, uint32(high(int32)), 256], [1'u32, 1], 1'u32, 2'u32),
    ]:
      withViewportClient(peer, display):
        peer.request(viewport, 1, source)
        peer.request(viewport, 2, destination)
        peer.request(core, 8, [bufferScale])
        peer.attachAndCommit(core)
        peer.exchange(display)
        peer.expectError(viewport, error)
        check display.clientCount == 0

  test "managers reject duplicate per-surface objects":
    for manager in [viewporter, scaleManager]:
      withViewportClient(peer, display):
        peer.request(manager, 1, [18'u32, core])
        peer.exchange(display)
        peer.expectError(manager, 0)

  test "managers can retire before their children and children can survive surface ID reuse":
    withViewportClient(peer, display):
      peer.request(viewporter, 0)
      peer.request(scale, 0)
      peer.exchange(display)
      check peer.eventWord(1, 1) == viewporter
      check peer.eventWord(1, 1) == scale
      peer.request(scaleManager, 1, [scale, core])
        # replacement reports preferred scale again
      peer.request(scaleManager, 0)
      peer.exchange(display)
      check peer.eventWord(scale, 0) == 120
      check peer.eventWord(1, 1) == scaleManager
      peer.request(toplevel, 0)
      peer.request(shell, 0)
      peer.request(core, 0)
      peer.exchange(display)
      for id in [toplevel, shell, core]:
        check peer.eventWord(1, 1) == id
      peer.request(compositor, 0, [core])
      peer.request(scale, 0)
      peer.exchange(display)
      check peer.eventWord(1, 1) == scale
      peer.request(viewport, 2, [1'u32, 1])
      peer.exchange(display)
      peer.expectError(viewport, 3)

type UploadTrace = object
  uploads, updates: int
  rect: Rect
  pixels: array[32, uint32]
  rejectUpdate: bool

proc traceUpload(context: pointer, pixels: ptr uint32, width, height: int32): pointer =
  let trace = cast[ptr UploadTrace](context)
  let source = cast[ptr UncheckedArray[uint32]](pixels)
  inc trace.uploads
  for i in 0 ..< int(width * height):
    trace.pixels[i] = source[i]
  context

proc traceUpdate(
    context, image: pointer, pixels: ptr uint32, x, y, width, height: int32
): bool =
  let trace = cast[ptr UploadTrace](context)
  let source = cast[ptr UncheckedArray[uint32]](pixels)
  inc trace.updates
  trace.rect = Rect(x: x, y: y, width: width, height: height)
  if trace.rejectUpdate:
    return false
  for row in 0 ..< int(height):
    for col in 0 ..< int(width):
      trace.pixels[(int(y) + row) * 8 + int(x) + col] = source[row * int(width) + col]
  true

proc traceDelete(context, image: pointer) =
  discard

suite "Wayland surface damage":
  test "SHM updates reuse the surface texture across buffers and fall back for geometry":
    var trace = default(UploadTrace)
    let renderer = Renderer(
      context: addr trace, upload: traceUpload, update: traceUpdate, delete: traceDelete
    )
    withViewportRenderer(peer, display, renderer):
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check trace.uploads == 1 and trace.updates == 0

      let (file, path) = createTempFile("lame-shm-update-", "")
      defer:
        file.close()
        removeFile(path)
      let fd = getFileHandle(file)
      var storage = default(array[32, uint32])
      let blue = 0xff00_00ff'u32
      for i in 0 ..< storage.len:
        let x = i mod 8
        let y = i div 8
        let pixel =
          if x < 2 and y >= 1 and y < 3:
            blue
          else:
            patternPixel(x, y)
        littleEndian32(addr storage[i], addr pixel)
      require file.writeBuffer(addr storage[0], sizeof(storage)) == sizeof(storage)
      file.flushFile()
      const newPool = 18'u32
      const newBuffer = 19'u32
      peer.request(shmId, 0, [newPool, uint32(sizeof(storage))], [fd])
      peer.request(newPool, 0, [newBuffer, 0, 8, 4, 32, ShmArgb8888])
      peer.request(core, 2, [minusOne, 1, 2, 2])
      peer.request(core, 9, [1'u32, 1, 1, 2])
      peer.request(core, 1, [newBuffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(newBuffer, 0)
      check trace.uploads == 1 and trace.updates == 1
      check trace.rect == Rect(y: 1, width: 2, height: 2)
      check trace.pixels[7] == patternPixel(7, 0)
      check trace.pixels[8] == blue and trace.pixels[17] == blue
      check trace.pixels[18] == patternPixel(2, 2)

      peer.request(core, 9, [32'u32, 20, 1, 1])
      peer.request(core, 1, [newBuffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(newBuffer, 0)
      check trace.uploads == 1 and trace.updates == 1

      trace.rejectUpdate = true
      peer.request(core, 9, [0'u32, 2, 2, 1])
      peer.request(core, 1, [newBuffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(newBuffer, 0)
      check trace.uploads == 2 and trace.updates == 2

      trace.rejectUpdate = false
      discard display.takeSceneDamage()
      peer.request(core, 7, [1'u32])
      peer.request(core, 9, [0'u32, 1, 2, 2])
      peer.request(core, 1, [newBuffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(newBuffer, 0)
      check trace.uploads == 3 and trace.updates == 2
      check display.takeSceneDamage() == Rect(width: 8, height: 6)

  test "surface and buffer damage are combined and consumed on commit":
    withViewportClient(peer, display):
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.takeSceneDamage() == Rect(width: 8, height: 6)

      peer.request(core, 2, [cast[uint32](-1'i32), 1'u32, 3, 2])
      peer.request(core, 9, [3'u32, 2, 2, 1])
      peer.request(core, 9, [7'u32, 3, 1, 0])
      peer.exchange(display)
      check display.takeSceneDamage() == Rect()

      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.takeSceneDamage() == Rect(y: 1, width: 5, height: 2)

      peer.request(core, 6)
      peer.exchange(display)
      check display.takeSceneDamage() == Rect()
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.takeSceneDamage() == Rect(width: 8, height: 4)

  test "buffer damage follows transform and scale with outward rounding":
    withViewportClient(peer, display):
      peer.request(core, 7, [1'u32])
      peer.request(core, 8, [2'u32])
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      discard display.takeSceneDamage()

      peer.request(core, 9, [2'u32, 0, 3, 1])
      peer.attachAndCommit(core)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.takeSceneDamage() == Rect(x: 1, y: 1, width: 1, height: 2)

      peer.request(core, 7, [0'u32])
      peer.request(core, 9, [2'u32, 0, 1, 1])
      peer.request(core, 6)
      peer.exchange(display)
      check display.takeSceneDamage() == Rect(width: 8, height: 6)

  test "synchronized subsurface damage reaches the output with its parent commit":
    withViewportClient(peer, display):
      const child = 18'u32
      const childRole = 19'u32
      peer.attachAndCommit(core)
      peer.request(compositor, 0, [child])
      peer.request(subcompositor, 1, [childRole, child, core])
      peer.request(childRole, 1, [2'u32, 1])
      peer.attachAndCommit(child)
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      discard peer.event(buffer, 0)
      discard display.takeSceneDamage()

      peer.request(child, 9, [0'u32, 0, 1, 1])
      peer.attachAndCommit(child)
      peer.request(child, 2, [2'u32, 1, 1, 1])
      peer.request(child, 6)
      peer.exchange(display)
      check display.takeSceneDamage() == Rect()

      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.takeSceneDamage() == Rect(x: 2, y: 1, width: 3, height: 2)
