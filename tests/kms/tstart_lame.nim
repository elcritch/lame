## Exercise console launch modes with mock DRM, without acquiring a physical seat.
import std/[os, osproc, posix, streams, strutils, tempfiles, unittest]

proc command(path, body: string) =
  writeFile(path, "#!/bin/sh\nset -eu\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc main() =
  disableParamFiltering()

  let mock = absolutePath(paramStr(1))
  let x11Mode = paramCount() > 1 and paramStr(2) == "x11"
  let root = createTempDir("lame launcher ", "")
  defer: removeDir(root)
  for name in ["tools", "build", "bin"]: createDir(root / name)
  copyFile("tools/start-lame.sh", root / "tools/start-lame.sh")
  setFilePermissions(root / "tools/start-lame.sh", {fpUserRead, fpUserWrite, fpUserExec})
  createSymlink(mock, root / "build/lame-standalone")
  command(root / "bin/seatd-launch", """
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
  printf '%s\n' "$XDG_RUNTIME_DIR" > "$LAME_TEST_WM_REPORT"
  i=0
  while [ ! -f "$LAME_TEST_XTERM_REPORT" ]; do
    i=$((i + 1)); [ "$i" -lt 100 ] || exit 1
    sleep 0.05
  done
  """)
  putEnv("PATH", root / "bin" & ":" & getEnv("PATH"))
  putEnv("WAYLAND_SOCKET", "9")
  putEnv("DISPLAY", ":should-be-unset")
  putEnv("LAME_TEST_FOOT_REPORT", root / "foot-report")
  putEnv("LAME_TEST_XTERM_REPORT", root / "xterm-report")
  putEnv("LAME_TEST_WM_REPORT", root / "wm-report")
  delEnv("LAME_X11_WM")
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
    if x11Mode:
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
    else:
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

main()
