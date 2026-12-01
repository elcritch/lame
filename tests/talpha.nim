when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
else:
  import std/[tempfiles, unittest]
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[endians, options, os]
import lame/[server, shm, transport, wire]
import fixtures/localclient

const
  subcompositor = 3'u32
  compositor = 4'u32
  shmId = 5'u32
  wmBase = 6'u32
  manager = 7'u32
  core = 8'u32
  shell = 9'u32
  toplevel = 10'u32
  pool = 11'u32
  parentBuffer = 12'u32
  child = 13'u32
  childRole = 14'u32
  modifier = 15'u32
  argb = 16'u32
  xrgb = 17'u32
  half = 0x80000000'u32
  blue = 0xff0000ff'u32
  redOverBlue = 0xff80007f'u32
  halfRedOverBlue = 0xff4000bf'u32

proc eventWord(peer: Transport, id: uint32, opcode: uint16): uint32 {.lameRaises.} =
  let bytes = peer.event(id, opcode)
  var pos = HeaderSize
  bytes.readUint(pos)

proc expectError(peer: Transport, id, code: uint32) {.lameRaises.} =
  let bytes = peer.event(1, 0)
  var pos = HeaderSize
  check bytes.readUint(pos) == id
  check bytes.readUint(pos) == code

proc createPixelBuffers(peer: Transport) {.lameRaises.} =
  let (file, path) = createTempFile("lame-alpha-pixels-", ".bin")
  defer:
    file.close()
  removeFile(path)
  const pixels = [blue, blue, 0x80800000'u32, 0x0000ff00'u32]
  var packed = default(array[4, uint32])
  for i in 0 ..< pixels.len:
    let pixel = pixels[i]
    littleEndian32(addr packed[i], addr pixel)
  check file.writeBuffer(addr packed[0], sizeof(packed)) == sizeof(packed)
  file.flushFile()
  peer.request(shmId, 0, [pool, uint32(sizeof(packed))], [getFileHandle(file)])
  peer.request(pool, 0, [parentBuffer, 0, 2, 1, 8, ShmArgb8888])

proc attachAndCommit(peer: Transport, surfaceId, bufferId: uint32) {.lameRaises.} =
  peer.request(surfaceId, 1, [bufferId, 0, 0])
  peer.request(surfaceId, 6)

template withAlphaClient(peer, display, body: untyped) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-alpha-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path, 2, 1, experimentalXdgShell = true)
    defer:
      display.close()
    let peer = connectClient(path)
    defer:
      peer.close()

    let globals = peer.discover(display)
    for (name, id) in [
      ("wl_subcompositor", subcompositor),
      ("wl_compositor", compositor),
      ("wl_shm", shmId),
      ("xdg_wm_base", wmBase),
      ("wp_alpha_modifier_v1", manager),
    ]:
      peer.bindGlobal(globalId(globals, name), name, id)
    peer.request(compositor, 0, [core])
    peer.request(wmBase, 2, [shell, core])
    peer.request(shell, 1, [toplevel])
    peer.request(core, 6)
    peer.exchange(display)
    discard peer.event(shmId, 0)
    discard peer.event(shmId, 0)
    discard peer.event(toplevel, 0)
    let serial = peer.eventWord(shell, 0)
    peer.request(shell, 4, [serial])
    peer.createPixelBuffers()
    peer.attachAndCommit(core, parentBuffer)
    peer.request(compositor, 0, [child])
    peer.request(subcompositor, 1, [childRole, child, core])
    peer.request(manager, 1, [modifier, child])
    peer.request(pool, 0, [argb, 8, 1, 1, 4, ShmArgb8888])
    peer.request(pool, 0, [xrgb, 12, 1, 1, 4, ShmXrgb8888])
    peer.attachAndCommit(child, argb)
    peer.request(core, 6)
    peer.exchange(display)
    discard peer.event(parentBuffer, 0)
    discard peer.event(argb, 0)
    check display.compose().pixels == @[redOverBlue, blue]
    body

suite "Wayland surface alpha modifier":
  test "premultiplied opacity follows synchronized commits and leaves the snapshot unchanged":
    withAlphaClient(peer, display):
      let initial = display.sceneRevision()
      peer.request(modifier, 1, [half])
      peer.request(core, 6)
      peer.exchange(display)
      check display.sceneRevision() == initial
      check display.compose().pixels == @[redOverBlue, blue]
      peer.request(child, 6)
      peer.request(modifier, 1, [0'u32])
      peer.exchange(display)
      check display.sceneRevision() == initial
      check display.compose().pixels == @[redOverBlue, blue]
      peer.request(core, 6)
      peer.exchange(display)
      check display.sceneRevision() > initial
      check display.compose().pixels == @[halfRedOverBlue, blue]

      peer.request(child, 6)
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels == @[blue, blue]
      peer.request(modifier, 1, [high(uint32)])
      peer.request(child, 6)
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels == @[redOverBlue, blue]

  test "XRGB uses opaque per-pixel alpha and destroying the modifier resets on commit":
    withAlphaClient(peer, display):
      peer.request(manager, 0)
      peer.request(modifier, 1, [half])
      peer.attachAndCommit(child, xrgb)
      peer.request(core, 6)
      peer.exchange(display)
      check peer.eventWord(1, 1) == manager
      discard peer.event(xrgb, 0)
      check display.compose().pixels == @[0xff00807f'u32, blue]
      peer.request(modifier, 0)
      peer.request(core, 6)
      peer.exchange(display)
      check peer.eventWord(1, 1) == modifier
      check display.compose().pixels == @[0xff00807f'u32, blue]
      peer.request(child, 6)
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels == @[0xff00ff00'u32, blue]

  test "a surface can have only one alpha modifier":
    withAlphaClient(peer, display):
      peer.request(manager, 1, [18'u32, child])
      peer.exchange(display)
      peer.expectError(manager, 0)

  test "requests on a modifier report no_surface after its surface ID is reused":
    for opcode in [0'u16, 1'u16]:
      withAlphaClient(peer, display):
        peer.request(childRole, 0)
        peer.request(child, 0)
        peer.exchange(display)
        check peer.eventWord(1, 1) == childRole
        check peer.eventWord(1, 1) == child
        peer.request(compositor, 0, [child])
        peer.request(manager, 1, [18'u32, child])
        if opcode == 0:
          peer.request(modifier, opcode)
        else:
          peer.request(modifier, opcode, [half])
        peer.exchange(display)
        peer.expectError(modifier, 0)
