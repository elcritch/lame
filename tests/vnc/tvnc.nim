## Serve a private test scene to an independent RFB viewer.

import std/[assertions, endians, options, tables]
import lame/[server, shm, transport, wire]
import ../../examples/vnc/rfb
import ../fixtures/localclient
import ../fixtures/nimonyposix as posix
import ./scene
include ../fixtures/nimonyfiles
include ../../src/lame/private/errorpragmas
{.feature: "assumeSync".}

const
  compositor = 4'u32
  shmId = 5'u32
  layerShell = 6'u32
  output = 7'u32
  surface = 8'u32
  layer = 9'u32
  presentation = 10'u32

proc setUpScene(peer: Transport, host: DisplayServer, source: OutputId) {.lameRaises.} =
  let globals = peer.discover(host)
  peer.bindGlobal(globals.globalId("wl_compositor"), "wl_compositor", compositor)
  peer.bindGlobal(globals.globalId("wl_shm"), "wl_shm", shmId)
  peer.bindGlobal(
    globals.globalId("zwlr_layer_shell_v1"), "zwlr_layer_shell_v1", layerShell
  )
  peer.bindGlobal(source, "wl_output", output)
  peer.request(compositor, 0, [surface])

  var request = initWireMessage(layerShell, 0)
  for word in [layer, surface, output, 0'u32]: # Background on the selected output.
    request.addUint(word)
  request.addString("lame-vnc-test")
  request.finishMessage()
  peer.enqueue(request.bytes)
  peer.bindGlobal(globals.globalId("wp_presentation"), "wp_presentation", presentation)
  peer.request(layer, 0, [width, height])
  peer.request(layer, 1, [15'u32]) # All edges.
  peer.request(surface, 6)
  peer.exchange(host)

  discard peer.event(shmId, 0)
  discard peer.event(shmId, 0)
  discard peer.event(output, 0)
  discard peer.event(output, 1)
  discard peer.event(presentation, 0)
  let configure = peer.event(layer, 0)
  var pos = HeaderSize
  peer.request(layer, 6, [configure.readUint(pos)])
  assert configure.readUint(pos) == width
  assert configure.readUint(pos) == height

proc commit(peer: Transport, host: DisplayServer, stage: int) {.lameRaises.} =
  let fixture = fixtureFrame(stage)
  var pixels = default(array[int(width * height), uint32])
  for i in 0 ..< pixels.len:
    littleEndian32(addr pixels[i], addr fixture.pixels[i])

  let (file, filename) = createTempFile("lame-vnc-pixels-", "")
  defer:
    file.close()
  removeFile(filename)
  assert file.writeBuffer(addr pixels[0], sizeof(pixels)) == sizeof(pixels)
  file.flushFile()
  let pool = uint32(11 + stage * 3)
  let buffer = pool + 1
  let feedback = pool + 2
  peer.request(shmId, 0, [pool, uint32(sizeof(pixels))], [getFileHandle(file)])
  peer.request(pool, 0, [buffer, 0, width, height, width * 4, ShmArgb8888])
  peer.request(surface, 1, [buffer, 0, 0])
  peer.request(surface, 2, [0'u32, 0, width, height])
  peer.request(presentation, 1, [surface, feedback])
  peer.request(surface, 6)
  peer.exchange(host)
  discard peer.event(buffer, 0)
  if stage == 0:
    discard peer.event(surface, 0) # enter

proc publishScene(
    vnc: var VncOutput,
    peer: Transport,
    host: DisplayServer,
    source: OutputId,
    stage: int,
) {.lameRaises.} =
  peer.commit(host, stage)
  let snapshot = host.compose(source)
  # Stand in for a software presenter's flip completion. Retain the pixels
  # sampled on submission and forward them only on simulated completion.
  assert host.hasPendingPresentation(source)
  host.submitPresentation(source)
  assert not host.hasPendingPresentation(source)
  host.finishPresentation(
    source,
    some(PresentationSample(seconds: uint64(stage + 1), nanoseconds: 123_456, flags: 1)),
  )
  peer.exchange(host)
  let feedback = uint32(13 + stage * 3)
  var pos = HeaderSize
  let syncedOutput = peer.event(feedback, 0)
  assert syncedOutput.readUint(pos) == output
  let presented = peer.event(feedback, 1)
  pos = HeaderSize
  assert presented.readUint(pos) == 0
  assert presented.readUint(pos) == uint32(stage + 1)
  assert presented.readUint(pos) == 123_456
  discard peer.event(1, 1)
  if not vnc.publish(snapshot):
    quit "could not submit the VNC frame", 1

proc main() {.lameRaises.} =
  if paramCount() != 1:
    quit "Usage: tvnc private-runtime-directory", 1
  let runtime = paramStr(1)
  let wayland = runtime / "wayland"
  let host =
    newDisplayServer(wayland, int(width), int(height), experimentalXdgShell = true)
  defer:
    host.close()
  host.setPresentationClock(1)
  let source = host.addOutput(int(width), int(height), int32(width), 0)
  let peer = connectClient(wayland)
  defer:
    peer.close()
  peer.setUpScene(host, source)

  var initial = VncOutput()
  if not initial.openOutput():
    quit "could not start the RFB server", 1
  let fd = initial.eventFd()
  var vnc = move(initial)
  assert initial.eventFd() == -1
  initial.dispatch()
  initial.close()
  assert initial.openOutput()
  initial.close()
  assert fd >= 0 and vnc.eventFd() == fd
  vnc.publishScene(peer, host, source, 0)
  if not vnc.listenPrivate(runtime / "rfb"):
    quit "could not open the private RFB socket", 1
  echo "ready"
  stdout.flushFile()

  var stage = 0
  while true:
    var events =
      [TPollfd(fd: vnc.eventFd(), events: POLLIN), TPollfd(fd: 0, events: POLLIN)]
    if poll(addr events[0], Tnfds(events.len), 5_000) <= 0:
      quit "waiting for RFB or the viewer control pipe failed", 1
    if events[0].revents != 0:
      assert (events[0].revents and POLLIN) != 0
      vnc.dispatch()
    if events[1].revents != 0:
      var command = '\0'
      let count = posix.read(0, addr command, 1)
      if count == 0:
        assert stage == 1
        break
      assert count == 1 and command == 'n' and stage == 0
      stage = 1
      vnc.publishScene(peer, host, source, stage)
  vnc.close()
  vnc.close()
  assert vnc.eventFd() == -1
  assert vnc.openOutput()
  vnc.close()

try:
  main()
except LameError as err:
  quit err.msg, 1
