when defined(nimony) and (defined(linux) or defined(bsd)):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas

  import std/[cmdline, envvars, options, os, strutils]
  from std/posix/posix import Pid, waitpid
  import lame/[server, transport, wire]
  import lame/private/[oscompat, posixcompat]
  import ./fixtures/localclient
  import ../examples/waylandhelper

  const
    clipboardName = "ext_data_control_manager_v1"
    lockerName = "ext_session_lock_manager_v1"

  let
    F_DUPFD {.importc, header: "<fcntl.h>".}: cint
    SIG_IGN {.importc, header: "<signal.h>".}: Sighandler
    WNOHANG {.importc, header: "<sys/wait.h>".}: cint
    ECHILD {.importc, header: "<errno.h>".}: cint

  proc getpid(): Pid {.importc, header: "<unistd.h>".}
  proc rename(oldPath, newPath: cstring): cint {.importc, header: "<stdio.h>".}

  proc waitReadable(peer: Transport) {.lameRaises.} =
    var ready = TPollfd(fd: peer.socketFd(), events: POLLIN)
    check poll(addr ready, Tnfds(1), 250) >= 0
    discard peer.readAvailable()

  proc scanInt(value: string): int =
    try:
      result = parseInt(value)
    except ErrorCode:
      assert false

  proc probe() {.lameRaises.} =
    check paramCount() == 7
    check getEnv("WAYLAND_SOCKET") == "3"
    check getEnv("WAYLAND_DISPLAY") == paramStr(2)
    check paramStr(5) == "argument with spaces"
    check paramStr(6).len == 0
    check fcntl(3, F_GETFD) == 0
    let inheritedFd = cint(scanInt(paramStr(4)))
    check fcntl(inheritedFd, F_GETFD) == -1
    let stubborn = paramStr(7) == "ignore SIGTERM"
    if stubborn:
      discard signal(SIGTERM, SIG_IGN)
    let peer = newTransport(3)
    defer:
      peer.close()
    peer.request(1, 1, [2'u32])
    peer.request(1, 0, [3'u32])
    peer.flush()
    var clipboard, locker = 0'u32
    var done = false
    for attempt in 0 ..< 20:
      peer.waitReadable()
      while peer.peekHeader().isSome and not done:
        let header = peer.peekHeader().get()
        var pos = HeaderSize
        case header.objectId
        of 2:
          let bytes = peer.event(2, 0)
          let globalId = bytes.readUint(pos)
          let iface = bytes.readString(pos)
          if iface == clipboardName:
            clipboard = globalId
          elif iface == lockerName:
            locker = globalId
        of 3:
          discard peer.event(3, 0)
          done = true
        else:
          assert false
      if done:
        break
    check done
    let role = paramStr(1)
    check (clipboard != 0) == (role == clipboardName)
    check (locker != 0) == (role == lockerName)

    peer.bindGlobal(if clipboard != 0: clipboard else: locker, role, 4)
    if locker != 0:
      peer.request(4, 1, [5'u32]) # ext_session_lock_manager_v1.lock
    let callback = if locker != 0: 6'u32 else: 5'u32
    peer.request(1, 0, [callback])
    peer.flush()
    done = false
    for attempt in 0 ..< 20:
      peer.waitReadable()
      while peer.peekHeader().isSome and not done:
        let header = peer.peekHeader().get()
        if header.objectId == 1:
          discard peer.event(1, 1) # delete_id, rather than a protocol error
        elif header.objectId == callback:
          discard peer.event(callback, 0)
          done = true
        else:
          assert false
      if done:
        break
    check done

    var report = paramStr(3)
    var pending = report & ".tmp"
    let file = open(pending, fmWrite)
    file.writeLine($getpid())
    file.close()
    check rename(pending.toCString, report.toCString) == 0
    if stubborn:
      while true:
        sleep(1000)

  if paramCount() > 0:
    try:
      probe()
    except LameError as err:
      quit err.msg, 1
    quit 0

  proc testHelper(role: string, stubborn: bool) {.lameRaises.} =
    try:
      let directory = createTempDir("lame-helper-", "")
      defer:
        removeDir(directory)
      let socketPath = directory / "display"
      let reportPath = directory / "report"
      let display = newDisplayServer(socketPath, enableInput = true)
      defer:
        display.close()
      var helper = WaylandHelper()
      defer:
        helper.terminate()

      let leakFd = fcntl(2, F_DUPFD, 100.cint)
      check leakFd >= 100
      defer:
        discard posixcompat.close(leakFd)
      putEnv("WAYLAND_SOCKET", "41")
      putEnv("WAYLAND_DISPLAY", "/stale-wayland-display")
      let fd = helper.launch(
        getAppFilename().absolutePath(),
        socketPath,
        [
          role,
          socketPath,
          reportPath,
          $leakFd,
          "argument with spaces",
          "",
          if stubborn: "ignore SIGTERM" else: "exit",
        ],
      )
      check fcntl(fd, F_GETFD) == FD_CLOEXEC
      if role == clipboardName:
        display.attachClipboardManager(fd)
      else:
        display.attachSessionLocker(fd)
      check helper.running()
      var pid = Pid(0)
      for attempt in 0 ..< 200:
        display.step(20)
        if fileExists(reportPath):
          let file = open(reportPath)
          let line = file.readLine()
          file.close()
          if line.len != 0:
            pid = Pid(scanInt(line))
            break
      check pid > 0
      if stubborn:
        check not helper.reap()
        helper.terminate()
      else:
        var exited = false
        var succeeded = false
        for attempt in 0 ..< 200:
          display.step(20)
          if helper.reap(succeeded):
            exited = true
            break
        check exited
        check succeeded
      check not helper.running()
      check not helper.reap()
      var status = 0.cint
      check waitpid(pid, status, WNOHANG) == Pid(-1)
      check lastErrno() == ECHILD
      display.step(0)
      check display.clientCount() == 0
      if role == lockerName:
        check display.sessionLocked()
    except ErrorCode as err:
      quit $err, 1

  suite "Private Wayland helper":
    test "exec receives its clipboard role and no other inherited descriptors":
      testHelper(clipboardName, false)

    test "stop kills an unresponsive session locker and reaps it":
      testHelper(lockerName, true)

    test "an unsuccessful executable launch leaves the helper reusable":
      var helper = WaylandHelper()
      expect LameOsError:
        discard helper.launch("/nonexistent/lame-test-helper", "/display", [])
      check not helper.running()
      check not helper.reap()
      helper.terminate()
