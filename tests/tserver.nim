when defined(nimony):
  include ./fixtures/nimonytest
  import ./fixtures/nimonyposix as posix
  include ./fixtures/nimonyfiles
else:
  import std/unittest
  import std/posix
  import std/tempfiles
  import lame/private/errors

import std/[monotimes, options, os, tables, times]
when defined(bsd) or defined(macosx):
  import std/strutils

import lame/[server, transport, wire]
import lame/private/oscompat
import fixtures/localclient

suite "Wayland display over a Unix socket":
  test "either host descriptor wakes a display step with no client traffic":
    let dir = createTempDir("lame-wake-", "")
    defer: removeDir(dir)
    let display = newDisplayServer(dir / "display")
    defer: display.close()
    var first = default(array[2, cint])
    var second = default(array[2, cint])
    require posix.pipe(first) == 0
    defer:
      discard posix.close(first[0])
      discard posix.close(first[1])
    require posix.pipe(second) == 0
    defer:
      discard posix.close(second[0])
      discard posix.close(second[1])
    let wakeFds = [first[0], -1.cint, second[0]]
    for pair in [first, second]:
      var byte = 'w'
      require posix.write(pair[1], addr byte, 1) == 1
      let start = getMonoTime()
      display.step(1500, wakeFds)
      check (getMonoTime() - start).inMilliseconds < 1000
      require posix.read(pair[0], addr byte, 1) == 1

  test "output v4 publishes its name and description and releases cleanly":
    let dir = createTempDir("lame-output-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path)
    defer:
      display.close()
    let peer = connectClient(path)
    defer:
      peer.close()
    let globals = peer.discover(display)
    peer.bindGlobal(globalId(globals, "wl_output"), "wl_output", 3, version = 4)
    peer.exchange(display)
    discard peer.event(3, 0)
    discard peer.event(3, 3)
    let name = peer.event(3, 4)
    var pos = HeaderSize
    check name.readString(pos) == "LAME-1"
    let description = peer.event(3, 5)
    pos = HeaderSize
    check description.readString(pos).len > 0
    discard peer.event(3, 1)
    discard peer.event(3, 2)

    peer.request(3, 0)
    peer.exchange(display)
    let deleted = peer.event(1, 1)
    pos = HeaderSize
    check deleted.readUint(pos) == 3
    display.setOutputMode(800, 600)
    peer.exchange(display)
    check peer.peekHeader().isNone

  test "two clients can discover globals, bind an output and reuse the same IDs":
    let dir = createTempDir("lame-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path, 800, 600)
    defer:
      display.close()
    let a = connectClient(path)
    defer:
      a.close()
    let b = connectClient(path)
    defer:
      b.close()
    for peer in [a, b]:
      let globals = peer.discover(display)
      for iface in [
        "wl_compositor", "wl_shm", "wl_output", "wl_subcompositor", "wp_viewporter",
        "wp_fractional_scale_manager_v1", "wp_single_pixel_buffer_manager_v1",
        "zxdg_output_manager_v1",
      ]:
        check iface in globals
      for iface in [
        "xdg_wm_base", "wl_seat", "zwp_linux_dmabuf_v1", "xdg_activation_v1",
        "zwp_primary_selection_device_manager_v1", "zwp_idle_inhibit_manager_v1",
        "wp_presentation", "zwp_keyboard_shortcuts_inhibit_manager_v1",
      ]:
        check iface notin globals
      peer.bindGlobal(globalId(globals, "wl_output"), "wl_output", 3)
      peer.exchange(display)
      discard peer.event(3, 0) # geometry
      let mode = peer.event(3, 1)
      var offset = HeaderSize
      check readUint(mode, offset) == 3 # current and preferred
      check readUint(mode, offset) == 800
      check readUint(mode, offset) == 600
    check display.clientCount == 2
    a.close()
    b.close()
    display.step(0)
    check display.clientCount == 0

  test "fractional outputs publish pixel modes and independent logical sizes":
    let dir = createTempDir("lame-output-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path, 3840, 2160, outputScale = 180)
    defer:
      display.close()
    let peer = connectClient(path)
    defer:
      peer.close()
    let globals = peer.discover(display)
    for (name, id, version) in [
      ("wl_output", 3'u32, 4'u32),
      ("zxdg_output_manager_v1", 4'u32, 3'u32),
      ("wl_compositor", 5'u32, 6'u32),
      ("wp_fractional_scale_manager_v1", 6'u32, 1'u32),
    ]:
      peer.bindGlobal(globalId(globals, name), name, id, version)
    peer.request(4, 1, [7'u32, 3])
    peer.request(5, 0, [8'u32])
    peer.request(6, 1, [9'u32, 8])
    peer.exchange(display)

    discard peer.event(3, 0) # geometry
    var pos = HeaderSize
    check peer.event(3, 3).readUint(pos) == 2
    discard peer.event(3, 4) # name
    discard peer.event(3, 5) # description
    let mode = peer.event(3, 1)
    pos = HeaderSize
    check mode.readUint(pos) == 3
    check mode.readUint(pos) == 3840
    check mode.readUint(pos) == 2160
    discard peer.event(3, 2)
    discard peer.event(7, 0) # logical position
    discard peer.event(7, 3) # name
    discard peer.event(7, 4) # description
    let logical = peer.event(7, 1)
    pos = HeaderSize
    check logical.readUint(pos) == 2560
    check logical.readUint(pos) == 1440
    discard peer.event(3, 2) # completes the xdg-output transaction
    pos = HeaderSize
    check peer.event(8, 2).readUint(pos) == 2
    discard peer.event(8, 3) # preferred buffer transform
    pos = HeaderSize
    check peer.event(9, 0).readUint(pos) == 180

    display.setOutputScale(240)
    peer.exchange(display)
    let resized = peer.event(7, 1)
    pos = HeaderSize
    check resized.readUint(pos) == 1920
    check resized.readUint(pos) == 1080
    discard peer.event(3, 2)
    pos = HeaderSize
    check peer.event(9, 0).readUint(pos) == 240
    check peer.peekHeader().isNone

    display.setOutputMode(1920, 1080, 59_940)
    peer.exchange(display)
    let smaller = peer.event(7, 1)
    pos = HeaderSize
    check smaller.readUint(pos) == 960
    check smaller.readUint(pos) == 540
    let smallerMode = peer.event(3, 1)
    pos = HeaderSize
    check smallerMode.readUint(pos) == 3
    check smallerMode.readUint(pos) == 1920
    check smallerMode.readUint(pos) == 1080
    check smallerMode.readUint(pos) == 59_940
    discard peer.event(3, 2)
    check peer.peekHeader().isNone

  test "publish logical output size and close updates on the versioned done event":
    for (managerVersion, outputVersion) in [
      (1'u32, 1'u32), (2'u32, 2'u32), (3'u32, 1'u32), (3'u32, 2'u32)
    ]:
      const
        managerInterface = "zxdg_output_manager_v1"
        outputId = 3'u32
        managerId = 4'u32
        logicalId = 5'u32
      let dir = createTempDir("lame-output-", "")
      defer:
        removeDir(dir)
      let path = dir / "display"
      let display = newDisplayServer(path, 800, 600)
      defer:
        display.close()
      let peer = connectClient(path)
      defer:
        peer.close()
      let globals = peer.discover(display)
      peer.bindGlobal(
        globalId(globals, "wl_output"), "wl_output", outputId, outputVersion
      )
      peer.bindGlobal(
        globalId(globals, managerInterface), managerInterface, managerId, managerVersion
      )
      peer.exchange(display)
      discard peer.event(outputId, 0)
      if outputVersion >= 2:
        discard peer.event(outputId, 3)
      discard peer.event(outputId, 1)
      if outputVersion >= 2:
        discard peer.event(outputId, 2)

      peer.request(managerId, 1, [logicalId, outputId])
      peer.exchange(display)
      let position = peer.event(logicalId, 0)
      var offset = HeaderSize
      check readUint(position, offset) == 0
      check readUint(position, offset) == 0
      if managerVersion >= 2:
        let name = peer.event(logicalId, 3)
        offset = HeaderSize
        check readString(name, offset) == "LAME-1"
        let description = peer.event(logicalId, 4)
        offset = HeaderSize
        check readString(description, offset) == "Lame virtual output"
      let initial = peer.event(logicalId, 1)
      offset = HeaderSize
      check readUint(initial, offset) == 800
      check readUint(initial, offset) == 600
      let coreDone = managerVersion >= 3 and outputVersion >= 2
      if coreDone:
        discard peer.event(outputId, 2)
      else:
        discard peer.event(logicalId, 2)
      check peer.peekHeader().isNone

      peer.request(managerId, 0)
      peer.exchange(display)
      let deleted = peer.event(1, 1)
      offset = HeaderSize
      check readUint(deleted, offset) == managerId
      display.setOutputMode(1280, 720, 59_940)
      peer.exchange(display)
      let resized = peer.event(logicalId, 1)
      offset = HeaderSize
      check readUint(resized, offset) == 1280
      check readUint(resized, offset) == 720
      if not coreDone:
        discard peer.event(logicalId, 2)
      discard peer.event(outputId, 1)
      if outputVersion >= 2:
        discard peer.event(outputId, 2)
      check peer.peekHeader().isNone

      display.setOutputMode(1280, 720, 60_000)
      peer.exchange(display)
      discard peer.event(outputId, 1)
      if outputVersion >= 2:
        discard peer.event(outputId, 2)
      check peer.peekHeader().isNone

      peer.request(logicalId, 0)
      peer.exchange(display)
      let removed = peer.event(1, 1)
      offset = HeaderSize
      check readUint(removed, offset) == logicalId
      display.setOutputMode(1920, 1080)
      peer.exchange(display)
      discard peer.event(outputId, 1)
      if outputVersion >= 2:
        discard peer.event(outputId, 2)
      check peer.peekHeader().isNone

  test "a protocol error disconnects only the faulty client":
    let dir = createTempDir("lame-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path)
    defer:
      display.close()
    let faulty = connectClient(path)
    defer:
      faulty.close()
    let globals = faulty.discover(display)
    faulty.bindGlobal(globalId(globals, "wl_output"), "wl_output", 3, version = 5)
    faulty.exchange(display)
    let err = faulty.event(1, 0)
    var offset = HeaderSize
    check readUint(err, offset) == 2
    check readUint(err, offset) == 0
    check readString(err, offset).len > 0
    check display.clientCount == 0
    let peer = connectClient(path)
    defer:
      peer.close()
    check "wl_output" in peer.discover(display)

  test "a socket path is locked and regular files survive failed startup":
    let dir = createTempDir("lame-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path)
    defer:
      display.close()
    var lockPath = path & ".lock"
    var lockInfo = default(Stat)
    require lstat(lockPath.cPath, lockInfo) == 0
    check (uint32(lockInfo.st_mode) and 0o777'u32) == 0o600'u32
    expect LameOsError:
      discard newDisplayServer(path)
    let peer = connectClient(path)
    defer:
      peer.close()
    check "wl_shm" in peer.discover(display)
    display.close()
    writeFile(path, "keep")
    expect LameOsError:
      discard newDisplayServer(path)
    check readFile(path) == "keep"
    removeFile(path)
    let reopened = newDisplayServer(path)
    reopened.close()

  when defined(bsd) or defined(macosx):
    test "Unix socket paths reserve one byte for the BSD layout terminator":
      let dir = createTempDir("lame-", "")
      defer:
        removeDir(dir)
      let prefix = dir & "/"
      let longest = prefix & repeat('x', 103 - prefix.len)
      let display = newDisplayServer(longest)
      defer:
        display.close()
      let peer = connectClient(longest)
      defer:
        peer.close()
      check "wl_shm" in peer.discover(display)
      expect WireError:
        discard newDisplayServer(longest & "x")
      expect WireError:
        discard connectClient(longest & "x")
      check not fileExists(longest & "x.lock")

  test "a commit snapshots the pixels of a buffer whose pool was destroyed":
    let frame = captureFixtureFrame()
    check frame.pixels.len == fixtureWidth * fixtureHeight

  test "a slow commit yields before the next buffered request":
    let dir = createTempDir("lame-", "")
    defer: removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(
      path,
      onCommit = proc(commit: SurfaceCommit) =
        sleep(5),
    )
    defer: display.close()
    let peer = connectClient(path)
    defer: peer.close()
    peer.attachFixture(display)
    peer.request(5, 6) # commit
    peer.request(1, 0, [8'u32]) # sync
    peer.flush()
    display.step(0)
    require peer.readAvailable()
    discard peer.event(7, 0) # release
    check peer.peekHeader().isNone
    display.step(0)
    require peer.readAvailable()
    discard peer.event(8, 0)
    discard peer.event(1, 1)

  test "a half-closed pipeline drains across poll steps while a second client syncs":
    let dir = createTempDir("lame-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(path)
    defer:
      display.close()
    let busy = connectClient(path)
    defer:
      busy.close()
    let other = connectClient(path)
    defer:
      other.close()
    for id in 2'u32 .. 97'u32:
      busy.request(1, 0, [id])
    while busy.wantsWrite:
      busy.flush()
    require shutdown(SocketHandle(busy.socketFd), SHUT_WR) == 0
    other.request(1, 0, [2'u32])
    other.exchange(display)
    discard other.event(2, 0)
    discard other.event(1, 1)
    var busyOpen = true
    for tick in 0 ..< 12:
      display.step(0)
      # Keep receiving while the server flushes bounded batches. Linux can
      # stop reporting POLLOUT before the socket send buffer is full.
      busyOpen = busy.readAvailable()
      if not busyOpen:
        break
    require not busyOpen
    for id in 2'u32 .. 97'u32:
      discard busy.event(id, 0)
      let deleted = busy.event(1, 1)
      var pos = HeaderSize
      check readUint(deleted, pos) == id
    check display.clientCount == 1

  test "a frame observer can close its display during dispatch":
    let dir = createTempDir("lame-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    var display: DisplayServer = nil
    display = newDisplayServer(
      path,
      onCommit = proc(commit: SurfaceCommit) =
        display.close(),
    )
    defer:
      display.close()
    let peer = connectClient(path)
    defer:
      peer.close()
    peer.attachFixture(display)
    peer.request(5, 6)
    peer.flush()
    display.step(0)
    check display.clientCount == 0
    expect WireError:
      display.step(0)
