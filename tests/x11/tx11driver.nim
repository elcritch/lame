## Drive an independent Xlib client and compare every output pixel.
import std/[os, osproc, strutils, strtabs, tempfiles, times, unittest,
            posix, net, nativesockets]

disableParamFiltering()

proc line(p: Process): string =
  var descriptor = TPollfd(fd: cint(p.outputHandle), events: POLLIN)
  if poll(addr descriptor, 1, 5000) <= 0:
    raise newException(IOError, "child did not respond")
  while true:
    var c: char
    if posix.read(cint(p.outputHandle), addr c, 1) != 1:
      raise newException(IOError, "child disconnected")
    if c == '\n': break
    result.add c
  result = result.strip()

proc send(p: Process, c: char) =
  var data = c
  if posix.write(cint(p.inputHandle), addr data, 1) != 1:
    raise newException(IOError, "child input closed")

proc stop(p: Process) =
  if p.running: p.kill()
  discard p.waitForExit(5000)
  p.close()

proc child(exe: string, args: seq[string] = @[], env: StringTableRef = nil): Process =
  startProcess(exe, args = args, env = env, options = {poStdErrToStdOut})

proc expected(phase: string): seq[uint32] =
  result = newSeq[uint32](12 * 12)
  for pixel in result.mitems: pixel = 0xff0000ff'u32
  if phase in ["unmapped", "destroyed"]: return
  for y in 0 ..< 4:
    for x in 0 ..< 6:
      var pixel = 0xff112233'u32
      if phase != "mapped" and x < 3 and y >= 1: pixel = 0xff33aa22'u32
      if phase in ["uploaded", "remapped"] and x >= 4 and y in 1 .. 2:
        pixel = 0xffe01100'u32 + uint32((y - 1) * 16 + x - 4)
      result[(y + 5) * 12 + x + 3] = pixel

proc frame(host: Process): seq[uint32] =
  host.send('f')
  for value in host.line().splitWhitespace(): result.add uint32(parseBiggestUInt(value))

proc add16(s: var string, n: int) =
  s.add char(n and 255)
  s.add char((n shr 8) and 255)
proc add32(s: var string, n: uint32) =
  for i in 0 .. 3: s.add char((n shr (i * 8)) and 255)
proc readExact(sock: Socket, n: int): string =
  while result.len < n:
    let part = sock.recv(n - result.len, timeout = 4000)
    if part.len == 0: raise newException(IOError, "unexpected disconnect")
    result.add part
proc word(s: string, i: int): uint32 =
  for j in 0 .. 3: result = result or (uint32(ord(s[i+j])) shl (8*j))

proc connectRaw(path: string): tuple[socket: Socket, base: uint32] =
  result.socket = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, Protocol.IPPROTO_IP)
  let sock = result.socket
  sock.connectUnix(path)
  var setup = "l\0"
  for n in [11, 0, 0, 0, 0]: setup.add16(n)
  sock.send(setup)
  let prefix = sock.readExact(8)
  doAssert prefix[0] == '\1'
  let data = sock.readExact(4 * (ord(prefix[6]) + 256 * ord(prefix[7])))
  result.base = word(data, 4)

proc checkErrorReply(path: string) =
  let (sock, base) = connectRaw(path)
  defer: sock.close()
  var req = "\1\0"
  req.add16(8); req.add32(base); req.add32(0x100)
  for n in [0, 0, 2, 2, 0, 1]: req.add16(n)
  req.add32(0); req.add32(0)
  req.add "F\0"; req.add16(5); req.add32(base); req.add32(0)
  for n in [0, 0, 1, 1]: req.add16(n)
  sock.send(req)
  let reply = sock.readExact(32)
  doAssert reply[0 .. 3] == "\0\13\2\0" and ord(reply[10]) == 70

proc fence(sock: Socket) =
  sock.send("\x2b\0\1\0") # GetInputFocus
  doAssert sock.readExact(32)[0] == '\1'

proc revision(host: Process): uint64 =
  host.send('r')
  parseBiggestUInt(host.line())

proc mapRawWindow(sock: Socket, window: uint32, events = 0'u32, popup = false) =
  var setup = "\1\0"
  setup.add16(11); setup.add32(window); setup.add32(0x100)
  for field in [1, 1, 3, 3, 0, 1]: setup.add16(field)
  setup.add32(0); setup.add32(0xa02) # Background pixel, override-redirect, events
  setup.add32(0xffffff); setup.add32(uint32(popup)); setup.add32(events)
  setup.add "\x08\0\2\0"; setup.add32(window) # MapWindow
  sock.send(setup)

proc checkInputBeforeNextStep(host: Process, path: string) =
  let (sock, window) = connectRaw(path)
  defer: sock.close()
  sock.mapRawWindow(window, 64 or 4 or 8 or 1 or 2) # Motion, buttons and keys
  sock.fence()
  host.send('m')
  check host.line() == "paused"
  defer: host.send('p')
  # Rendering can run while the host is between display steps.
  var descriptor = TPollfd(fd: cint(sock.getFd()), events: POLLIN)
  require poll(addr descriptor, 1, 0) == 1
  for batch in 0 ..< 4:
    let stamp = uint32(123 + batch * 18)
    for i in 0 ..< 16:
      let motion = sock.readExact(32)
      check motion[0] == '\6' and word(motion, 4) == stamp + uint32(i)
      check word(motion, 12) == window
    let button = sock.readExact(32)
    let key = sock.readExact(32)
    check button[0] == char(4 + batch mod 2) and button[1] == '\1'
    check word(button, 4) == stamp + 16 and word(button, 12) == window
    check key[0] == char(2 + batch mod 2) and key[1] == char(38)
    check word(key, 4) == stamp + 17 and word(key, 12) == window

proc checkHoverFrame(host: Process, path: string, popup: bool) =
  let (sock, window) = connectRaw(path)
  defer: sock.close()
  sock.mapRawWindow(window, 64, popup)
  sock.fence()
  host.send('h')
  require host.line() == "paused"
  require sock.readExact(32)[0] == '\6'

  # Queue the client's response while the host is paused after sending motion.
  var redraw = "\x02\0\4\0" # ChangeWindowAttributes
  redraw.add32(window); redraw.add32(2); redraw.add32(0x123456)
  redraw.add "\x3d\0\4\0" # ClearArea
  redraw.add32(window)
  for field in [0, 1, 3, 1]: redraw.add16(field)
  sock.send(redraw)
  let frame = host.frame()
  let expected = if popup: 0xff123456'u32 else: 0xffffffff'u32
  check frame[2 * 12 + 2] == expected
  sock.fence()
  check host.frame()[2 * 12 + 2] == 0xff123456'u32

proc checkDrawingBurst(host: Process, path: string) =
  let (sock, base) = connectRaw(path)
  defer: sock.close()
  let window = base
  let gc = base + 1
  sock.mapRawWindow(window)
  var setup = "\x37\0\4\0"
  setup.add32(gc); setup.add32(window); setup.add32(0)
  sock.send(setup)
  sock.fence()
  let before = host.revision()

  # Put every request in the socket before the host can read any of them.
  host.send('p')
  check host.line() == "paused"
  var draws = ""
  for i in 1 .. 12:
    draws.add "\x38\0\4\0"; draws.add32(gc); draws.add32(4)
    draws.add32(uint32(i)) # ChangeGC foreground
    draws.add "\x46\0\5\0"; draws.add32(window); draws.add32(gc)
    for field in [1, 1, 1, 1]: draws.add16(field)
  sock.send(draws)
  host.send('p')
  sock.fence()
  check host.revision() - before < 12
  check host.frame()[2 * 12 + 2] == 0xff00000c'u32

when defined(linux):
  proc occupyAbstract(path: string): SocketHandle =
    result = posix.socket(posix.AF_UNIX, posix.SOCK_STREAM, 0)
    if result == osInvalidSocket: raiseOSError(osLastError())
    var a: Sockaddr_un
    a.sun_family = TSa_Family(posix.AF_UNIX)
    for i, c in path: a.sun_path[i + 1] = c
    if posix.bindSocket(result, cast[ptr SockAddr](addr a), SockLen(2 + 1 + path.len)) != 0:
      let error = osLastError()
      discard posix.close(result)
      raiseOSError(error)

proc main() =
  let hostExe = absolutePath(paramStr(1))
  let clientExe = absolutePath(paramStr(2))
  let featuresExe = absolutePath(paramStr(3))
  let directory = createTempDir("lame-x11-", "", "/tmp")
  defer: removeDir(directory)
  var number = 30000 + getCurrentProcessId() mod 30000
  while fileExists("/tmp/.X" & $number & "-lock") or fileExists("/tmp/.X11-unix/X" & $number): inc number
  let path = "/tmp/.X11-unix/X" & $number
  let lock = "/tmp/.X" & $number & "-lock"
  let args = @[directory / "wl", $number]
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): env[k] = v
  env["DISPLAY"] = ":" & $number
  env["XAUTHORITY"] = directory / "xauth"
  suite "native X11":
    test "rendering, input, resource errors and display ownership":
      let host = child(hostExe, args)
      defer: host.stop()
      check host.line() == "ready"
      check parseInt(readFile(lock).strip()) == host.processID
      check getFilePermissions(path) == {fpUserRead, fpUserWrite}
      when defined(linux):
        var unavailable = false
        try:
          let probe = occupyAbstract(path)
          discard posix.close(probe)
        except OSError:
          unavailable = true
        check unavailable
      block:
        let collision = child(hostExe, @[directory / "other", $number])
        defer: collision.stop()
        check collision.waitForExit(5000) > 0
        check parseInt(readFile(lock).strip()) == host.processID
      checkErrorReply(path)
      block:
        let client = child(clientExe, env = env)
        defer: client.stop()
        for phase in ["mapped", "drawn", "uploaded", "unmapped", "remapped", "destroyed"]:
          check client.line() == phase
          check host.frame() == expected(phase)
          client.send('n')
        check client.waitForExit(5000) == 0
      block:
        let client = child(clientExe, env = env)
        defer: client.stop()
        check client.line() == "mapped"
        check host.frame() == expected("mapped")
        client.kill()
        discard client.waitForExit(5000)
        let deadline = epochTime() + 5
        var pixels = host.frame()
        while pixels != expected("destroyed") and epochTime() < deadline:
          pixels = host.frame()
        check pixels == expected("destroyed")
      block:
        let features = child(featuresExe, env = env)
        defer: features.stop()
        check features.line() == "input"
        host.send('i')
        check features.waitForExit(5000) == 0
      host.send('q')
      check host.waitForExit(5000) == 0
      check not fileExists(path) and not fileExists(lock)
      when defined(linux):
        let occupant = occupyAbstract(path)
        defer: discard posix.close(occupant)
        let collision = child(hostExe, args)
        defer: collision.stop()
        check collision.waitForExit(5000) > 0
        check not fileExists(path) and not fileExists(lock)
    test "small drawing bursts publish together in request order":
      let host = child(hostExe, args)
      defer: host.stop()
      require host.line() == "ready"
      checkDrawingBurst(host, path)
      host.send('q')
      check host.waitForExit(5000) == 0
    test "pointer input reaches the client before the next display step":
      let host = child(hostExe, args)
      defer: host.stop()
      require host.line() == "ready"
      checkInputBeforeNextStep(host, path)
      host.send('q')
      check host.waitForExit(5000) == 0
    test "only popup hover redraws are serviced before the cursor frame":
      let host = child(hostExe, args)
      defer: host.stop()
      require host.line() == "ready"
      checkHoverFrame(host, path, true)
      checkHoverFrame(host, path, false)
      host.send('q')
      check host.waitForExit(5000) == 0
    test "an existing filesystem entry is preserved":
      let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL, Mode(0o600))
      require fd >= 0
      defer: removeFile(path)
      var reserved = "reserved"
      require posix.write(fd, addr reserved[0], reserved.len) == reserved.len
      discard posix.close(fd)
      let collision = child(hostExe, args)
      defer: collision.stop()
      check collision.waitForExit(5000) > 0
      check readFile(path) == "reserved"
      check not fileExists(lock)

main()
