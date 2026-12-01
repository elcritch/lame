when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
else:
  import std/[tempfiles, unittest]
  import lame/private/errors
  {.pragma: lameRaises.}

import std/[options, os]
import lame/[protocol, server, transport, wire]
import fixtures/localclient

proc sample(state: var uint32): uint32 =
  state = state xor (state shl 13)
  state = state xor (state shr 17)
  state = state xor (state shl 5)
  state

proc randomName(state: var uint32): string =
  result = newString(1 + int(state.sample() mod 63))
  for i in 0 ..< result.len:
    result[i] = char(ord('a') + int(state.sample() mod 26))

suite "seeded Wayland protocol fuzzing":
  test "round-trip registry requests and reject every truncated packet":
    var seed = 0x7d86_27a1'u32
    for i in 0 ..< 1_024:
      let interfaceName = seed.randomName()
      let name = seed.sample()
      let version = 1'u32 + seed.sample() mod 16
      let objectId = 3'u32 + uint32(i)
      var message = initWireMessage(2, 0)
      message.addUint(name)
      message.addString(interfaceName)
      message.addUint(version)
      message.addUint(objectId)
      message.finishMessage()
      let decoded = decodeWlRegistryBind(message.bytes)
      check decoded.name == name
      check decoded.id.interfaceName == interfaceName
      check decoded.id.version == version
      check decoded.id.id == objectId
      for size in 1 ..< message.bytes.len:
        expect WireError:
          discard decodeWlRegistryBind(message.bytes.toOpenArray(0, size - 1))

  test "reuse resource IDs across randomized create, destroy and disconnect sequences":
    let dir = createTempDir("lame-lifetimes-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path)
    defer:
      display.close()
    let observer = connectClient(path)
    defer:
      observer.close()
    discard observer.discover(display)
    var seed = 0x3e59_698c'u32

    for iteration in 0 ..< 64:
      let peer = connectClient(path)
      defer:
        peer.close()
      let globals = peer.discover(display)
      peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", 3)
      peer.exchange(display)
      check display.clientCount() == 2
      var live: seq[uint32] = @[]
      var reusable: seq[uint32] = @[]
      var nextId = 4'u32
      for operation in 0 ..< 40:
        if live.len == 0 or seed.sample() mod 3 != 0:
          let id =
            if reusable.len > 0 and seed.sample() mod 2 == 0:
              reusable.pop()
            else:
              let fresh = nextId
              inc nextId
              fresh
          peer.request(3, 1, [id]) # wl_compositor.create_region
          peer.request(id, 1, [0'u32, 0, 1, 1])
          peer.exchange(display)
          check peer.peekHeader().isNone
          live.add(id)
        else:
          let index = int(seed.sample() mod uint32(live.len))
          let id = live[index]
          live.delete(index)
          peer.request(id, 0)
          peer.exchange(display)
          let deleted = peer.event(1, 1)
          var pos = HeaderSize
          check deleted.readUint(pos) == id
          reusable.add(id)
      peer.close()
      display.step(0)
      check display.clientCount() == 1
      observer.request(1, 0, [3'u32])
      observer.exchange(display)
      discard observer.event(3, 0)
      discard observer.event(1, 1)
