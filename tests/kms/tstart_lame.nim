## Exercise console launch modes with mock DRM, without acquiring a physical seat.
import std/[os, osproc, posix, streams, strutils, tempfiles, unittest]

{.passL: "-lutil".}
when defined(freebsd):
  const ptyHeader = "<libutil.h>"
else:
  const ptyHeader = "<pty.h>"
proc forkpty(master: var cint, name, term, size: pointer): Pid {.
  importc, header: ptyHeader.}

proc command(path, body: string) =
  writeFile(path, "#!/bin/sh\nset -eu\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc drain(fd: cint, output: var string) =
  var buffer: array[4096, char]
  for _ in 0 ..< 16:
    let count = posix.read(fd, addr buffer[0], buffer.len)
    if count <= 0: break
    for i in 0 ..< count: output.add(buffer[i])

var fixtureStopped {.volatile.}: Sig_atomic

proc stopFixture(signal: cint) {.noconv.} =
  fixtureStopped = 1

proc ptyFixture(role: string) =
  let probe = getEnv("LAME_TEST_PTY")
  case role
  of "--pty-console":
    # Keep the console open after the launcher releases the seat.
    signal(SIGINT, SIG_IGN)
    let child = startProcess(paramStr(2), args = commandLineParams()[2 .. ^1],
      options = {poParentStreams})
    let status = child.waitForExit()
    child.close()
    writeFile(probe / "launcher-status", $status & "\n")
    echo "launcher-exited-", status
    flushFile(stdout)
    var line: string
    if stdin.readLine(line):
      echo "console-read-", line
  of "seatd-launch":
    let child = startProcess(paramStr(2), args = commandLineParams()[2 .. ^1],
      options = {poParentStreams})
    let status = child.waitForExit()
    child.close()
    writeFile(probe / "seatd-status", $status & "\n")
    exitnow(cint(status))
  of "--pty-menu":
    writeFile(probe / "menu-ready", "")
    for _ in 0 ..< 500:
      if fileExists(probe / "probe"): break
      sleep(20)
    if not fileExists(probe / "probe"): quit 1
    var ch: char
    let tty = posix.open("/dev/tty", O_WRONLY or O_NOCTTY or O_NONBLOCK)
    if tty >= 0:
      discard posix.close(tty)
      writeFile(probe / "result", "opened the console\n")
    elif isatty(0) != 0 or posix.read(0, addr ch, 1) != 0:
      writeFile(probe / "result", "read from the console\n")
    else:
      echo "menu-stdout-leak"
      stderr.writeLine("menu-stderr-leak")
      flushFile(stdout)
      flushFile(stderr)
      writeFile(probe / "result", "isolated\n")
  of "xterm":
    signal(SIGTERM, stopFixture)
    writeFile(probe / "terminal-ready", "")
    while fixtureStopped == 0: sleep(20)
    writeFile(probe / "terminal-stopped", "")
  of "fluxbox":
    signal(SIGTERM, stopFixture)
    writeFile(probe / "runtime", getEnv("XDG_RUNTIME_DIR"))
    let menu = startProcess(getAppFilename(), args = ["--pty-menu"], options = {poParentStreams})
    menu.close()
    while fixtureStopped == 0 and not fileExists(probe / "exit-manager"): sleep(20)
    if fixtureStopped != 0: writeFile(probe / "manager-stopped", "")
  else:
    quit 1

type ExitMode = enum normal, crash, interrupt, hangup

proc handoff(root, launcher: string, mode: ExitMode) =
  let probe = root / $mode
  createDir(probe)
  putEnv("LAME_TEST_PTY", probe)
  delEnv("LAME_X11_WM")
  delEnv("LAME_DEV_CONTROL")
  var number = 30000 + getCurrentProcessId() mod 30000
  var info: Stat
  while lstat(("/tmp/.X" & $number & "-lock").cstring, info) == 0 or
      lstat(("/tmp/.X11-unix/X" & $number).cstring, info) == 0:
    inc number
  let lock = "/tmp/.X" & $number & "-lock"
  let socket = "/tmp/.X11-unix/X" & $number
  let console = getAppFilename()
  copyFileWithPermissions(console, root / "bin/xterm")
  copyFileWithPermissions(console, root / "bin/fluxbox")
  copyFileWithPermissions(console, root / "bin/seatd-launch")
  let command = @[launcher, "x11", "--x11-display", $number,
    "--drm", "/dev/null", "--connector", "DP-3"]
  let argv = allocCStringArray(
    if mode == hangup: command
    else: @[console, "--pty-console"] & command)
  defer: deallocCStringArray(argv)
  var fd: cint
  let pid = forkpty(fd, nil, nil, nil)
  require pid >= 0
  if pid == 0:
    discard execv(argv[0], argv)
    exitnow(127)
  defer:
    writeFile(probe / "probe", "")
    writeFile(probe / "exit-manager", "")
    if fd >= 0: discard posix.close(fd)
    var status: cint
    if waitpid(pid, status, WNOHANG) == 0:
      discard kill(pid, SIGTERM)
      discard waitpid(pid, status, 0)
  require fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK) >= 0
  var output = ""
  template waitFor(condition: untyped) =
    block:
      for _ in 0 ..< 500:
        if fd >= 0: fd.drain(output)
        if condition: break
        sleep(10)
      if not (condition): echo output
      require condition

  waitFor(fileExists(probe / "menu-ready") and fileExists(probe / "terminal-ready"))
  let expected = case mode
    of normal: 0
    of crash: 137
    of interrupt: 130
    of hangup: 129
  case mode
  of crash:
    let compositor = Pid(parseInt(readFile(lock).strip()))
    require kill(compositor, SIGKILL) == 0
  of normal:
    writeFile(probe / "exit-manager", "")
  of interrupt:
    var controlC = '\x03'
    require posix.write(fd, addr controlC, 1) == 1
  of hangup:
    discard posix.close(fd)
    fd = -1
  if mode == hangup:
    var status: cint
    var exited = false
    # waitpid consumes the status, so remember success between condition checks.
    template launcherExited(): bool =
      block:
        if not exited: exited = waitpid(pid, status, WNOHANG) == pid
        exited
    waitFor(launcherExited())
    check WIFEXITED(status) and WEXITSTATUS(status) == expected
  else:
    waitFor(fileExists(probe / "launcher-status") and getFileSize(probe / "launcher-status") > 0)
    check readFile(probe / "launcher-status").strip() == $expected
  check readFile(probe / "seatd-status").strip() == $expected
  if mode != normal:
    check fileExists(probe / "manager-stopped")
  check fileExists(probe / "terminal-stopped")
  check not dirExists(readFile(probe / "runtime").strip())
  check lstat(lock.cstring, info) < 0
  check lstat(socket.cstring, info) < 0
  # The menu command is still alive and attempts I/O after session teardown.
  writeFile(probe / "probe", "")
  waitFor(fileExists(probe / "result") and getFileSize(probe / "result") > 0)
  check readFile(probe / "result").strip() == "isolated"
  if fd >= 0:
    var message = "shell-keystrokes\n"
    require posix.write(fd, addr message[0], message.len) == message.len
    waitFor("console-read-shell-keystrokes" in output)
    check "menu-stdout-leak" notin output
    check "menu-stderr-leak" notin output

proc main() =
  disableParamFiltering()

  let mock = absolutePath(paramStr(1))
  let executable = absolutePath(paramStr(2))
  let mode = if paramCount() > 2: paramStr(3) else: "wayland"
  let root = createTempDir("lame launcher ", "")
  defer: removeDir(root)
  for name in ["tools", "build", "bin"]: createDir(root / name)
  copyFile("tools/start-lame.sh", root / "tools/start-lame.sh")
  setFilePermissions(root / "tools/start-lame.sh", {fpUserRead, fpUserWrite, fpUserExec})
  copyFileWithPermissions(executable, root / "build/startlame")
  createSymlink(mock, root / "build/lame-standalone")
  command(root / "bin/seatd-launch", """
  touch "$LAME_TEST_SEAT_REPORT"
  test "$LIBSEAT_BACKEND" = seatd
  test "$1" = --
  shift
  exec "$@"
  """)
  command(root / "bin/foot", """
  test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
  test -z "${WAYLAND_SOCKET+x}"
  test -z "${DISPLAY+x}"
  test "$XDG_SESSION_TYPE" = wayland
  printf '%s\n' "$XDG_RUNTIME_DIR" > "$LAME_TEST_FOOT_REPORT"
  """)
  command(root / "bin/xterm", """
  test "$DISPLAY" = ":$LAME_TEST_DISPLAY"
  test "$XDG_SESSION_TYPE" = x11
  test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
  printf xterm > "$LAME_TEST_XTERM_REPORT"
  """)
  command(root / "bin/fluxbox", """
  test "$DISPLAY" = ":$LAME_TEST_DISPLAY"
  test "$XDG_SESSION_TYPE" = x11
  test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
  test -z "${WAYLAND_SOCKET+x}"
  if IFS= read -r line; then exit 1; fi
  printf 'menu app stdout\n'
  printf 'menu app stderr\n' >&2
  grep -qx 'menu app stdout' "$XDG_RUNTIME_DIR/window-manager.log"
  grep -qx 'menu app stderr' "$XDG_RUNTIME_DIR/window-manager.log"
  printf '%s\n' "$XDG_RUNTIME_DIR" > "$LAME_TEST_WM_REPORT"
  i=0
  while [ ! -f "$LAME_TEST_XTERM_REPORT" ]; do
    i=$((i + 1)); [ "$i" -lt 100 ] || exit 1
    sleep 0.05
  done
  """)
  putEnv("PATH", root / "bin" & ":" & getEnv("PATH"))
  let configDir = root / "config"
  let config = configDir / "lame/window-managers.json"
  createDir(config.parentDir)
  putEnv("XDG_CONFIG_HOME", configDir)
  putEnv("LAME_TEST_SEAT_REPORT", root / "seat-report")
  putEnv("WAYLAND_SOCKET", "9")
  putEnv("DISPLAY", ":should-be-unset")
  putEnv("LAME_TEST_FOOT_REPORT", root / "foot-report")
  putEnv("LAME_TEST_XTERM_REPORT", root / "xterm-report")
  putEnv("LAME_TEST_WM_REPORT", root / "wm-report")
  delEnv("LAME_X11_WM")
  delEnv("LAME_WAYLAND_WM")
  let launcher = root / "tools/start-lame.sh"

  proc launch(args: seq[string]): tuple[output: string, exitCode: int] =
    let p = startProcess(launcher, workingDir = root / "bin", args = args,
      options = {poStdErrToStdOut})
    defer: p.close()
    result.exitCode = p.waitForExit(10000)
    if result.exitCode == -1:
      p.terminate()
      discard p.waitForExit(2000)
      result.output = "launcher timed out"
    else:
      result.output = p.outputStream.readAll()

  suite "console launcher":
    if mode == "x11":
      test "X11 defaults to display 91":
        # A stub inspects the arguments without opening display 91.
        removeFile(root / "build/lame-standalone")
        command(root / "build/lame-standalone", """
  test "$DISPLAY" = :91
  test "$1" = --x11-display
  test "$2" = 91
  printf ok > "$LAME_TEST_DEFAULT_REPORT"
  exit 1
  """)
        putEnv("LAME_TEST_DEFAULT_REPORT", root / "default-report")
        let res = launch(@["x11", "--drm", "/dev/null"])
        check res.exitCode != 0
        check fileExists(root / "default-report")
        removeFile(root / "build/lame-standalone")
        createSymlink(mock, root / "build/lame-standalone")
      test "X11 starts its window manager and xterm, and cleans up when the manager exits":
        # Pick an unused isolated display.
        var number = 30000 + getCurrentProcessId() mod 30000
        while fileExists("/tmp/.X" & $number & "-lock") or
            fileExists("/tmp/.X11-unix/X" & $number): inc number
        putEnv("LAME_TEST_DISPLAY", $number)
        let res = launch(@["x11", "--x11-display", $number, "--drm", "/dev/null", "--connector", "DP-3"])
        check res.exitCode == 0
        check "menu app" notin res.output
        if res.exitCode != 0: echo res.output
        check fileExists(root / "wm-report")
        check fileExists(root / "xterm-report")
        check not fileExists(root / "foot-report")
        if fileExists(root / "wm-report"):
          check not dirExists(readFile(root / "wm-report").strip())
        check not fileExists("/tmp/.X" & $number & "-lock")
        check not fileExists("/tmp/.X11-unix/X" & $number)
      test "an occupied X11 display never starts clients":
        removeFile(root / "wm-report")
        removeFile(root / "xterm-report")
        var number = 30000 + getCurrentProcessId() mod 30000
        var fd = -1.cint
        var path = ""
        for unused in 0 ..< 1000:
          path = "/tmp/.X11-unix/X" & $number
          fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL, Mode(0o600))
          if fd >= 0: break
          if osLastError().int32 != EEXIST: raiseOSError(osLastError())
          inc number
        require fd >= 0
        discard posix.close(fd)
        defer: removeFile(path)
        putEnv("LAME_TEST_DISPLAY", $number)
        let res = launch(@["x11", "--x11-display", $number, "--drm", "/dev/null", "--connector", "DP-3"])
        check res.exitCode != 0
        check fileExists(path)
        check not fileExists(root / "wm-report")
        check not fileExists(root / "xterm-report")
        check not fileExists(root / "foot-report")
      test "X11 selects a JSON executable and respects a one-session override":
        let number = getEnv("LAME_TEST_DISPLAY")
        let args = @["x11", "--x11-display", number, "--drm", "/dev/null", "--connector", "DP-3"]
        command(root / "bin/test wm", """
  test "$DISPLAY" = ":$LAME_TEST_DISPLAY"
  printf chosen > "$LAME_TEST_WM_REPORT"
  """)
        writeFile(config, """{"x11":"test wm","wayland":"builtin"}""")
        let chosen = launch(args)
        check chosen.exitCode == 0
        check readFile(root / "wm-report") == "chosen"
        removeFile(root / "wm-report")
        putEnv("LAME_X11_WM", "fluxbox")
        let overridden = launch(args)
        check overridden.exitCode == 0
        check readFile(root / "wm-report") != "chosen"
        removeFile(config)
      test "a surviving menu command stays off the console after normal exit":
        handoff(root, launcher, normal)
      test "a compositor crash stops the clients and returns the console":
        handoff(root, launcher, crash)
      test "Ctrl+C lets the seat wrapper collect the desktop exit status":
        handoff(root, launcher, interrupt)
      test "terminal hangup lets the seat wrapper collect the desktop exit status":
        handoff(root, launcher, hangup)
    elif mode == "external":
      test "a configured tiler receives the private manager socket and stops with Foot":
        let alternate = root / "other config.json"
        writeFile(config, """{"wayland":"builtin"}""")
        writeFile(alternate, """{"wayland":"lame-tiler"}""")
        command(root / "build/lame-tiler", """
  test "$1" = "$XDG_RUNTIME_DIR/wm"
  test -S "$1"
  test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
  trap 'test -S "$1"; echo stopped > "$LAME_TEST_WM_REPORT"; exit 0' TERM
  echo running > "$LAME_TEST_WM_REPORT"
  while [ -S "$1" ]; do sleep 0.05; done
  """)
        command(root / "bin/foot", """
  i=0
  until [ -f "$LAME_TEST_WM_REPORT" ]; do
    i=$((i + 1)); [ "$i" -lt 100 ] || exit 1
    sleep 0.05
  done
  printf '%s\n' "$XDG_RUNTIME_DIR" > "$LAME_TEST_FOOT_REPORT"
  """)
        let res = launch(@["wayland", "--config", alternate, "--drm", "/dev/null", "--connector", "DP-3"])
        check res.exitCode == 0
        if res.exitCode != 0: echo res.output
        check readFile(root / "wm-report").strip() == "stopped"
        check not dirExists(readFile(root / "foot-report").strip())
    else:
      test "invalid or unavailable managers fail before opening the seat":
        for data in ["{", "[]", """{"wayland": false}""", """{"wayland": ""}""",
                     """{"wayland":"builtin","wayland":"other"}""",
                     """{"wayland":"missing-lame-test-manager"}""", """{"wayland":"/tmp"}""",
                     """{"wayland":"builtin"} trailing""", """{"unknown":"test"}"""]:
          writeFile(config, data)
          let res = launch(@["wayland"])
          check res.exitCode != 0
          check not fileExists(root / "seat-report")
        removeFile(config)
      test "Wayland starts Foot and removes its runtime directory":
        let res = launch(@["wayland", "--drm", "/dev/null", "--connector", "DP-3"])
        check res.exitCode == 0
        if res.exitCode != 0: echo res.output
        require fileExists(root / "foot-report")
        check not dirExists(readFile(root / "foot-report").strip())
      test "a failed compositor never starts Foot":
        removeFile(root / "foot-report")
        let missing = root / "missing-card"
        let res = launch(@["--drm", missing])
        check res.exitCode != 0
        check missing in res.output
        check not fileExists(root / "foot-report")

if paramCount() > 0 and paramStr(1) in ["--pty-menu", "--pty-console"]:
  ptyFixture(paramStr(1))
elif getAppFilename().extractFilename() in ["xterm", "fluxbox", "seatd-launch"] and
    existsEnv("LAME_TEST_PTY"):
  ptyFixture(getAppFilename().extractFilename())
else:
  main()
