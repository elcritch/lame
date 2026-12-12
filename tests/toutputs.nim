when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
else:
  import std/[tempfiles, unittest]
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[options, os, tables]
import lame/[server, transport, wire]
import fixtures/localclient

template withDisplay(
    host, peer, path, initialOutput, body: untyped
) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-outputs-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let host = newDisplayServer(
      path, 4, 4, experimentalXdgShell = true, enableOutput = initialOutput
    )
    defer:
      host.close()
    let peer = connectClient(path)
    defer:
      peer.close()
    body

proc eventWord(peer: Transport, id: uint32, opcode: uint16): uint32 {.lameRaises.} =
  var pos = HeaderSize
  peer.event(id, opcode).readUint(pos)

proc checkAnnouncement(peer: Transport, registry, id: uint32) {.lameRaises.} =
  let event = peer.event(registry, 0)
  var pos = HeaderSize
  check event.readUint(pos) == id
  check event.readString(pos) == "wl_output"
  check event.readUint(pos) == 4

proc checkMode(
    peer: Transport, binding, width, height, refresh: uint32
) {.lameRaises.} =
  let event = peer.event(binding, 1)
  var pos = HeaderSize
  check event.readUint(pos) == 3
  check event.readUint(pos) == width
  check event.readUint(pos) == height
  check event.readUint(pos) == refresh

proc checkPair(
    peer: Transport, binding: uint32, eventId: uint16, x, y: int32
) {.lameRaises.} =
  let event = peer.event(binding, eventId)
  var pos = HeaderSize
  check cast[int32](event.readUint(pos)) == x
  check cast[int32](event.readUint(pos)) == y

suite "Wayland output lifecycle":
  test "only active outputs are announced and geometry updates are per binding":
    withDisplay(host, peer, path, false):
      const
        otherRegistry = 3'u32
        firstBinding = 4'u32
        secondBinding = 5'u32
        manager = 6'u32
        firstXdg = 7'u32
        secondXdg = 8'u32
        staleBinding = 9'u32
      let globals = peer.discover(host)
      check "wl_output" notin globals
      check host.outputIds().len == 0
      peer.request(1, 1, [otherRegistry])
      peer.exchange(host)
      while peer.peekHeader().isSome:
        discard peer.event(otherRegistry, 0)

      let first = host.addOutput(4, 4)
      let second = host.addOutput(10, 8, x = -5, y = 2, scale = 240, name = "DP-1")
      check first != second
      check host.outputIds() == @[first, second]
      peer.exchange(host)
      peer.checkAnnouncement(2, first)
      peer.checkAnnouncement(otherRegistry, first)
      peer.checkAnnouncement(2, second)
      peer.checkAnnouncement(otherRegistry, second)
      peer.bindGlobal(first, "wl_output", firstBinding, 3)
      peer.bindGlobal(second, "wl_output", secondBinding, 4)
      peer.bindGlobal(
        globalId(globals, "zxdg_output_manager_v1"),
        "zxdg_output_manager_v1",
        manager,
        3,
      )
      peer.request(manager, 1, [firstXdg, firstBinding])
      peer.request(manager, 1, [secondXdg, secondBinding])
      peer.exchange(host)
      peer.checkPair(firstBinding, 0, 0, 0)
      check peer.eventWord(firstBinding, 3) == 1
      peer.checkMode(firstBinding, 4, 4, 60_000)
      discard peer.event(firstBinding, 2)
      peer.checkPair(secondBinding, 0, -5, 2)
      check peer.eventWord(secondBinding, 3) == 2
      var pos = HeaderSize
      check peer.event(secondBinding, 4).readString(pos) == "DP-1"
      discard peer.event(secondBinding, 5)
      peer.checkMode(secondBinding, 10, 8, 60_000)
      discard peer.event(secondBinding, 2)
      for (xdg, binding, x, y, w, h) in [
        (firstXdg, firstBinding, 0'i32, 0'i32, 4'i32, 4'i32),
        (secondXdg, secondBinding, -5'i32, 2'i32, 5'i32, 4'i32),
      ]:
        peer.checkPair(xdg, 0, x, y)
        discard peer.event(xdg, 3)
        discard peer.event(xdg, 4)
        peer.checkPair(xdg, 1, w, h)
        discard peer.event(binding, 2)
      check peer.peekHeader().isNone

      host.configureOutput(
        second, 12, 8, x = -8, y = 4, refreshMilliHz = 75_000, scale = 120
      )
      peer.exchange(host)
      peer.checkPair(secondXdg, 0, -8, 4)
      peer.checkPair(secondXdg, 1, 12, 8)
      peer.checkPair(secondBinding, 0, -8, 4)
      check peer.eventWord(secondBinding, 3) == 1
      peer.checkMode(secondBinding, 12, 8, 75_000)
      discard peer.event(secondBinding, 2)
      check peer.peekHeader().isNone
      check host.outputGeometry().modeWidth == 4
      check host.outputGeometry(second).modeWidth == 12

      host.removeOutput(second)
      peer.exchange(host)
      check peer.eventWord(2, 1) == second
      check peer.eventWord(otherRegistry, 1) == second
      peer.bindGlobal(second, "wl_output", staleBinding, 4)
        # An in-flight bind stays inert.
      peer.request(manager, 1, [10'u32, secondBinding])
      peer.request(manager, 1, [11'u32, staleBinding])
      peer.request(secondBinding, 0)
      peer.request(staleBinding, 0)
      peer.exchange(host)
      check peer.eventWord(1, 1) == secondBinding
      check peer.eventWord(1, 1) == staleBinding
      check peer.peekHeader().isNone

      let replacement = host.addOutput(12, 8, name = "DP-1")
      check replacement != second
      peer.exchange(host)
      peer.checkAnnouncement(2, replacement)
      peer.checkAnnouncement(otherRegistry, replacement)
      let newcomer = connectClient(path)
      defer:
        newcomer.close()
      newcomer.request(1, 1, [2'u32])
      newcomer.exchange(host)
      var discovered: seq[uint32] = @[]
      while newcomer.peekHeader().isSome:
        let event = newcomer.event(2, 0)
        pos = HeaderSize
        let id = event.readUint(pos)
        if event.readString(pos) == "wl_output":
          discovered.add(id)
      check discovered == @[first, replacement]

  test "surface enters only intersecting outputs and late bindings get current membership":
    withDisplay(host, peer, path, true):
      let globals = peer.discover(host)
      let first = globalId(globals, "wl_output")
      let second = host.addOutput(8, 8, x = 3, scale = 240)
      peer.exchange(host)
      peer.checkAnnouncement(2, second)
      for (iface, id) in [
        ("wl_compositor", 3'u32),
        ("xdg_wm_base", 4'u32),
        ("wl_subcompositor", 5'u32),
        ("wp_single_pixel_buffer_manager_v1", 6'u32),
        ("wp_fractional_scale_manager_v1", 7'u32),
      ]:
        peer.bindGlobal(
          globalId(globals, iface),
          iface,
          id,
          if iface == "wl_compositor": 4'u32 else: 1'u32,
        )
      peer.bindGlobal(first, "wl_output", 8, 3)
      peer.request(3, 0, [9'u32])
      peer.request(3, 0, [10'u32])
      peer.request(4, 2, [11'u32, 9])
      peer.request(11, 1, [12'u32])
      peer.request(5, 1, [13'u32, 10, 9])
      peer.request(7, 1, [14'u32, 10])
      peer.request(9, 6)
      peer.exchange(host)
      discard peer.event(8, 0)
      discard peer.event(8, 3)
      discard peer.event(8, 1)
      discard peer.event(8, 2)
      check peer.eventWord(14, 0) == 120
      discard peer.event(12, 0)
      peer.request(11, 4, [peer.eventWord(11, 0)])
      peer.request(6, 1, [15'u32, high(uint32), 0, 0, high(uint32)])
      peer.request(6, 1, [16'u32, 0, 0, high(uint32), high(uint32)])
      peer.request(10, 1, [16'u32, 0, 0])
      peer.request(10, 6)
      peer.request(13, 1, [3'u32, 0])
      peer.request(9, 1, [15'u32, 0, 0])
      peer.request(9, 6)
      peer.exchange(host)
      discard peer.event(15, 0)
      discard peer.event(16, 0)
      check peer.eventWord(9, 0) == 8
      check peer.eventWord(10, 0) == 8
      check peer.eventWord(14, 0) == 240
      check peer.peekHeader().isNone
      let primary = host.compose(first)
      check primary.width == 4 and primary.height == 4
      check primary.pixels[0] == 0xffff_0000'u32
      check primary.pixels[3] == 0xff00_00ff'u32
      let secondary = host.compose(second)
      check secondary.width == 8 and secondary.height == 8
      check secondary.pixels[0] == 0xff00_00ff'u32
      check secondary.pixels[1] == 0xff00_00ff'u32
      check secondary.pixels[2] == 0
      check secondary.pixels[8] == 0xff00_00ff'u32
      check secondary.pixels[16] == 0

      peer.request(9, 3, [17'u32])
      peer.request(9, 6)
      peer.exchange(host)
      check host.hasPendingFrames(first)
      check not host.hasPendingFrames(second)
      host.repaint(second, 100)
      check host.hasPendingFrames(first)
      host.repaint(first, 200)
      peer.exchange(host)
      check peer.eventWord(17, 0) == 200
      check peer.eventWord(1, 1) == 17
      check not host.hasPendingFrames()

      peer.bindGlobal(second, "wl_output", 17, 3)
      peer.exchange(host)
      discard peer.event(17, 0)
      discard peer.event(17, 3)
      discard peer.event(17, 1)
      discard peer.event(17, 2)
      check peer.eventWord(10, 0) == 17
      check peer.peekHeader().isNone
      peer.request(13, 1, [4'u32, 0])
      peer.request(9, 6)
      peer.exchange(host)
      check peer.eventWord(10, 1) == 8
      check peer.peekHeader().isNone

      host.removeOutput(second)
      peer.exchange(host)
      check peer.eventWord(10, 1) == 17
      check peer.eventWord(2, 1) == second
      check peer.eventWord(14, 0) == 120
      peer.request(17, 0)
      peer.exchange(host)
      check peer.eventWord(1, 1) == 17
      check peer.peekHeader().isNone

      host.removeOutput(first)
      peer.exchange(host)
      check peer.eventWord(9, 1) == 8
      check peer.eventWord(2, 1) == first
      check peer.peekHeader().isNone
