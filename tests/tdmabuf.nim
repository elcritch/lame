when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
  import ./fixtures/nimonyposix as posix
else:
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}
  import std/[posix, tempfiles, unittest]

import std/[options, os, tables]
import lame/[server, transport, wire]
import lame/private/[dmabuf, rendering]
import fixtures/localclient

const
  interfaceName = "zwp_linux_dmabuf_v1"
  fourcc = 0x34325258'u32 # DRM_FORMAT_XRGB8888
  color = 0xff404080'u32
  factory = 3'u32
  params = 4'u32

type TestRenderer = object
  fenced, closeOnCommit: bool
  issued, signaled, destroyed: int
  importedFd: cint
  deletedSources, deletedSnapshots: int
  deletedOnClose: tuple[sources, snapshots, fences: int]

proc importImage(
    context: pointer,
    width, height: int32,
    format: uint32,
    modifier: uint64,
    planes: openArray[DmaBufPlane],
    flags: uint32,
): pointer =
  assert width == 1 and height == 1 and planes.len == 1
  assert format == fourcc and modifier == 0 and flags == 0
  assert planes[0].offset == 0 and planes[0].stride == 4
  cast[ptr TestRenderer](context)[].importedFd = planes[0].fd
  cast[pointer](2)

proc snapshot(context, source: pointer, width, height: int32): pointer =
  if source == cast[pointer](2) and width == 1 and height == 1:
    return cast[pointer](3)
  nil

proc snapshotFenced(
    context, source: pointer, width, height: int32, fence: var pointer
): pointer =
  let state = cast[ptr TestRenderer](context)
  if state[].fenced:
    inc state[].issued
    fence = cast[pointer](state[].issued)
  snapshot(context, source, width, height)

proc fenceReady(context, fence: pointer): cint =
  cint(cast[int](fence) <= cast[ptr TestRenderer](context)[].signaled)

proc destroyFence(context, fence: pointer) =
  inc cast[ptr TestRenderer](context)[].destroyed

proc deleteImage(context, image: pointer) =
  let state = cast[ptr TestRenderer](context)
  if image == cast[pointer](2):
    inc state[].deletedSources
  else:
    inc state[].deletedSnapshots

proc readImage(
    context, image: pointer, pixels: ptr uint32, width, height: int32
): cint =
  if image != cast[pointer](3) or width != 1 or height != 1:
    return -1
  pixels[] = color
  0

template withDisplay(
    peer, host, commits, state, descriptor, body: untyped
) {.untypedTemplate.} =
  block:
    let directory = createTempDir("lame-dmabuf-", "")
    defer:
      removeDir(directory)
    var commits: seq[SurfaceCommit] = @[]
    var state = TestRenderer(importedFd: -1)
    let path = directory / "display"
    var host: DisplayServer = nil
    host = newDisplayServer(
      path,
      onCommit = proc(change: SurfaceCommit) =
        commits.add(change)
        if state.closeOnCommit:
          host.close()
          state.deletedOnClose =
            (state.deletedSources, state.deletedSnapshots, state.destroyed)
      ,
    )
    defer:
      host.close()
    host.setRenderer(
      Renderer(
        context: cast[pointer](addr state),
        delete: deleteImage,
        read: readImage,
        dmaBuf: DmaBufRenderer(
          importPlanes: importImage,
          snapshot: snapshot,
          snapshotFenced: snapshotFenced,
          fenceReady: fenceReady,
          destroyFence: destroyFence,
          formats: @[DmaBufFormat(fourcc: fourcc, modifier: 0, planes: 1)],
          tableFd: descriptor,
          tableSize: 16,
          device: @[4'u8, 2],
        ),
      )
    )
    let peer = connectClient(path)
    defer:
      peer.close()
    let globals = peer.discover(host)
    peer.bindGlobal(
      globalId(globals, interfaceName),
      interfaceName,
      factory,
      if descriptor < 0: 3'u32 else: 5'u32,
    )
    body

template withBacking(file, body: untyped) {.untypedTemplate.} =
  block:
    let (file, path) = createTempFile("lame-dmabuf-plane-", "")
    defer:
      file.close()
    removeFile(path)
    var words = [fourcc, 0'u32, 0'u32, 0'u32]
    assert file.writeBuffer(addr words[0], sizeof(words)) == sizeof(words)
    file.flushFile()
    body

proc addPlane(peer: Transport, fd: cint, index = 0'u32, stride = 4'u32) {.lameRaises.} =
  peer.request(params, 1, [index, 0'u32, stride, 0, 0], [fd])

proc readEventId(
    peer: Transport, objectId: uint32, opcode: uint16
): uint32 {.lameRaises.} =
  let event = peer.event(objectId, opcode)
  var pos = HeaderSize
  readUint(event, pos)

suite "linux-dmabuf":
  test "plane counts must fit the backing array before slicing":
    let planes = DmaBufParams(mask: 0b1111'u32)
    check planes.matchesPlanes(4)
    for invalid in [-1.cint, 0, 5, 36]:
      check not planes.matchesPlanes(invalid)

  test "a CPU display omits the DMA-BUF global":
    let directory = createTempDir("lame-dmabuf-", "")
    defer:
      removeDir(directory)
    let path = directory / "display"
    let host = newDisplayServer(path)
    defer:
      host.close()
    let peer = connectClient(path)
    defer:
      peer.close()
    check not peer.discover(host).hasKey(interfaceName)

  test "feedback gives clients a format table and render-device tranche":
    withBacking(file):
      let descriptor = getFileHandle(file)
      withDisplay(peer, host, commits, state, descriptor):
        peer.request(factory, 2, [params])
        peer.exchange(host)
        let table = peer.popMessage(1).get
        let header = peekHeader(table.bytes).get
        check header.objectId == params and header.opcode == 1
        var position = HeaderSize
        check readUint(table.bytes, position) == 16
        var format = 0'u32
        check pread(table.fds[0], addr format, sizeof(format), Off(0)) == sizeof(format)
        check format == fourcc
        table.closeFds()
        let mainDevice = peer.event(params, 2)
        position = HeaderSize
        check readArray(mainDevice, position) == @[4'u8, 2]
        let targetDevice = peer.event(params, 4)
        position = HeaderSize
        check readArray(targetDevice, position) == @[4'u8, 2]
        check peer.readEventId(params, 6) == 0
        let indices = peer.event(params, 5)
        position = HeaderSize
        check readArray(indices, position) == @[0'u8, 0]
        discard peer.event(params, 3)
        discard peer.event(params, 0)
        check peer.peekHeader().isNone

  test "asynchronous import closes its planes and releases snapshots at commit":
    withBacking(file):
      withDisplay(peer, host, commits, state, -1):
        peer.request(factory, 1, [params])
        peer.addPlane(getFileHandle(file))
        peer.request(params, 2, [1'u32, 1, fourcc, 0])
        peer.exchange(host)
        check peer.readEventId(factory, 1) == fourcc
        let buffer = peer.readEventId(params, 0)
        check buffer == 0xff00_0000'u32
        check state.importedFd >= 0
        var info = default(Stat)
        check fstat(state.importedFd, info) < 0
        peer.request(params, 0)
        peer.bindGlobal(1, "wl_compositor", params, 4)
        peer.request(params, 0, [5'u32])
        peer.request(5, 1, [buffer, 0, 0])
        peer.request(5, 6)
        peer.exchange(host)
        check peer.readEventId(1, 1) == params
        discard peer.event(buffer, 0)
        require commits.len == 1
        check commits[0].frame.get.pixels == @[color]
        peer.request(buffer, 0)
        peer.request(5, 0)
        peer.exchange(host)
        check peer.readEventId(1, 1) == 5
        check state.deletedSources == 1 and state.deletedSnapshots == 1

  test "fenced copies hold a reused buffer until every GPU read completes":
    withBacking(file):
      withDisplay(peer, host, commits, state, -1):
        state.fenced = true
        peer.request(factory, 1, [params])
        peer.addPlane(getFileHandle(file))
        peer.request(params, 2, [1'u32, 1, fourcc, 0])
        peer.exchange(host)
        discard peer.event(factory, 1)
        let buffer = peer.readEventId(params, 0)
        peer.bindGlobal(1, "wl_compositor", 5, 4)
        peer.request(5, 0, [6'u32])
        for i in 0 ..< 2:
          peer.request(6, 1, [buffer, 0, 0])
          peer.request(6, 6)
        peer.exchange(host)
        check state.issued == 2 and state.destroyed == 0
        check commits.len == 2 and peer.peekHeader().isNone
        state.signaled = 1
        host.step()
        discard peer.readAvailable()
        check state.destroyed == 1 and peer.peekHeader().isNone
        state.signaled = 2
        host.step()
        discard peer.readAvailable()
        discard peer.event(buffer, 0)
        check state.destroyed == 2 and peer.peekHeader().isNone
        peer.request(6, 1, [buffer, 0, 0])
        peer.request(6, 6)
        peer.request(buffer, 0)
        peer.exchange(host)
        check state.deletedSources == 0 and state.issued == 3
        state.signaled = 3
        host.step()
        discard peer.readAvailable()
        check state.deletedSources == 1 and peer.peekHeader().isNone
        check state.destroyed == 3

  test "disconnect discards outstanding copy fences and releases the import":
    withBacking(file):
      withDisplay(peer, host, commits, state, -1):
        state.fenced = true
        peer.request(factory, 1, [params])
        peer.addPlane(getFileHandle(file))
        peer.request(params, 2, [1'u32, 1, fourcc, 0])
        peer.exchange(host)
        discard peer.event(factory, 1)
        let buffer = peer.readEventId(params, 0)
        peer.bindGlobal(1, "wl_compositor", 5, 4)
        peer.request(5, 0, [6'u32])
        peer.request(6, 1, [buffer, 0, 0])
        peer.request(6, 6)
        peer.exchange(host)
        check state.issued == 1 and state.destroyed == 0
        peer.close()
        host.step(0)
        check host.clientCount == 0
        check state.destroyed == 1 and state.deletedSources == 1

  test "closing from an observer retires fences and imports held by destroyed IDs":
    withBacking(file):
      withDisplay(peer, host, commits, state, -1):
        state.fenced = true
        state.closeOnCommit = true
        for i in 0 ..< 2:
          peer.request(factory, 1, [params])
          peer.addPlane(getFileHandle(file))
          peer.request(params, 2, [1'u32, 1, fourcc, 0])
          peer.request(params, 0)
        peer.exchange(host)
        discard peer.event(factory, 1)
        let committed = peer.readEventId(params, 0)
        discard peer.event(1, 1)
        let pending = peer.readEventId(params, 0)
        discard peer.event(1, 1)
        peer.bindGlobal(1, "wl_compositor", params, 4)
        peer.request(params, 0, [5'u32])
        peer.request(params, 0, [6'u32])
        peer.request(5, 1, [committed, 0, 0])
        peer.request(committed, 0)
        peer.request(6, 1, [pending, 0, 0])
        peer.request(pending, 0)
        peer.request(5, 6)
        peer.flush()
        host.step(0)
        check host.clientCount == 0
        check state.issued == 1 and state.signaled == 0
        check state.deletedOnClose == (2, 1, 1)
        host.close()
        check (state.deletedSources, state.deletedSnapshots, state.destroyed) ==
          (2, 1, 1)

  test "asynchronous import failure preserves the connection":
    withBacking(file):
      withDisplay(peer, host, commits, state, -1):
        peer.request(factory, 1, [params])
        peer.addPlane(getFileHandle(file))
        peer.request(params, 2, [1'u32, 1, fourcc, 2]) # interlaced
        peer.exchange(host)
        discard peer.event(factory, 1)
        discard peer.event(params, 1)
        check host.clientCount == 1
        peer.request(params, 0)
        peer.exchange(host)
        check peer.readEventId(1, 1) == params

  test "plane bounds are checked before immediate import":
    withBacking(file):
      withDisplay(peer, host, commits, state, -1):
        peer.request(factory, 1, [params])
        peer.addPlane(getFileHandle(file), stride = 3)
        peer.request(params, 3, [5'u32, 1, 1, fourcc, 0])
        peer.exchange(host)
        discard peer.event(factory, 1)
        let error = peer.event(1, 0)
        var pos = HeaderSize
        check readUint(error, pos) == params
        check readUint(error, pos) == 6
        check state.importedFd == -1
