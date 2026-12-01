when defined(nimony):
  include ./fixtures/nimonytest
  import ./fixtures/nimonyposix as posix
  include ./fixtures/nimonyfiles
else:
  import std/unittest
  import std/posix
  import std/tempfiles
  import lame/private/errors

import std/[os, tables]
when defined(bsd) or defined(macosx):
  import std/strutils

import lame/[server, transport, wire]
import lame/private/oscompat
import fixtures/localclient

suite "Wayland display over a Unix socket":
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
      check globalId(globals, "wl_compositor") != 0
      check globalId(globals, "wl_subcompositor") != 0
      check globalId(globals, "wl_shm") != 0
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
    faulty.bindGlobal(globalId(globals, "wl_output"), "wl_output", 3, version = 3)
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
      check not fileExists(longest & "x.lock")

  test "a commit snapshots the pixels of a buffer whose pool was destroyed":
    let frame = captureFixtureFrame()
    check frame.pixels.len == fixtureWidth * fixtureHeight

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
