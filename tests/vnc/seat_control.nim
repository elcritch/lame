## Inspect Wayland input from a private RFB viewer and an active session lock.

import std/[assertions, options, os, syncio, tables]
import lame/[server, transport, wire]
import ../../examples/vnc/[control, neatvnc]
import ../fixtures/localclient
import ../fixtures/nimonyposix as posix
include ../../src/lame/private/errorpragmas
{.feature: "assumeSync".}

const
  compositorId = 4'u32
  outputId = 5'u32
  seatId = 6'u32
  pixelsId = 7'u32
  viewporterId = 8'u32
  managerId = 9'u32
  lockId = 10'u32
  width = 8'u32
  height = 4'u32

type
  SeatPeer = object
    client: Transport
    pointerId, keyboardId: uint32

  Sample = tuple[kind: char, value, state: uint32]

func sample(kind: char, value, state: uint32): Sample =
  (kind, value, state)

proc expectInput(actual: seq[Sample], expected: openArray[Sample]) =
  assert actual.len == expected.len,
    "received " & $actual.len & " events, expected " & $expected.len
  for i in 0 ..< actual.len:
    let event = actual[i]
    assert event == expected[i],
      "unexpected input at index " & $i & " (" & event.kind & " " & $event.value & " " &
        $event.state & ")"

proc sampleInput(peer: SeatPeer, host: DisplayServer): seq[Sample] {.lameRaises.} =
  result = @[]
  peer.client.exchange(host)
  while peer.client.peekHeader().isSome:
    let header = peer.client.peekHeader().get()
    let descriptors =
      if header.objectId == peer.keyboardId and header.opcode == 0: 1 else: 0
    let packet = peer.client.popMessage(descriptors).get()
    for fd in packet.fds:
      discard posix.close(fd)
    if header.objectId == peer.keyboardId:
      case header.opcode
      of 3: # serial, time, key, state
        var pos = HeaderSize + 8
        result.add(('k', packet.bytes.readUint(pos), packet.bytes.readUint(pos)))
      of 4: # serial, depressed, latched, locked, group
        var pos = HeaderSize + 4
        result.add(('m', packet.bytes.readUint(pos), 0'u32))
      else:
        discard
    elif header.objectId == peer.pointerId:
      case header.opcode
      of 2: # time, x, y
        var pos = HeaderSize + 4
        result.add(
          ('p', packet.bytes.readUint(pos) shr 8, packet.bytes.readUint(pos) shr 8)
        )
      of 3: # serial, time, button, state
        var pos = HeaderSize + 8
        result.add(('b', packet.bytes.readUint(pos), packet.bytes.readUint(pos)))
      else:
        discard

proc mapPeer(
    host: DisplayServer, client: Transport, locked: bool
): SeatPeer {.lameRaises.} =
  let globals = client.discover(host)
  let manager = if locked: "ext_session_lock_manager_v1" else: "zwlr_layer_shell_v1"
  for (name, id) in [
    ("wl_compositor", compositorId),
    ("wl_output", outputId),
    ("wl_seat", seatId),
    ("wp_single_pixel_buffer_manager_v1", pixelsId),
    ("wp_viewporter", viewporterId),
    (manager, managerId),
  ]:
    client.bindGlobal(globals.globalId(name), name, id)
  let surface = if locked: 11'u32 else: 10'u32
  let role = surface + 1
  if locked:
    client.request(managerId, 1, [lockId])
  client.request(compositorId, 0, [surface])
  if locked:
    client.request(lockId, 1, [role, surface, outputId])
  else:
    var request = initWireMessage(managerId, 0)
    for word in [role, surface, outputId, 2'u32]:
      request.addUint(word)
    request.addString("vnc input test")
    request.finishMessage()
    client.enqueue(request.bytes)
    client.request(role, 0, [width, height])
    client.request(role, 1, [15'u32]) # All edges.
    client.request(role, 4, [1'u32]) # Exclusive keyboard focus.
    client.request(surface, 6)
  client.exchange(host)
  discard client.event(outputId, 0)
  discard client.event(outputId, 1)
  discard client.event(seatId, 0)
  let configured = client.event(role, 0)
  var pos = HeaderSize
  client.request(role, (if locked: 1'u16 else: 6'u16), [configured.readUint(pos)])
  let viewport = role + 1
  let buffer = role + 2
  client.request(viewporterId, 1, [viewport, surface])
  client.request(viewport, 2, [width, height])
  client.request(pixelsId, 1, [buffer, 0'u32, high(uint32), 0, high(uint32)])
  client.request(surface, 1, [buffer, 0, 0])
  client.request(surface, 6)
  result = SeatPeer(client: client, pointerId: role + 3, keyboardId: role + 4)
  client.request(seatId, 0, [result.pointerId])
  client.request(seatId, 1, [result.keyboardId])
  discard result.sampleInput(host)
  if locked:
    assert host.sessionLocked()
    let token = host.sessionLockFrame()
    assert token != 0
    host.confirmSessionLock(token)
    discard result.sampleInput(host)

proc openLocker(host: DisplayServer): SeatPeer {.lameRaises.} =
  var pair = default(array[2, cint])
  if socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0:
    quit "could not create the private Wayland locker", 1
  host.attachSessionLocker(pair[0])
  host.mapPeer(newTransport(pair[1]), true)

proc main() {.lameRaises.} =
  let runtime = paramStr(1)
  let path = runtime / "wayland"
  let host = newDisplayServer(
    path, int(width), int(height), experimentalXdgShell = true, enableInput = true
  )
  defer:
    host.close()
  var input = VncControl()
  defer:
    input.close()
  var vnc = VncOutput()
  if not vnc.openOutput():
    quit "could not initialize the private RFB fixture", 1
  defer:
    vnc.close()
  input.install(vnc, host, runtime)
  let desktop = host.mapPeer(connectClient(path), false)
  defer:
    desktop.client.close()
  var locker = SeatPeer()
  if not vnc.publish(host.compose()) or not vnc.listenPrivate(runtime / "rfb"):
    quit "could not start the private RFB fixture", 1
  echo "ready"
  stdout.flushFile()

  while true:
    var sources =
      [TPollfd(fd: vnc.eventFd(), events: POLLIN), TPollfd(fd: 0, events: POLLIN)]
    if poll(addr sources[0], Tnfds(sources.len), 5000) <= 0:
      quit "the seat test timed out", 1
    input.syncLock()
    vnc.dispatch()
    if sources[1].revents == 0:
      continue
    var command = '\0'
    if posix.read(0, addr command, 1) == 0:
      break
    case command
    of 'f':
      let pointer = host.pointerState()
      assert pointer.visible and int32(pointer.x) == 2 * 256
      discard desktop.sampleInput(host)
    of 'i':
      expectInput(
        desktop.sampleInput(host),
        [
          sample('p', 3, 1),
          sample('b', 272, 1),
          sample('k', 42, 1),
          sample('m', 1, 0),
          sample('k', 30, 1),
          sample('k', 30, 0),
        ],
      )
    of 'd':
      var released: seq[Sample] = @[]
      for i in 0 ..< 20:
        for event in desktop.sampleInput(host):
          released.add(event)
        if released.len >= 3:
          break
        host.step(10)
        vnc.dispatch()
      expectInput(
        released, [sample('k', 42, 0), sample('m', 0, 0), sample('b', 272, 0)]
      )
    of 'l':
      locker = host.openLocker()
      input.syncLock()
      # Prove this trusted locker would otherwise get input while locked.
      host.sendInput(InputEvent(kind: keyboardEnter))
      host.sendInput(
        InputEvent(kind: pointerEnter, x: WireFixed(256), y: WireFixed(256))
      )
      discard locker.sampleInput(host)
      host.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 1))
      host.sendInput(InputEvent(kind: pointerButton, code: 272, state: 1))
      expectInput(locker.sampleInput(host), [sample('k', 30, 1), sample('b', 272, 1)])
      host.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 0))
      host.sendInput(InputEvent(kind: pointerButton, code: 272, state: 0))
      discard locker.sampleInput(host)
    of 'g':
      assert locker.sampleInput(host).len == 0, "RFB input reached the locked seat"
    of 'u':
      locker.client.request(lockId, 2)
      locker.client.exchange(host)
      assert not host.sessionLocked()
      locker.client.close()
      input.syncLock()
    else:
      quit "unknown seat test command", 1
    echo "" & command
    stdout.flushFile()

try:
  main()
except LameError as err:
  quit err.msg, 1
