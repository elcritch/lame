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
  wmBase = 5'u32
  manager = 6'u32
  output1 = 7'u32
  output2 = 8'u32
  subcompositor = 9'u32
  core = 10'u32
  shell = 11'u32
  role = 12'u32
  pool = 13'u32
  buffer = 14'u32
  clock = 42'u32
  sample = PresentationSample(
    seconds: 0x1234_5678_9abc_def0'u64,
    sequence: 0x12345_6789abcd'u64,
    nanoseconds: 123_456_000,
    refresh: 16_666_666,
    flags: 5,
  )

proc eventWord(peer: Transport, id: uint32, opcode: uint16): uint32 {.lameRaises.} =
  let event = peer.event(id, opcode)
  var pos = HeaderSize
  event.readUint(pos)

proc expectDiscarded(peer: Transport, id: uint32) {.lameRaises.} =
  discard peer.event(id, 2)
  check peer.eventWord(1, 1) == id

proc expectPresented(
    peer: Transport, id: uint32, outputs: openArray[uint32] = [output1, output2]
) {.lameRaises.} =
  for output in outputs:
    check peer.eventWord(id, 0) == output
  let event = peer.event(id, 1)
  var pos = HeaderSize
  for word in [
    0x1234_5678'u32, 0x9abc_def0'u32, 123_456_000, 16_666_666, 0x0001_2345, 0x6789_abcd,
    5,
  ]:
    check event.readUint(pos) == word
  check peer.eventWord(1, 1) == id

template withDisplay(peer, host, timing, body: untyped) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-presentation-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let host = newDisplayServer(path, 8, 8, experimentalXdgShell = true)
    defer:
      host.close()
    if timing:
      host.setPresentationClock(clock)
    let peer = connectClient(path)
    defer:
      peer.close()
    body

template withMappedClient(peer, host, body: untyped) {.untypedTemplate.} =
  withDisplay(peer, host, true):
    let globals = peer.discover(host)
    for (name, id, version) in [
      ("wl_compositor", compositor, 4'u32),
      ("wl_shm", shmId, 1'u32),
      ("xdg_wm_base", wmBase, 1'u32),
      ("wp_presentation", manager, 2'u32),
      ("wl_output", output1, 1'u32),
      ("wl_output", output2, 1'u32),
      ("wl_subcompositor", subcompositor, 1'u32),
    ]:
      peer.bindGlobal(globalId(globals, name), name, id, version)
    peer.request(compositor, 0, [core])
    peer.request(wmBase, 2, [shell, core])
    peer.request(shell, 1, [role])
    peer.request(core, 6)
    peer.exchange(host)
    discard peer.event(shmId, 0)
    discard peer.event(shmId, 0)
    check peer.eventWord(manager, 0) == clock
    for id in [output1, output2]:
      discard peer.event(id, 0)
      discard peer.event(id, 1)
    discard peer.event(role, 0)
    peer.request(shell, 4, [peer.eventWord(shell, 0)])
    let (file, filename) = createTempFile("lame-presentation-buffer-", ".bin")
    defer:
      file.close()
    removeFile(filename)
    let pixel = 0xff28_aefe'u32
    var packed = 0'u32
    littleEndian32(addr packed, addr pixel)
    check file.writeBuffer(addr packed, sizeof(packed)) == sizeof(packed)
    file.flushFile()
    peer.request(shmId, 0, [pool, 4], [getFileHandle(file)])
    peer.request(pool, 0, [buffer, 0, 1, 1, 4, ShmArgb8888])
    peer.request(core, 1, [buffer, 0, 0])
    peer.request(core, 6)
    peer.exchange(host)
    discard peer.event(buffer, 0)
    for id in [output1, output2]:
      check peer.eventWord(core, 0) == id
    check peer.peekHeader().isNone
    body

suite "Wayland presentation timing":
  test "a host without a presentation clock omits the global":
    withDisplay(peer, host, false):
      check "wp_presentation" notin peer.discover(host)

  test "the completed flip reports its own commit and synchronizes every binding to its output":
    withMappedClient(peer, host):
      peer.request(manager, 1, [core, 15])
      peer.request(manager, 1, [core, 16])
      peer.request(core, 6)
      peer.exchange(host)
      check host.hasPendingPresentation()
      check peer.peekHeader().isNone
      host.submitPresentation()
      check not host.hasPendingPresentation()

      peer.request(manager, 1, [core, 17])
      peer.request(core, 6)
      peer.exchange(host)
      check host.hasPendingPresentation()
      host.repaint(8)
      peer.exchange(host)
      check peer.peekHeader().isNone

      host.finishPresentation(some(sample))
      peer.exchange(host)
      peer.expectPresented(15)
      peer.expectPresented(16)
      check peer.peekHeader().isNone
      host.submitPresentation()
      host.finishPresentation(default(Option[PresentationSample]))
      peer.exchange(host)
      peer.expectDiscarded(17)
      check not host.hasPendingPresentation()

  test "replacement discards unsampled feedback and destroying the manager leaves feedback active":
    withMappedClient(peer, host):
      peer.request(manager, 1, [core, 15])
      peer.request(core, 6)
      peer.request(manager, 1, [core, 16])
      peer.request(manager, 0)
      peer.request(core, 6)
      peer.exchange(host)
      check peer.eventWord(1, 1) == manager
      peer.expectDiscarded(15)
      host.submitPresentation()
      host.finishPresentation(some(sample))
      peer.exchange(host)
      peer.expectPresented(16)

  test "destroying the surface discards pending updates but keeps a submitted picture":
    withMappedClient(peer, host):
      peer.request(manager, 1, [core, 15])
      peer.request(core, 6)
      peer.exchange(host)
      host.submitPresentation()
      peer.request(manager, 1, [core, 16])
      peer.request(role, 0)
      peer.request(shell, 0)
      peer.request(core, 0)
      peer.exchange(host)
      for id in [output1, output2]:
        check peer.eventWord(core, 1) == id
      check peer.eventWord(1, 1) == role
      check peer.eventWord(1, 1) == shell
      peer.expectDiscarded(16)
      check peer.eventWord(1, 1) == core
      host.finishPresentation(some(sample))
      peer.exchange(host)
      peer.expectPresented(15)

  test "synchronized subsurface feedback is eligible after the parent applies its cached commit":
    withMappedClient(peer, host):
      const child = 15'u32
      const childRole = 16'u32
      peer.request(compositor, 0, [child])
      peer.request(subcompositor, 1, [childRole, child, core])
      peer.request(manager, 1, [child, 17])
      peer.request(child, 1, [buffer, 0, 0])
      peer.request(child, 6)
      peer.request(manager, 1, [child, 18])
      peer.request(child, 6)
      peer.exchange(host)
      peer.expectDiscarded(17)
      check not host.hasPendingPresentation()
      peer.request(core, 6)
      peer.exchange(host)
      discard peer.event(buffer, 0)
      for id in [output1, output2]:
        check peer.eventWord(child, 0) == id
      check host.hasPendingPresentation()
      host.submitPresentation()
      host.finishPresentation(some(sample))
      peer.exchange(host)
      peer.expectPresented(18)

  test "outputs complete independent submissions and removal discards a lost flip":
    withMappedClient(peer, host):
      let first = host.outputIds()[0]
      let second = host.addOutput(8, 8, x = 8)
      peer.exchange(host)
      check peer.eventWord(2, 0) == second
      peer.bindGlobal(second, "wl_output", 15, 3)
      const
        child = 16'u32
        childRole = 17'u32
        secondaryFeedback = 18'u32
        primaryFeedback = 19'u32
        lostFeedback = 20'u32
      peer.request(compositor, 0, [child])
      peer.request(subcompositor, 1, [childRole, child, core])
      peer.request(childRole, 1, [8'u32, 0])
      peer.request(manager, 1, [child, secondaryFeedback])
      peer.request(child, 1, [buffer, 0, 0])
      peer.request(child, 6)
      peer.request(manager, 1, [core, primaryFeedback])
      peer.request(core, 6)
      peer.exchange(host)
      discard peer.event(15, 0)
      discard peer.event(15, 3)
      discard peer.event(15, 1)
      discard peer.event(15, 2)
      discard peer.event(buffer, 0)
      check peer.eventWord(child, 0) == 15
      check host.hasPendingPresentation(first)
      check host.hasPendingPresentation(second)
      host.submitPresentation(first)
      check host.hasPendingPresentation(second)
      host.submitPresentation(second)
      check not host.hasPendingPresentation(first)
      check not host.hasPendingPresentation(second)
      host.finishPresentation(second, some(sample))
      peer.exchange(host)
      peer.expectPresented(secondaryFeedback, [15'u32])
      check peer.peekHeader().isNone
      host.finishPresentation(first, some(sample))
      peer.exchange(host)
      peer.expectPresented(primaryFeedback)

      peer.request(manager, 1, [child, lostFeedback])
      peer.request(child, 6)
      peer.request(core, 6)
      peer.exchange(host)
      host.submitPresentation(second)
      host.removeOutput(second)
      host.finishPresentation(second, some(sample))
      peer.exchange(host)
      peer.expectDiscarded(lostFeedback)
      check peer.eventWord(child, 1) == 15
      check peer.eventWord(2, 1) == second
      check peer.peekHeader().isNone
