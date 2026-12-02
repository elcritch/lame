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
  sourceManagerName = "ext_output_image_capture_source_manager_v1"
  copyManagerName = "ext_image_copy_capture_manager_v1"
  lockManagerName = "ext_session_lock_manager_v1"
  shmId = 3'u32
  outputId = 4'u32
  sourceManager = 5'u32
  copyManager = 6'u32
  sourceId = 7'u32
  sessionId = 8'u32
  poolId = 9'u32
  bufferId = 10'u32
  frameId = 11'u32
  width = 4'u32
  height = 2'u32
  pitch = width * 4 + 4
  offset = 4'u32
  fill = 0xffaa_9999'u32
  arrow = 0xff11_2233'u32
  background = 0xff00_ff00'u32
  sample = PresentationSample(seconds: 0x3_0000_0002'u64, nanoseconds: 123_456)

proc connectPrivate(host: DisplayServer, locker = false): Transport {.lameRaises.} =
  var pair = default(array[2, cint])
  check socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
  if locker:
    host.attachSessionLocker(pair[0])
  else:
    host.attachOutputCapturePeer(pair[0])
  newTransport(pair[1])

proc expectWords(
    peer: Transport, id: uint32, opcode: uint16, expected: openArray[uint32]
) {.lameRaises.} =
  let bytes = peer.event(id, opcode)
  var pos = HeaderSize
  for word in expected:
    check bytes.readUint(pos) == word
  check pos == bytes.len

proc expectReady(peer: Transport, frame: uint32) {.lameRaises.} =
  peer.expectWords(frame, 0, [0'u32])
  peer.expectWords(frame, 1, [0'u32, 0, width, height])
  peer.expectWords(frame, 2, [3'u32, 2, sample.nanoseconds])
  discard peer.event(frame, 3)

proc setupCapture(
    peer: Transport, host: DisplayServer, globals: Table[string, uint32]
) {.lameRaises.} =
  for (name, id) in [
    ("wl_shm", shmId),
    ("wl_output", outputId),
    (sourceManagerName, sourceManager),
    (copyManagerName, copyManager),
  ]:
    peer.bindGlobal(globals.globalId(name), name, id)
  peer.request(sourceManager, 0, [sourceId, outputId])
  peer.exchange(host)
  discard peer.event(shmId, 0)
  discard peer.event(shmId, 0)
  discard peer.event(outputId, 0)
  discard peer.event(outputId, 1)

proc startSession(
    peer: Transport,
    host: DisplayServer,
    session: uint32,
    cursor = false,
    source = sourceId,
) {.lameRaises.} =
  peer.request(copyManager, 0, [session, source, uint32(cursor)])
  peer.exchange(host)
  peer.expectWords(session, 0, [width, height])
  peer.expectWords(session, 1, [ShmXrgb8888])
  peer.expectWords(session, 1, [ShmArgb8888])
  discard peer.event(session, 4)

proc newDestination(): File {.lameRaises.} =
  let (file, path) = createTempFile("lame-output-copy-", "")
  removeFile(path)
  var pixels = default(array[int((offset + pitch * height) div 4), uint32])
  var pixel = fill
  for i in 0 ..< pixels.len:
    littleEndian32(addr pixels[i], addr pixel)
  check file.writeBuffer(addr pixels[0], sizeof(pixels)) == sizeof(pixels)
  file.flushFile()
  file

proc readPixel(file: File, position: uint32): uint32 =
  var raw = 0'u32
  check pread(getFileHandle(file), addr raw, 4, Off(position)) == 4
  result = 0
  littleEndian32(addr result, addr raw)

proc startCopy(
    peer: Transport,
    host: DisplayServer,
    file: File,
    session, pool, buffer, frame: uint32,
    bufferWidth = width,
) {.lameRaises.} =
  peer.request(shmId, 0, [pool, offset + pitch * height], [getFileHandle(file)])
  peer.request(pool, 0, [buffer, offset, bufferWidth, height, pitch, ShmArgb8888])
  peer.request(pool, 1)
  peer.request(session, 0, [frame])
  peer.request(frame, 1, [buffer])
  peer.request(buffer, 0) # The frame retains the buffer and its retired pool.
  peer.request(frame, 2, [0'u32, 0, bufferWidth, height])
  peer.request(frame, 3)
  peer.exchange(host)
  peer.expectWords(1, 1, [pool])
  peer.expectWords(1, 1, [buffer])

proc mapBackground(peer: Transport, host: DisplayServer) {.lameRaises.} =
  let globals = peer.discover(host)
  for (name, id) in [
    ("wl_compositor", 3'u32),
    ("xdg_wm_base", 4'u32),
    ("wp_single_pixel_buffer_manager_v1", 5'u32),
    ("wp_viewporter", 6'u32),
  ]:
    peer.bindGlobal(globals.globalId(name), name, id)
  peer.request(3, 0, [7'u32])
  peer.request(4, 2, [8'u32, 7])
  peer.request(8, 1, [9'u32])
  peer.request(7, 6)
  peer.exchange(host)
  discard peer.event(9, 0)
  let configure = peer.event(8, 0)
  var pos = HeaderSize
  peer.request(8, 4, [configure.readUint(pos)])
  peer.request(5, 1, [10'u32, 0, high(uint32), 0, high(uint32)])
  peer.request(6, 1, [11'u32, 7])
  peer.request(11, 2, [width, height])
  peer.request(7, 1, [10'u32, 0, 0])
  peer.request(7, 6)
  peer.exchange(host)
  discard peer.event(10, 0)

template withCapture(host, peer, path, body: untyped) {.untypedTemplate.} =
  block:
    let directory = createTempDir("lame-capture-", "")
    defer:
      removeDir(directory)
    let path = directory / "display"
    let host = newDisplayServer(
      path, int(width), int(height), experimentalXdgShell = true, enableInput = true
    )
    defer:
      host.close()
    var theme = default(CursorTheme)
    theme[0] = CursorImage(frame: ShmFrame(width: 1, height: 1, pixels: @[arrow]))
    host.setCursorTheme(theme)
    host.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
    host.sendInput(InputEvent(kind: pointerEnter, x: WireFixed(256), y: WireFixed(256)))
    host.setOutputCaptureAvailable(true)
    let peer = host.connectPrivate()
    defer:
      peer.close()
    let trustedGlobals {.inject.} = peer.discover(host)
    peer.setupCapture(host, trustedGlobals)
    body

suite "Private output image capture":
  test "public peers cannot discover or bind either capture manager":
    withCapture(host, peer, path):
      for name in [sourceManagerName, copyManagerName]:
        let public = connectClient(path)
        defer:
          public.close()
        let globals = public.discover(host)
        check sourceManagerName notin globals
        check copyManagerName notin globals
        public.bindGlobal(trustedGlobals.globalId(name), name, 3)
        public.exchange(host)
        let error = public.event(1, 0)
        var pos = HeaderSize
        check error.readUint(pos) == 2
        check error.readUint(pos) == 0

  test "copies exact software frames and optional cursor with the realized timestamp":
    withCapture(host, peer, path):
      let window = connectClient(path)
      defer:
        window.close()
      window.mapBackground(host)
      peer.startSession(host, sessionId)
      let withoutCursor = newDestination()
      defer:
        withoutCursor.close()
      peer.startCopy(host, withoutCursor, sessionId, poolId, bufferId, frameId)
      let submitted = host.prepareOutputCapture()
      check submitted.captures()
      check not submitted.captures(true)
      let desktop = host.compose()
      check withoutCursor.readPixel(offset) == fill
      peer.startSession(host, 12, cursor = true)
      let withCursor = newDestination()
      defer:
        withCursor.close()
      peer.startCopy(host, withCursor, 12, 13, 14, 15)
      host.finishOutputCapture(submitted, sample, withoutCursor = desktop)
      peer.exchange(host)
      peer.expectReady(frameId)
      check peer.peekHeader().isNone
      check withCursor.readPixel(offset + pitch + 4) == fill
      let submittedWithCursor = host.prepareOutputCapture()
      check not submittedWithCursor.captures()
      check submittedWithCursor.captures(true)
      host.finishOutputCapture(
        submittedWithCursor, sample, withCursor = host.compose(true)
      )
      peer.exchange(host)
      peer.expectReady(15)
      check peer.peekHeader().isNone
      check not host.prepareOutputCapture().captures(true)
      for y in 0'u32 ..< height:
        for x in 0'u32 ..< width:
          check withoutCursor.readPixel(offset + y * pitch + x * 4) == background
          let expected = if x == 1 and y == 1: arrow else: background
          check withCursor.readPixel(offset + y * pitch + x * 4) == expected
        check withoutCursor.readPixel(offset + y * pitch + width * 4) == fill
        check withCursor.readPixel(offset + y * pitch + width * 4) == fill
      check withoutCursor.readPixel(0) == fill
      check withCursor.readPixel(0) == fill

  test "mode change, output loss, and session lock revoke pending captures":
    for invalidation in 0 .. 2:
      withCapture(host, peer, path):
        peer.startSession(host, sessionId)
        let file = newDestination()
        defer:
          file.close()
        peer.startCopy(host, file, sessionId, poolId, bufferId, frameId)
        let stale = host.prepareOutputCapture()
        let desktop = host.compose()
        let lock = host.connectPrivate(locker = true)
        defer:
          lock.close()
        case invalidation
        of 0:
          host.setOutputMode(int(width), int(height), refreshMilliHz = 75_000)
          peer.exchange(host)
        of 1:
          host.setOutputCaptureAvailable(false)
          host.setOutputCaptureAvailable(true)
          peer.exchange(host)
        else:
          let globals = lock.discover(host)
          lock.bindGlobal(globals.globalId(lockManagerName), lockManagerName, 3)
          lock.request(3, 1, [4'u32])
          lock.exchange(host)
          check host.sessionLocked()
          lock.request(4, 0) # Cancel the pending lock before acknowledgment.
          lock.exchange(host)
          check not host.sessionLocked()
          peer.exchange(host)
        peer.expectWords(frameId, 4, [2'u32])
        discard peer.event(sessionId, 5)
        if invalidation == 0:
          discard peer.event(outputId, 1)
        host.finishOutputCapture(stale, sample, withoutCursor = desktop)
        peer.exchange(host)
        check peer.peekHeader().isNone
        check file.readPixel(offset) == fill
        check not host.prepareOutputCapture().captures()

  test "scaled outputs retain distinct capture requests and physical buffer sizes":
    withCapture(host, peer, path):
      let first = host.outputIds()[0]
      let second = host.addOutput(int(width), int(height), 4, 0, scale = 240)
      host.setOutputCaptureAvailable(second, true)
      peer.exchange(host)
      discard peer.event(2, 0)
      peer.startSession(host, sessionId)
      let firstFile = newDestination()
      let secondFile = newDestination()
      defer:
        firstFile.close()
        secondFile.close()
      peer.startCopy(host, firstFile, sessionId, poolId, bufferId, frameId)
      peer.bindGlobal(second, "wl_output", 12)
      peer.request(sourceManager, 0, [13'u32, 12])
      peer.exchange(host)
      discard peer.event(12, 0)
      discard peer.event(12, 1)
      peer.startSession(host, 14, source = 13)
      peer.startCopy(host, secondFile, 14, 15, 16, 17)
      let primary = host.prepareOutputCapture(first)
      let secondary = host.prepareOutputCapture(second)
      check primary.captures()
      check secondary.captures()
      host.removeOutput(first)
      peer.exchange(host)
      peer.expectWords(frameId, 4, [2'u32])
      discard peer.event(sessionId, 5)
      discard peer.event(2, 1)
      host.finishOutputCapture(primary, sample)
      let pixels = ShmFrame(
        width: int(width),
        height: int(height),
        pixels: @[arrow, fill, fill, fill, fill, fill, fill, fill],
      )
      host.finishOutputCapture(secondary, sample, withoutCursor = pixels)
      peer.exchange(host)
      peer.expectReady(17)
      check firstFile.readPixel(offset) == fill
      check secondFile.readPixel(offset) == arrow

  test "mismatched and truncated shared memory fail without a ready event":
    withCapture(host, peer, path):
      peer.startSession(host, sessionId)
      let file = newDestination()
      defer:
        file.close()
      peer.startCopy(
        host, file, sessionId, poolId, bufferId, frameId, bufferWidth = width - 1
      )
      peer.expectWords(frameId, 4, [1'u32])
      check not host.prepareOutputCapture().captures()
      peer.request(frameId, 0)
      peer.exchange(host)
      peer.expectWords(1, 1, [frameId])
      peer.startCopy(host, file, sessionId, poolId, bufferId, frameId)
      let submitted = host.prepareOutputCapture()
      check ftruncate(getFileHandle(file), Off(0)) == 0
      host.finishOutputCapture(submitted, sample, withoutCursor = host.compose())
      peer.exchange(host)
      peer.expectWords(frameId, 4, [0'u32])
      check peer.peekHeader().isNone

  test "a submitted frame survives destroying its session and source":
    withCapture(host, peer, path):
      peer.startSession(host, sessionId)
      let file = newDestination()
      defer:
        file.close()
      peer.startCopy(host, file, sessionId, poolId, bufferId, frameId)
      let submitted = host.prepareOutputCapture()
      peer.request(sourceId, 0)
      peer.request(sessionId, 1)
      peer.exchange(host)
      peer.expectWords(1, 1, [sourceId])
      peer.expectWords(1, 1, [sessionId])
      host.finishOutputCapture(submitted, sample, withoutCursor = host.compose())
      peer.exchange(host)
      peer.expectReady(frameId)
      check file.readPixel(offset) == 0
