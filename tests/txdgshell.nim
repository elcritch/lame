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
import lame/private/xdgshell
import lame/[server, shm, transport, wire]
import fixtures/localclient

const
  subcompositorId = 3'u32
  shmId = 5'u32
  wmBase = 6'u32
  core = 7'u32
  shell = 8'u32
  toplevel = 9'u32
  pool = 10'u32
  buffer = 11'u32

template withShellClientVersion(
    peer, display, xdgVersion, body: untyped
) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-xdg-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path, 6, 4, experimentalXdgShell = true)
    defer:
      display.close()
    let peer = connectClient(path)
    defer:
      peer.close()

    let globals {.inject.} = peer.discover(display)
    peer.bindGlobal(
      globalId(globals, "wl_subcompositor"), "wl_subcompositor", subcompositorId
    )
    peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", 4, version = 4)
    peer.bindGlobal(globalId(globals, "wl_shm"), "wl_shm", shmId)
    peer.bindGlobal(globalId(globals, "xdg_wm_base"), "xdg_wm_base", wmBase, xdgVersion)
    peer.request(4, 0, [core])
    peer.exchange(display)
    discard peer.event(shmId, 0)
    discard peer.event(shmId, 0)
    body

template withShellClient(peer, display, body: untyped) {.untypedTemplate.} =
  withShellClientVersion(peer, display, 1'u32):
    body

template withToplevelVersion(
    peer, display, xdgVersion, body: untyped
) {.untypedTemplate.} =
  withShellClientVersion(peer, display, xdgVersion):
    peer.request(wmBase, 2, [shell, core])
    peer.request(shell, 1, [toplevel])
    peer.exchange(display)
    check peer.peekHeader().isNone
    body

template withToplevel(peer, display, body: untyped) {.untypedTemplate.} =
  withToplevelVersion(peer, display, 1'u32):
    body

proc configure(
    peer: Transport,
    display: DisplayServer,
    surfaceId = core,
    shellId = shell,
    roleId = toplevel,
): uint32 {.lameRaises.} =
  peer.request(surfaceId, 6)
  peer.exchange(display)
  let hints = peer.event(roleId, 0)
  var pos = HeaderSize
  check readUint(hints, pos) == 0
  check readUint(hints, pos) == 0
  check readArray(hints, pos).len == 0
  let configureEvent = peer.event(shellId, 0)
  pos = HeaderSize
  result = readUint(configureEvent, pos)
  check result != 0

proc createPixelBuffer(
    peer: Transport, poolId, bufferId, width, height: uint32, pixels: openArray[uint32]
) {.lameRaises.} =
  let (file, path) = createTempFile("lame-xdg-pixel-", ".bin")
  defer:
    file.close()
  removeFile(path)
  assert pixels.len == int(width * height)
  var packed = newSeq[uint32](pixels.len)
  for i in 0 ..< pixels.len:
    let pixel = pixels[i]
    littleEndian32(addr packed[i], addr pixel)
  let bytes = packed.len * sizeof(uint32)
  let written = file.writeBuffer(addr packed[0], bytes)
  assert written == bytes
  file.flushFile()
  peer.request(shmId, 0, [poolId, uint32(bytes)], [getFileHandle(file)])
  peer.request(poolId, 0, [bufferId, 0, width, height, width * 4, ShmArgb8888])

proc createBuffer(
    peer: Transport,
    poolId = pool,
    bufferId = buffer,
    width = 1'u32,
    height = 1'u32,
    color = 0xff243447'u32,
) {.lameRaises.} =
  var pixels = newSeq[uint32](int(width * height))
  for pixel in pixels.mitems:
    pixel = color
  peer.createPixelBuffer(poolId, bufferId, width, height, pixels)

proc mapParent(peer: Transport, display: DisplayServer) {.lameRaises.} =
  let serial = peer.configure(display)
  peer.request(shell, 4, [serial])
  peer.createBuffer(width = 4, height = 3, color = 0xff0000ff'u32)
  peer.request(core, 1, [buffer, 0, 0])
  peer.request(core, 6)
  peer.exchange(display)
  discard peer.event(buffer, 0)

proc requestPopup(
    peer: Transport, surface, parent, x, y, width, height: uint32, reactive = false
) {.lameRaises.} =
  let shell = surface + 1
  let positioner = surface + 2
  let popup = surface + 3
  peer.request(4, 0, [surface])
  peer.request(wmBase, 2, [shell, surface])
  peer.request(wmBase, 1, [positioner])
  peer.request(positioner, 1, [width, height])
  peer.request(positioner, 2, [x, y, 1'u32, 1'u32])
  peer.request(positioner, 3, [5'u32]) # top-left anchor
  peer.request(positioner, 4, [8'u32]) # bottom-right gravity
  if reactive:
    peer.request(positioner, 5, [1'u32]) # slide horizontally
    peer.request(positioner, 7) # set_reactive
  peer.request(shell, 2, [popup, parent, positioner])
  peer.request(positioner, 0) # the role must retain a snapshot of the rules
  peer.request(surface, 6)

proc expectPopupConfigure(
    peer: Transport, surface, x, y, width, height: uint32
): uint32 {.lameRaises.} =
  let bounds = peer.event(surface + 3, 0)
  var pos = HeaderSize
  check readUint(bounds, pos) == x
  check readUint(bounds, pos) == y
  check readUint(bounds, pos) == width
  check readUint(bounds, pos) == height
  let configureEvent = peer.event(surface + 1, 0)
  pos = HeaderSize
  readUint(configureEvent, pos)

proc ackPopup(peer: Transport, surface, x, y, width, height: uint32) {.lameRaises.} =
  discard peer.event(1, 1) # delete_id for the positioner
  peer.request(
    surface + 1, 4, [peer.expectPopupConfigure(surface, x, y, width, height)]
  )

proc expectFrame(peer: Transport, id, time: uint32) {.lameRaises.} =
  let done = peer.event(id, 0)
  var pos = HeaderSize
  check readUint(done, pos) == time
  let deleted = peer.event(1, 1)
  pos = HeaderSize
  check readUint(deleted, pos) == id

proc expectProtocolError(peer: Transport, id, code: uint32) {.lameRaises.} =
  let error = peer.event(1, 0)
  var pos = HeaderSize
  check readUint(error, pos) == id
  check readUint(error, pos) == code
  check readString(error, pos).len > 0

suite "versioned surface buffer state":
  test "all eight buffer transforms apply at commit and retain the released pixels":
    withToplevel(peer, display):
      let serial = peer.configure(display)
      peer.request(shell, 4, [serial])
      const pixels = [
        0xffff0000'u32, 0xff00ff00'u32, 0xff0000ff'u32, 0xffffff00'u32, 0xff00ffff'u32,
        0xffff00ff'u32,
      ]
      peer.createPixelBuffer(pool, buffer, 3, 2, pixels)
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 9, [0'u32, 0, 3, 2]) # damage_buffer
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      peer.request(buffer, 0)
      peer.exchange(display)
      discard peer.event(1, 1)

      for (transform, pattern) in [
        (0'u32, "abcdef"),
        (1'u32, "daebfc"),
        (2'u32, "fedcba"),
        (3'u32, "cfbead"),
        (4'u32, "cbafed"),
        (5'u32, "adbecf"),
        (6'u32, "defabc"),
        (7'u32, "fcebda"),
      ]:
        let previous = display.compose()
        peer.request(core, 7, [transform])
        peer.exchange(display)
        check display.compose().pixels == previous.pixels
        peer.request(core, 6)
        peer.exchange(display)
        let frame = display.compose()
        let width = if (transform and 1) == 0: 3 else: 2
        let height = 6 div width
        for y in 0 ..< frame.height:
          for x in 0 ..< frame.width:
            var expected = 0'u32
            if x < width and y < height:
              expected = pixels[ord(pattern[y * width + x]) - ord('a')]
            check frame.pixels[y * frame.width + x] == expected
        check peer.peekHeader().isNone

  test "scale changes the logical size and can be changed without a new attachment":
    withToplevel(peer, display):
      let serial = peer.configure(display)
      peer.request(shell, 4, [serial])
      const red = 0xffff0000'u32
      const green = 0xff00ff00'u32
      peer.createPixelBuffer(
        pool, buffer, 4, 2, [red, red, green, green, red, red, green, green]
      )
      peer.request(core, 8, [2'u32])
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      let scaled = display.compose()
      check scaled.pixels[0] == red
      check scaled.pixels[1] == green
      check scaled.pixels[2] == 0
      check scaled.pixels[6] == 0

      peer.request(core, 8, [1'u32])
      peer.request(core, 6)
      peer.exchange(display)
      let fullSize = display.compose()
      check fullSize.pixels[1] == red
      check fullSize.pixels[2] == green
      check fullSize.pixels[8] == green
      check peer.peekHeader().isNone

suite "Wayland subsurfaces":
  test "the parent commit exposes cached buffers, callbacks, position and stacking":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.request(4, 0, [12'u32]) # child
      peer.request(subcompositorId, 1, [13'u32, 12, core])
      peer.request(13, 1, [4'u32, 1])
      peer.createBuffer(14, 15, color = 0xffff0000'u32)
      peer.request(12, 1, [15'u32, 0, 0])
      peer.request(12, 3, [16'u32])
      peer.request(12, 6)
      peer.exchange(display)
      display.repaint(50)
      discard peer.readAvailable()
      check peer.peekHeader().isNone
      check display.compose().pixels[10] == 0

      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(15, 0)
      check display.compose().pixels[10] == 0xffff0000'u32
      display.repaint(60)
      discard peer.readAvailable()
      peer.expectFrame(16, 60)

      peer.request(13, 1, [1'u32, 1])
      peer.request(13, 3, [core]) # place_below
      peer.request(12, 6)
      peer.exchange(display)
      check display.compose().pixels[10] == 0xffff0000'u32
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels[7] == 0xff0000ff'u32
      check display.compose().pixels[10] == 0

      peer.request(13, 2, [core]) # place_above
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels[7] == 0xffff0000'u32

      peer.request(13, 0) # Destroying the role takes effect immediately.
      peer.exchange(display)
      discard peer.event(1, 1)
      check display.compose().pixels[7] == 0xff0000ff'u32

  test "desynchronized descendants wait for a synchronized ancestor":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.request(4, 0, [12'u32])
      peer.request(subcompositorId, 1, [13'u32, 12, core])
      peer.request(13, 1, [1'u32, 1])
      peer.request(4, 0, [14'u32])
      peer.request(subcompositorId, 1, [15'u32, 14, 12])
      peer.request(15, 5) # set_desync
      peer.request(15, 1, [1'u32, 0])
      peer.createBuffer(16, 17, color = 0xff00ff00'u32)
      peer.createBuffer(18, 19, color = 0xffff0000'u32)
      peer.request(14, 1, [19'u32, 0, 0])
      peer.request(14, 6)
      peer.request(12, 1, [17'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      check peer.peekHeader().isNone
      check display.compose().pixels[7] == 0xff0000ff'u32

      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(17, 0)
      discard peer.event(19, 0)
      check display.compose().pixels[7] == 0xff00ff00'u32
      check display.compose().pixels[8] == 0xffff0000'u32

      peer.request(14, 1, [17'u32, 0, 0])
      peer.request(14, 6)
      peer.exchange(display)
      check peer.peekHeader().isNone
      check display.compose().pixels[8] == 0xffff0000'u32
      peer.request(13, 5)
      peer.exchange(display)
      discard peer.event(17, 0)
      check display.compose().pixels[8] == 0xff00ff00'u32

      peer.request(core, 1, [0'u32, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels == newSeq[uint32](24)
      let serial = peer.configure(display)
      peer.request(shell, 4, [serial])
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.compose().pixels[8] == 0xff00ff00'u32

  test "destroying a parent detaches children before its numeric ID is reused":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.request(4, 0, [12'u32])
      peer.request(subcompositorId, 1, [13'u32, 12, core])
      peer.request(13, 1, [1'u32, 1])
      peer.createBuffer(14, 15, color = 0xffff0000'u32)
      peer.request(12, 1, [15'u32, 0, 0])
      peer.request(12, 6)
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(15, 0)
      check display.compose().pixels[7] == 0xffff0000'u32

      peer.request(toplevel, 0)
      peer.request(shell, 0)
      peer.request(core, 0)
      peer.exchange(display)
      for id in [toplevel, shell, core]:
        let deleted = peer.event(1, 1)
        var pos = HeaderSize
        check readUint(deleted, pos) == id
      check display.compose().pixels == newSeq[uint32](24)

      peer.request(4, 0, [core])
      peer.request(wmBase, 2, [shell, core])
      peer.request(shell, 1, [toplevel])
      let serial = peer.configure(display)
      peer.request(shell, 4, [serial])
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      check display.compose().pixels[7] == 0xff0000ff'u32

      peer.request(13, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      peer.request(subcompositorId, 1, [13'u32, 12, core])
      peer.request(core, 6)
      peer.exchange(display)
      check display.compose().pixels[0] == 0xffff0000'u32
      check display.compose().pixels[7] == 0xff0000ff'u32
      check display.clientCount == 1

  test "duplicate roles, cyclic parents, and non-sibling restacks raise errors":
    for scenario in 0 .. 2:
      withToplevel(peer, display):
        peer.request(4, 0, [10'u32])
        peer.request(subcompositorId, 1, [11'u32, 10, core])
        case scenario
        of 0:
          peer.request(subcompositorId, 1, [12'u32, 10, core])
          peer.exchange(display)
          peer.expectProtocolError(subcompositorId, 0)
        of 1:
          peer.request(4, 0, [12'u32])
          peer.request(4, 0, [13'u32])
          peer.request(subcompositorId, 1, [14'u32, 12, 13])
          peer.request(subcompositorId, 1, [15'u32, 13, 12])
          peer.exchange(display)
          peer.expectProtocolError(subcompositorId, 1)
        else:
          peer.request(4, 0, [12'u32])
          peer.request(11, 2, [12'u32])
          peer.exchange(display)
          peer.expectProtocolError(11, 0)
        check display.clientCount == 0

suite "experimental xdg-shell toplevels":
  test "configure, attach, and complete committed callbacks in order at repaint":
    withToplevel(peer, display):
      let serial = peer.configure(display)
      peer.request(shell, 4, [serial])
      peer.createBuffer()
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 3, [12'u32])
      peer.request(core, 3, [13'u32])
      peer.exchange(display)
      display.repaint(100)
      discard peer.readAvailable()
      check peer.peekHeader().isNone

      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0) # buffer.release
      check peer.peekHeader().isNone

      peer.request(core, 3, [14'u32]) # requested after the commit
      peer.exchange(display)
      display.repaint(250)
      discard peer.readAvailable()
      peer.expectFrame(12, 250)
      peer.expectFrame(13, 250)
      check peer.peekHeader().isNone

      peer.request(core, 6)
      peer.exchange(display)
      display.repaint(500)
      discard peer.readAvailable()
      peer.expectFrame(14, 500)
      display.repaint(750)
      discard peer.readAvailable()
      check peer.peekHeader().isNone

  test "null attach unmaps until another configure, ack, and buffer commit":
    withToplevel(peer, display):
      let first = peer.configure(display)
      peer.request(shell, 4, [first])
      peer.createBuffer()
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)

      peer.request(core, 3, [12'u32])
      peer.request(core, 1, [0'u32, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      display.repaint(100)
      discard peer.readAvailable()
      check peer.peekHeader().isNone

      let second = peer.configure(display)
      check second != first
      peer.request(shell, 4, [second])
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      display.repaint(200)
      discard peer.readAvailable()
      peer.expectFrame(12, 200)
      check peer.peekHeader().isNone

  test "attaching before the first configure or ack returns unconfigured_buffer":
    for configured in [false, true]:
      withToplevel(peer, display):
        if configured:
          discard peer.configure(display)
        peer.createBuffer()
        peer.request(core, 1, [buffer, 0, 0])
        peer.exchange(display)
        peer.expectProtocolError(shell, 3)
        check display.clientCount == 0

  test "unknown or already consumed configure serials return invalid_serial":
    for duplicate in [false, true]:
      withToplevel(peer, display):
        let serial = peer.configure(display)
        if duplicate:
          peer.request(shell, 4, [serial])
          peer.request(shell, 4, [serial])
        else:
          peer.request(shell, 4, [serial + 1'u32])
        peer.exchange(display)
        peer.expectProtocolError(shell, 4)
        check display.clientCount == 0

  test "an existing pending or committed buffer prevents creating an xdg_surface":
    for committed in [false, true]:
      withShellClient(peer, display):
        let backing = 8'u32
        let image = 9'u32
        peer.createBuffer(backing, image)
        peer.request(core, 1, [image, 0, 0])
        if committed:
          peer.request(core, 6)
        peer.request(wmBase, 2, [10'u32, core])
        peer.exchange(display)
        if committed:
          discard peer.event(image, 0)
        peer.expectProtocolError(wmBase, 4)

  test "a second toplevel and a zero-width geometry return xdg_surface errors":
    for secondRole in [false, true]:
      withToplevel(peer, display):
        if secondRole:
          peer.request(shell, 1, [pool])
          peer.exchange(display)
          peer.expectProtocolError(shell, 2)
        else:
          peer.request(shell, 3, [0'u32, 0, 0, 1])
          peer.exchange(display)
          peer.expectProtocolError(shell, 5)

  test "role and shell objects must be destroyed before their owners":
    for (id, code) in [(core, 4'u32), (shell, 6'u32), (wmBase, 1'u32)]:
      withToplevel(peer, display):
        peer.request(id, 0)
        peer.exchange(display)
        peer.expectProtocolError(id, code)
        check display.clientCount == 0

  test "destroying the role retires queued callbacks without a frame event":
    withToplevel(peer, display):
      let serial = peer.configure(display)
      peer.request(shell, 4, [serial])
      peer.createBuffer()
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 3, [12'u32])
      peer.request(core, 6)
      peer.request(toplevel, 0)
      peer.request(shell, 0)
      peer.request(core, 0)
      peer.request(wmBase, 0)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      for id in [12'u32, toplevel, shell, core, wmBase]:
        let deleted = peer.event(1, 1)
        var pos = HeaderSize
        check readUint(deleted, pos) == id
      display.repaint(100)
      discard peer.readAvailable()
      check peer.peekHeader().isNone
      check display.clientCount == 1

suite "host window management":
  test "hosts can identify mapped windows and place an acknowledged geometry":
    withToplevel(peer, display):
      check display.managedWindows().len == 0
      peer.mapParent(display)
      for (opcode, value) in [(2'u16, "Editor"), (3'u16, "org.example.Editor")]:
        var message = initWireMessage(toplevel, opcode)
        message.addString(value)
        message.finishMessage()
        peer.enqueue(message.bytes)
      peer.exchange(display)
      let inventory = display.managedWindows()
      check inventory.len == 1
      let info = inventory[0]
      check info.id != 0
      check info.parentId == 0
      check info.title == "Editor"
      check info.appId == "org.example.Editor"
      check info.bounds == Rect(width: 4, height: 3)
      check not display.placeWindow(info.id, Rect(width: -1, height: 3))
      check not display.placeWindow(info.id + 1, Rect(width: 4, height: 3))
      let first = Rect(x: 1, y: 1, width: 3, height: 2)
      let second = Rect(x: 2, y: 1, width: 4, height: 3)
      check display.placeWindow(info.id, first)
      check display.placeWindow(info.id, second)
      check display.placeWindow(info.id, second)
      peer.exchange(display)
      var serials = default(array[2, uint32])
      var i = 0
      for wanted in [first, second]:
        let size = peer.event(toplevel, 0)
        var pos = HeaderSize
        check readUint(size, pos) == uint32(wanted.width)
        check readUint(size, pos) == uint32(wanted.height)
        let event = peer.event(shell, 0)
        pos = HeaderSize
        serials[i] = readUint(event, pos)
        inc i
      check peer.peekHeader().isNone
      check display.managedWindows()[0].bounds == info.bounds
      for index in 0 .. 1:
        peer.request(shell, 4, [serials[index]])
        peer.request(core, 6)
        peer.exchange(display)
        let expected = if index == 0: info.bounds else: second
        check display.managedWindows()[0].bounds == expected
      check display.compose().pixels[8] == 0xff0000ff'u32
      check display.compose().pixels[0] == 0
      peer.request(core, 1, [0'u32, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      check display.managedWindows().len == 0
      check not display.placeWindow(info.id, second)
      let remap = peer.configure(display)
      peer.request(shell, 4, [remap])
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      let remapped = display.managedWindows()
      check remapped.len == 1
      check remapped[0].id == info.id
      check remapped[0].title == "" and remapped[0].appId == ""

  test "a pending lock hides window metadata and rejects policy changes":
    withToplevel(peer, display):
      peer.mapParent(display)
      let window = display.managedWindows()[0]
      var pair = default(array[2, cint])
      check socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
      display.attachSessionLocker(pair[0])
      let locker = newTransport(pair[1])
      defer:
        locker.close()
      let lockerGlobals = locker.discover(display)
      let name = "ext_session_lock_manager_v1"
      locker.bindGlobal(lockerGlobals.globalId(name), name, 3)
      locker.request(3, 1, [4'u32])
      locker.exchange(display)
      check display.sessionLocked()
      check display.managedWindows().len == 0
      check not display.placeWindow(window.id, Rect(width: 2, height: 2))

suite "xdg popups and framebuffer composition":
  test "a clipped translucent popup blends over the parent and preserves snapshots":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.requestPopup(12, shell, 3, 1, 4, 2)
      peer.exchange(display)
      peer.ackPopup(12, 3, 1, 4, 2)
      peer.createBuffer(16, 17, 4, 2, 0x80800000'u32)
      peer.request(12, 1, [17'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(17, 0)

      let frame = display.compose()
      check frame.width == 6 and frame.height == 4
      check frame.pixels[0] == 0xff0000ff'u32
      check frame.pixels[5] == 0
      check frame.pixels[9] == 0xff80007f'u32
      check frame.pixels[10] == 0x80800000'u32
      check frame.pixels[11] == 0x80800000'u32
      check frame.pixels[12] == 0xff0000ff'u32
      check frame.pixels[18] == 0

      peer.request(15, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      let withoutPopup = display.compose()
      check withoutPopup.pixels[9] == 0xff0000ff'u32
      check withoutPopup.pixels[10] == 0
      check frame.pixels[9] == 0xff80007f'u32

  test "popups stay above their parent and below later toplevels":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.request(4, 0, [12'u32])
      peer.request(wmBase, 2, [13'u32, 12])
      peer.request(13, 1, [14'u32])
      let serial = peer.configure(display, 12, 13, 14)
      peer.request(13, 4, [serial])
      peer.createBuffer(15, 16, 2, 2, 0xff00ff00'u32)
      peer.request(12, 1, [16'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(16, 0)

      peer.requestPopup(17, shell, 1, 1, 2, 2)
      peer.exchange(display)
      peer.ackPopup(17, 1, 1, 2, 2)
      peer.createBuffer(21, 22, 2, 2, 0xffff0000'u32)
      peer.request(17, 1, [22'u32, 0, 0])
      peer.request(17, 6)
      peer.exchange(display)
      discard peer.event(22, 0)
      let frame = display.compose()
      check frame.pixels[7] == 0xff00ff00'u32
      check frame.pixels[8] == 0xffff0000'u32

      peer.request(14, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      check display.compose().pixels[7] == 0xffff0000'u32

  test "a parent detach dismisses its popup and removes both layers":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.requestPopup(12, shell, 1, 1, 1, 1)
      peer.exchange(display)
      peer.ackPopup(12, 1, 1, 1, 1)
      peer.createBuffer(16, 17, color = 0xff00ff00'u32)
      peer.request(12, 1, [17'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(17, 0)
      check display.compose().pixels[7] == 0xff00ff00'u32

      peer.request(core, 1, [0'u32, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(15, 1) # popup_done
      check display.compose().pixels == newSeq[uint32](24)

  test "nested popups cannot be destroyed below a popup in the same stack":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.requestPopup(12, shell, 1, 1, 2, 2)
      peer.exchange(display)
      peer.ackPopup(12, 1, 1, 2, 2)
      peer.createBuffer(16, 17, 2, 2)
      peer.request(12, 1, [17'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(17, 0)

      peer.requestPopup(18, 13, 1, 1, 1, 1)
      peer.exchange(display)
      peer.ackPopup(18, 1, 1, 1, 1)
      peer.request(15, 0)
      peer.exchange(display)
      peer.expectProtocolError(wmBase, 2)
      check display.compose().pixels == newSeq[uint32](24)

  test "an incomplete positioner cannot be used for a popup":
    withToplevel(peer, display):
      peer.mapParent(display)
      peer.request(4, 0, [12'u32])
      peer.request(wmBase, 2, [13'u32, 12])
      peer.request(wmBase, 1, [14'u32])
      peer.request(14, 1, [1'u32, 1]) # no anchor rectangle
      peer.request(13, 2, [15'u32, shell, 14])
      peer.exchange(display)
      peer.expectProtocolError(wmBase, 5)

  test "popup constraints apply flip before slide and resize to the output":
    var rules = XdgPositioner(
      width: 2,
      height: 1,
      anchorRect: Rect(x: 3, y: 1, width: 1, height: 1),
      anchor: 4,
      gravity: 4,
      adjustments: 5,
    )
    check rules.placePopup(0, 0, 4, 4).x == 1
    rules.adjustments = 1
    check rules.placePopup(0, 0, 4, 4).x == 2
    rules.adjustments = 16
    rules.anchor = 3
    let cropped = rules.placePopup(0, 0, 4, 4)
    check cropped.x == 3 and cropped.width == 1

  test "an offscreen parent's slide cannot detach an otherwise valid popup":
    let rules = XdgPositioner(
      width: 2,
      height: 1,
      anchorRect: Rect(x: 0, y: 1, width: 1, height: 1),
      anchor: 3,
      gravity: 3,
      adjustments: 1,
    )
    let parent = Rect(x: 6, width: 4, height: 4)
    let adjusted = rules.placePopup(parent.x, parent.y, 3, 4)
    check not adjusted.adjacent(parent)
    let rect = rules.constrainPopup(parent, 3, 4)
    check rect.x == -2
    check rect.adjacent(parent)

suite "xdg-shell version 3 popup positioning":
  test "a popup constrains against the offset output containing its parent":
    withToplevelVersion(peer, display, 3'u32):
      let output = display.addOutput(6, 4, x = 6, y = 1)
      peer.exchange(display)
      discard peer.event(2, 0)
      peer.bindGlobal(output, "wl_output", 10)
      peer.request(toplevel, 11, [10'u32])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(10, 0)
      discard peer.event(10, 1)
      let configure = peer.event(toplevel, 0)
      var pos = HeaderSize
      check configure.readUint(pos) == 6
      check configure.readUint(pos) == 4
      let serial = peer.event(shell, 0)
      pos = HeaderSize
      peer.request(shell, 4, [serial.readUint(pos)])
      peer.createBuffer(11, 12, 6, 4)
      peer.request(core, 1, [12'u32, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(12, 0)
      discard peer.event(core, 0)
      peer.requestPopup(13, shell, 5, 0, 2, 2, reactive = true)
      peer.exchange(display)
      peer.ackPopup(13, 4, 0, 2, 2)

  test "multiple reposition events preserve geometry until each acknowledged commit":
    withToplevelVersion(peer, display, 3'u32):
      peer.mapParent(display)
      peer.requestPopup(12, shell, 0, 0, 2, 2)
      peer.exchange(display)
      peer.ackPopup(12, 0, 0, 2, 2)
      const green = 0xff00ff00'u32
      const red = 0xffff0000'u32
      peer.createBuffer(16, 17, 2, 2, green)
      peer.request(12, 1, [17'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(17, 0)

      peer.requestPopup(18, 13, 1, 1, 1, 1)
      peer.exchange(display)
      peer.ackPopup(18, 1, 1, 1, 1)
      peer.createBuffer(22, 23, color = red)
      peer.request(18, 1, [23'u32, 0, 0])
      peer.request(18, 6)
      peer.exchange(display)
      discard peer.event(23, 0)
      let initial = display.compose()
      check initial.pixels[0] == green
      check initial.pixels[7] == red

      peer.request(wmBase, 1, [24'u32])
      peer.request(24, 1, [2'u32, 2])
      peer.request(24, 2, [1'u32, 0, 1, 1])
      peer.request(24, 3, [5'u32])
      peer.request(24, 4, [8'u32])
      peer.request(15, 2, [24'u32, 0])
      peer.request(24, 2, [2'u32, 1, 1, 1])
      peer.request(15, 2, [24'u32, 914])
      peer.request(24, 0)
      peer.exchange(display)
      var pos = HeaderSize
      check peer.event(15, 2).readUint(pos) == 0
      let first = peer.expectPopupConfigure(12, 1, 0, 2, 2)
      pos = HeaderSize
      check peer.event(15, 2).readUint(pos) == 914
      let second = peer.expectPopupConfigure(12, 2, 1, 2, 2)
      discard peer.event(1, 1)
      check first != second
      check display.compose().pixels == initial.pixels
      peer.request(13, 4, [first])
      peer.exchange(display)
      check display.compose().pixels == initial.pixels
      peer.request(12, 6)
      peer.exchange(display)
      let moved = display.compose()
      check moved.pixels[1] == green
      check moved.pixels[8] == red
      peer.request(13, 4, [second])
      peer.request(12, 6)
      peer.exchange(display)
      let movedAgain = display.compose()
      check movedAgain.pixels[8] == green
      check movedAgain.pixels[15] == red
      check peer.peekHeader().isNone

  test "reactive popups reconstrain to a changed output and to a smaller parent":
    withToplevelVersion(peer, display, 3'u32):
      peer.mapParent(display)
      peer.requestPopup(12, shell, 3, 1, 3, 1, reactive = true)
      peer.exchange(display)
      peer.ackPopup(12, 3, 1, 3, 1)
      const green = 0xff00ff00'u32
      peer.createBuffer(16, 17, 3, 1, green)
      peer.request(12, 1, [17'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(17, 0)

      display.setOutputMode(5, 4)
      peer.exchange(display)
      let outputChange = peer.expectPopupConfigure(12, 2, 1, 3, 1)
      check display.compose().pixels[7] == 0xff0000ff'u32
      peer.request(13, 4, [outputChange])
      peer.request(12, 6)
      peer.exchange(display)
      check display.compose().pixels[7] == green

      peer.request(shell, 3, [0'u32, 0, 2, 3]) # shrink the parent's geometry
      peer.request(core, 6)
      peer.exchange(display)
      let parentChange = peer.expectPopupConfigure(12, 1, 1, 3, 1)
      peer.request(13, 4, [parentChange])
      peer.request(12, 6)
      peer.exchange(display)
      check display.compose().pixels[6] == green
      check peer.peekHeader().isNone

  test "a reposition uses the parent size and outstanding parent configure":
    withToplevelVersion(peer, display, 3'u32):
      peer.mapParent(display)
      peer.requestPopup(12, shell, 1, 1, 1, 1)
      peer.exchange(display)
      peer.ackPopup(12, 1, 1, 1, 1)
      const green = 0xff00ff00'u32
      peer.createBuffer(16, 17, color = green)
      peer.request(12, 1, [17'u32, 0, 0])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(17, 0)

      peer.request(toplevel, 11, [0'u32]) # fullscreen
      peer.exchange(display)
      discard peer.event(toplevel, 0)
      var pos = HeaderSize
      let parentChange = peer.event(shell, 0).readUint(pos)
      peer.request(shell, 4, [parentChange])
      peer.request(wmBase, 1, [18'u32])
      peer.request(18, 1, [1'u32, 1])
      peer.request(18, 2, [4'u32, 1, 1, 1])
      peer.request(18, 3, [5'u32])
      peer.request(18, 4, [8'u32])
      peer.request(18, 8, [5'u32, 3])
        # future window geometry, smaller than the configure
      peer.request(18, 9, [parentChange])
      peer.request(15, 2, [18'u32, 99])
      peer.exchange(display)
      pos = HeaderSize
      check peer.event(15, 2).readUint(pos) == 99
      let popupChange = peer.expectPopupConfigure(12, 4, 1, 1, 1)
      peer.createBuffer(19, 20, 5, 2, 0xff0000ff'u32)
      peer.request(core, 1, [20'u32, 0, 0])
      peer.request(core, 6)
      peer.request(13, 4, [popupChange])
      peer.request(12, 6)
      peer.exchange(display)
      discard peer.event(20, 0)
      check display.compose().pixels[16] == green
      check peer.peekHeader().isNone

  test "version 2 rejects version 3 positioner requests":
    withToplevelVersion(peer, display, 2'u32):
      peer.request(wmBase, 1, [10'u32])
      peer.request(10, 7)
      peer.exchange(display)
      peer.expectProtocolError(1, 1)

suite "xdg-shell version 6 and decorations":
  test "initial configure reports capabilities, size bounds and client-side decorations":
    withToplevelVersion(peer, display, 6'u32):
      const manager = 10'u32
      const decoration = 11'u32
      peer.bindGlobal(
        globalId(globals, "zxdg_decoration_manager_v1"),
        "zxdg_decoration_manager_v1",
        manager,
      )
      peer.request(manager, 1, [decoration, toplevel])
      peer.request(decoration, 1, [2'u32]) # server-side preference
      peer.request(core, 6)
      peer.exchange(display)
      var pos = HeaderSize
      let capabilities = peer.event(toplevel, 3).readArray(pos)
      check capabilities.len == 8
      pos = 0
      check capabilities.readUint(pos) == 2
      check capabilities.readUint(pos) == 3
      pos = HeaderSize
      let bounds = peer.event(toplevel, 2)
      check bounds.readUint(pos) == 6
      check bounds.readUint(pos) == 4
      pos = HeaderSize
      check peer.event(decoration, 0).readUint(pos) == 1
      discard peer.event(toplevel, 0)
      pos = HeaderSize
      peer.request(shell, 4, [peer.event(shell, 0).readUint(pos)])
      peer.createBuffer(12, 13, 4, 3)
      peer.request(core, 1, [13'u32, 0, 0])
      peer.request(core, 6)
      peer.request(manager, 0)
      peer.request(decoration, 2) # unset mode after destroying the manager
      peer.exchange(display)
      discard peer.event(13, 0)
      discard peer.event(1, 1)
      pos = HeaderSize
      check peer.event(decoration, 0).readUint(pos) == 1
      discard peer.event(toplevel, 0)
      pos = HeaderSize
      peer.request(shell, 4, [peer.event(shell, 0).readUint(pos)])
      peer.request(core, 6)

      display.setOutputMode(5, 4)
      peer.exchange(display)
      pos = HeaderSize
      let resized = peer.event(toplevel, 2)
      check resized.readUint(pos) == 5
      check resized.readUint(pos) == 4
      discard peer.event(toplevel, 0)
      discard peer.event(shell, 0)
      peer.request(decoration, 0)
      peer.request(toplevel, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      discard peer.event(1, 1)
      check peer.peekHeader().isNone

  test "the decoration must be destroyed before its toplevel":
    withToplevel(peer, display):
      peer.bindGlobal(
        globalId(globals, "zxdg_decoration_manager_v1"),
        "zxdg_decoration_manager_v1",
        10,
      )
      peer.request(10, 1, [11'u32, toplevel])
      peer.request(toplevel, 0)
      peer.exchange(display)
      peer.expectProtocolError(11, 2)

  test "invalid decoration mode is rejected":
    withToplevel(peer, display):
      peer.bindGlobal(
        globalId(globals, "zxdg_decoration_manager_v1"),
        "zxdg_decoration_manager_v1",
        10,
      )
      peer.request(10, 1, [11'u32, toplevel])
      peer.request(11, 1, [3'u32])
      peer.exchange(display)
      peer.expectProtocolError(11, 3)

suite "xdg-dialog v1":
  test "a toplevel may have only one dialog object":
    withToplevel(peer, display):
      peer.bindGlobal(globalId(globals, "xdg_wm_dialog_v1"), "xdg_wm_dialog_v1", 10)
      peer.request(10, 1, [11'u32, toplevel])
      peer.request(10, 1, [12'u32, toplevel])
      peer.exchange(display)
      peer.expectProtocolError(10, 0)

  test "manager destruction preserves dialogs and role destruction makes a dialog inert":
    withToplevel(peer, display):
      const manager = 10'u32
      const oldDialog = 11'u32
      const newDialog = 12'u32
      peer.bindGlobal(
        globalId(globals, "xdg_wm_dialog_v1"), "xdg_wm_dialog_v1", manager
      )
      peer.request(manager, 1, [oldDialog, toplevel])
      peer.request(manager, 0)
      peer.request(oldDialog, 1)
      peer.request(toplevel, 0)
      peer.exchange(display)
      var pos = HeaderSize
      check peer.event(1, 1).readUint(pos) == manager
      pos = HeaderSize
      check peer.event(1, 1).readUint(pos) == toplevel

      peer.request(shell, 1, [toplevel])
      peer.bindGlobal(
        globalId(globals, "xdg_wm_dialog_v1"), "xdg_wm_dialog_v1", manager
      )
      peer.request(manager, 1, [newDialog, toplevel])
      peer.request(oldDialog, 2)
      peer.request(oldDialog, 1)
      peer.request(oldDialog, 0)
      peer.request(newDialog, 1)
      peer.request(newDialog, 0)
      peer.request(toplevel, 0)
      peer.exchange(display)
      for id in [oldDialog, newDialog, toplevel]:
        pos = HeaderSize
        check peer.event(1, 1).readUint(pos) == id
      check peer.peekHeader().isNone
      check display.clientCount == 1
