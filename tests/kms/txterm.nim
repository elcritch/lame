## Run xterm against mock DRM so scrolling uses LAME's native X11 server.
import std/[os, osproc, posix, streams, tempfiles, unittest]

proc stop(child: Process) =
  if child.running():
    child.terminate()
    if child.waitForExit(3000) == -1:
      child.kill()
      discard child.waitForExit()
  child.close()

proc main() =
  disableParamFiltering()
  let mock = absolutePath(paramStr(1))
  let client = absolutePath(paramStr(2))
  let root = createTempDir("lame-xterm-", "")
  defer: removeDir(root)
  var number = 35000 + getCurrentProcessId() mod 25000
  var info: Stat
  while lstat(("/tmp/.X" & $number & "-lock").cstring, info) == 0 or
      lstat(("/tmp/.X11-unix/X" & $number).cstring, info) == 0:
    inc number

  putEnv("XDG_RUNTIME_DIR", root)
  putEnv("XAUTHORITY", root / "xauth")
  putEnv("DISPLAY", ":" & $number)
  delEnv("LAME_DEV_CONTROL")
  putEnv("ENV", "/dev/null")
  putEnv("PS1", "ready> ")

  suite "xterm on native X11":
    test "scrolling commands execute and redraw the prompt":
      let display = startProcess(mock, workingDir = root, args = [
        "--drm", "/dev/null", "--connector", "DP-3", "--socket",
        root / "wayland", "--x11-display", $number], options = {poStdErrToStdOut})
      defer: display.stop()
      var ready = false
      let socket = "/tmp/.X11-unix/X" & $number
      for _ in 0 ..< 500:
        if lstat(socket.cstring, info) == 0 and S_ISSOCK(info.st_mode):
          ready = true
          break
        if not display.running(): break
        sleep(10)
      require ready

      let xterm = startProcess("xterm", workingDir = root, args = [
        "-title", "LAME scroll test", "-geometry", "40x4+12+44", "-fn", "fixed",
        "-xrm", "XTerm*allowSendEvents: true", "-xrm", "XTerm*cursorBlink: false",
        "-xrm", "XTerm*faceName:", "-e", "/bin/sh", "-c",
        "printf '\\033[4;1H'; exec /bin/sh -i"], options = {poUsePath, poStdErrToStdOut})
      defer: xterm.stop()
      let probe = startProcess(client, workingDir = root, options = {poStdErrToStdOut})
      defer: probe.stop()
      let code = probe.waitForExit(30000)
      if code > 0: echo probe.outputStream.readAll()
      check code == 0

main()
