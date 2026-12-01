when defined(nimony):
  include ./fixtures/nimonytest
  import ./fixtures/nimonyposix as posix
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
else:
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}
  import std/unittest
  import std/posix
  import std/tempfiles

import std/[endians, options, os]

import lame/[server, shm, transport, wire]
import fixtures/localclient

template withSurfaceVersion(
    peer, server, commits, version, body: untyped
) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-", "")
    defer:
      removeDir(dir)
    var commits: seq[SurfaceCommit] = @[]
    let path = dir / "display"
    let server = newDisplayServer(
      path,
      onCommit = proc(change: SurfaceCommit) =
        commits.add(change),
    )
    defer:
      server.close()
    let peer = connectClient(path)
    defer:
      peer.close()
    # Object 5 has a pending attachment to buffer 7. Its pool ID 6 is reusable.
    peer.attachFixture(server, version)
    body

template withPendingSurface(peer, server, commits, body: untyped) {.untypedTemplate.} =
  withSurfaceVersion(peer, server, commits, 1'u32):
    body

template withSecondBuffer(peer, pixel, file, body: untyped) {.untypedTemplate.} =
  block:
    let (file, path) = createTempFile("lame-", ".bin")
    defer:
      file.close()
    removeFile(path)
    let value = pixel
    var le = 0'u32
    littleEndian32(addr le, addr value)
    assert file.writeBuffer(addr le, sizeof(le)) == sizeof(le)
    file.flushFile()
    peer.request(4, 0, [6'u32, 4], [getFileHandle(file)])
    peer.request(6, 0, [8'u32, 0, 1, 1, 4, ShmArgb8888])
    peer.request(6, 1)
    body

proc deletedId(peer: Transport): uint32 {.lameRaises.} =
  let event = peer.event(1, 1)
  var pos = HeaderSize
  readUint(event, pos)

proc checkProtocolError(peer: Transport, objectId, code: uint32) {.lameRaises.} =
  let event = peer.event(1, 0)
  var pos = HeaderSize
  check readUint(event, pos) == objectId
  check readUint(event, pos) == code
  check readString(event, pos).len > 0

suite "core surface attachments and resource lifetime":
  test "surface version 6 applies the committed buffer offset":
    withSurfaceVersion(peer, server, commits, 6'u32):
      peer.request(5, 10, [2'u32, cast[uint32](-3'i32)])
      peer.request(5, 6)
      peer.exchange(server)
      discard peer.event(7, 0)
      require commits.len == 1
      check commits[0].x == 2 and commits[0].y == -3

      peer.request(5, 1, [7'u32, 0, 0])
      peer.request(5, 6)
      peer.exchange(server)
      discard peer.event(7, 0)
      require commits.len == 2
      check commits[1].x == 0 and commits[1].y == 0

  test "surface version 5 rejects a nonzero offset in attach":
    withSurfaceVersion(peer, server, commits, 5'u32):
      peer.request(5, 1, [7'u32, 1, 0])
      peer.exchange(server)
      peer.checkProtocolError(5, 3)

  test "single-pixel buffers are ordinary releasable Wayland buffers":
    let dir = createTempDir("lame-pixel-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    var commit = ShmFrame()
    let server = newDisplayServer(
      path,
      onCommit = proc(change: SurfaceCommit) =
        commit = change.frame.get(),
    )
    defer:
      server.close()
    let peer = connectClient(path)
    defer:
      peer.close()
    let globals = peer.discover(server)
    peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", 3)
    peer.bindGlobal(
      globalId(globals, "wp_single_pixel_buffer_manager_v1"),
      "wp_single_pixel_buffer_manager_v1",
      4,
    )
    peer.request(4, 1, [5'u32, 0x80000000'u32, 0, 0, 0x80000000'u32])
    peer.request(3, 0, [6'u32])
    peer.request(6, 1, [5'u32, 0, 0])
    peer.request(6, 6)
    peer.exchange(server)
    discard peer.event(5, 0)
    check commit.width == 1 and commit.height == 1
    check commit.pixels == @[0x80800000'u32]

  test "the last attach wins and only its buffer is released":
    withPendingSurface(peer, server, commits):
      const pixel = 0xff7ab35c'u32
      withSecondBuffer(peer, pixel, backing):
        peer.request(5, 1, [8'u32, cast[uint32](-3'i32), 4])
      peer.exchange(server)
      check peer.deletedId() == 6
      check peer.peekHeader().isNone
      check commits.len == 0

      peer.request(5, 6) # commit
      peer.request(5, 6) # no pending attachment
      peer.exchange(server)
      discard peer.event(8, 0) # buffer.release
      check peer.peekHeader().isNone
      require commits.len == 1
      check commits[0].x == -3 and commits[0].y == 4
      check commits[0].frame.get.pixels == @[pixel]

  test "a null attachment removes the committed contents on the following commit":
    withPendingSurface(peer, server, commits):
      peer.request(5, 6)
      peer.exchange(server)
      discard peer.event(7, 0)
      require commits.len == 1
      require commits[0].frame.isSome

      peer.request(5, 1, [0'u32, 0, 0])
      peer.exchange(server)
      check commits.len == 1
      peer.request(5, 6)
      peer.exchange(server)
      require commits.len == 2
      check commits[1].frame.isNone
      check commits[0].frame.get.pixels[0] == fixturePixel(0, 0)
      check peer.peekHeader().isNone

  test "a destroyed pending buffer never releases an unrelated object reusing its ID":
    withPendingSurface(peer, server, commits):
      peer.request(7, 0) # destroy wl_buffer
      peer.exchange(server)
      check peer.deletedId() == 7
      peer.request(3, 1, [7'u32]) # reuse 7 as a wl_region
      peer.request(5, 6)
      peer.request(1, 0, [6'u32]) # sync pins the event order
      peer.exchange(server)
      discard peer.event(6, 0) # callback.done must be the first event
      check peer.deletedId() == 6
      check peer.peekHeader().isNone

  test "a request introduced after surface v1 raises a display invalid_method error":
    withPendingSurface(peer, server, commits):
      peer.request(5, 8, [2'u32]) # set_buffer_scale requires v3
      peer.exchange(server)
      peer.checkProtocolError(1, 1)
      check server.clientCount == 0
      check commits.len == 0

  test "unsupported transforms and zero or incompatible scales raise surface errors":
    for (opcode, setting, code) in [
      (7'u16, 8'u32, 1'u32), (8'u16, 0'u32, 0'u32), (8'u16, 3'u32, 2'u32)
    ]:
      withSurfaceVersion(peer, server, commits, 4'u32):
        peer.request(5, opcode, [setting])
        peer.request(5, 6)
        peer.exchange(server)
        peer.checkProtocolError(5, code)
        check server.clientCount == 0
        check commits.len == 0

  test "a surface factory rejects a gap before a newly allocated client ID":
    withPendingSurface(peer, server, commits):
      peer.request(3, 0, [9'u32]) # ID 8 has never existed
      peer.exchange(server)
      peer.checkProtocolError(1, 0)
      check server.clientCount == 0

  test "truncation after attach reports the buffer or the display when its ID is reused":
    for destroyed in [false, true]:
      withPendingSurface(peer, server, commits):
        withSecondBuffer(peer, 0xffaabbcc'u32, backing):
          peer.request(5, 1, [8'u32, 0, 0])
          peer.exchange(server)
          check peer.deletedId() == 6
          if destroyed:
            peer.request(8, 0)
            peer.exchange(server)
            check peer.deletedId() == 8
            peer.request(3, 1, [8'u32]) # a replacement wl_region
          require ftruncate(getFileHandle(backing), Off(0)) == 0
          peer.request(5, 6)
          peer.exchange(server)
          if destroyed:
            peer.checkProtocolError(1, 3) # wl_display.implementation
          else:
            peer.checkProtocolError(8, ShmInvalidFd)
          check server.clientCount == 0
          check commits.len == 0
