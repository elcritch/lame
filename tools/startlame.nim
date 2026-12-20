## Run a LAME desktop on the current console under a private seatd instance.
import std/[monotimes, os, posix, strutils, times]
import ../examples/kms/managerconfig

const
  Usage = "Usage: startlame [x11|wayland] [--config FILE] [--x11-display NUMBER] [standalone options]"
  DefaultDevices = [
    "--drm", "/dev/dri/card0", "--connector", "Virtual-1",
    "--input", "/dev/input/event3", "--input", "/dev/input/event4",
    "--input", "/dev/input/event5",
  ]

type
  Child = object
    pid: Pid
    status: cint

  DisplayFiles = object
    socketPath, lockPath: string
    socket, lock: Stat
    owned: bool

var stopSignal {.volatile.}: Sig_atomic

proc requestStop(signal: cint) {.noconv.} =
  stopSignal = Sig_atomic(signal)

proc fail(message: string) {.noreturn.} =
  raise newException(ValueError, message)

proc executable(name: string): string =
  let path = findExe(name)
  if path.len == 0:
    fail("Cannot find executable " & name & ". Check your configuration and PATH.")
  absolutePath(path)

proc launch(program: string, args: seq[string], log = "", detached = false): Child =
  let argv = allocCStringArray(@[program] & args)
  defer: deallocCStringArray(argv)
  let path = program.cstring
  # The compositor inherits the seat's console. GUI clients get a separate
  # session and their own descriptors, which their menu commands inherit.
  var input, output = -1.cint
  defer:
    if input >= 0: discard posix.close(input)
    if output >= 0: discard posix.close(output)
  if log.len != 0:
    input = posix.open("/dev/null", O_RDONLY or O_CLOEXEC)
    if input < 0: raiseOSError(osLastError(), "/dev/null")
    output = posix.open(log.cstring, O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC, Mode(0o600))
    if output < 0: raiseOSError(osLastError(), log)

  result.pid = fork()
  if result.pid < 0: raiseOSError(osLastError(), program)
  if result.pid == 0:
    # Keep the child path allocation-free until exec.
    if (detached or input >= 0) and setsid() < 0:
      exitnow(126)
    if input >= 0:
      if dup2(input, 0) < 0 or dup2(output, 1) < 0 or dup2(output, 2) < 0:
        exitnow(126)
    discard execv(path, argv)
    exitnow(127)

proc running(child: var Child): bool =
  if child.pid == 0: return false
  var waited = waitpid(child.pid, child.status, WNOHANG)
  while waited < 0 and errno == EINTR:
    waited = waitpid(child.pid, child.status, WNOHANG)
  if waited == 0: return true
  if waited < 0: raiseOSError(osLastError(), "waitpid")
  child.pid = 0

proc code(child: Child): int =
  if WIFEXITED(child.status): int(WEXITSTATUS(child.status))
  else: 128 + int(WTERMSIG(child.status))

proc stop(child: var Child) =
  if not child.running(): return
  discard kill(child.pid, SIGTERM)
  let deadline = getMonoTime() + initDuration(seconds = 2)
  while child.running():
    if getMonoTime() >= deadline:
      discard kill(child.pid, SIGKILL)
      while waitpid(child.pid, child.status, 0) < 0:
        if errno != EINTR: raiseOSError(osLastError(), "waitpid")
      child.pid = 0
      break
    sleep(20)

proc isSocket(path: string): bool =
  var info: Stat
  lstat(path.cstring, info) == 0 and S_ISSOCK(info.st_mode)

proc ready(socket, managerSocket: string, pid: Pid, files: var DisplayFiles): bool =
  if not isSocket(socket) or (managerSocket.len > 0 and not isSocket(managerSocket)):
    return false
  if files.socketPath.len == 0: return true
  if lstat(files.socketPath.cstring, files.socket) != 0 or
      not S_ISSOCK(files.socket.st_mode) or files.socket.st_uid != geteuid() or
      lstat(files.lockPath.cstring, files.lock) != 0 or
      not S_ISREG(files.lock.st_mode) or files.lock.st_uid != geteuid():
    return false
  try:
    files.owned = readFile(files.lockPath).strip() == $pid
  except IOError, OSError:
    return false
  files.owned

proc clean(files: DisplayFiles) =
  if not files.owned: return
  # A killed compositor cannot unlink its X11 files. Leave any replacements
  # made by another server alone.
  for (path, original) in [(files.socketPath, files.socket), (files.lockPath, files.lock)]:
    var current: Stat
    if lstat(path.cstring, current) == 0 and current.st_dev == original.st_dev and
        current.st_ino == original.st_ino:
      discard unlink(path.cstring)

proc reportFailure(name: string, status: int, log = "") =
  stderr.writeLine(name, " exited with status ", status, ".")
  if log.len == 0: return
  var file: File
  if open(file, log):
    defer: file.close()
    let size = file.getFileSize()
    let length = int(min(size, 4096))
    file.setFilePos(size - length)
    var tail = newString(length)
    tail.setLen(file.readChars(tail))
    stderr.write(tail)

proc stopStatus(fd: cint): int =
  if stopSignal != 0:
    return 128 + int(stopSignal)
  var requested: uint8
  let count = posix.read(fd, addr requested, 1)
  if count > 0:
    return 128 + int(requested)
  if count == 0:
    return 128 + int(SIGTERM)
  if errno notin [EAGAIN, EWOULDBLOCK, EINTR]:
    raiseOSError(osLastError(), "reading the launcher shutdown pipe")
  0

proc runSession(args: seq[string], stopFd: cint): int =
  if args.len < 6 or args[0] notin ["x11", "wayland"]:
    fail(Usage)
  let mode = args[0]
  let wm = args[1]
  let terminal = args[2]
  let display = args[3]
  let lame = args[4]
  for sig in [SIGHUP, SIGINT, SIGTERM]:
    signal(sig, requestStop)
  if fcntl(stopFd, F_SETFD, FD_CLOEXEC) < 0:
    raiseOSError(osLastError(), "configuring the launcher shutdown pipe")
  defer: discard posix.close(stopFd)

  var runtime = "/tmp/lame.XXXXXX"
  prepareMutation(runtime)
  if mkdtemp(runtime.cstring) == nil:
    raiseOSError(osLastError(), runtime)
  defer: removeDir(runtime)
  putEnv("XDG_RUNTIME_DIR", runtime)
  putEnv("WAYLAND_DISPLAY", "lame-standalone")
  delEnv("WAYLAND_SOCKET")
  if display.len == 0: delEnv("DISPLAY")
  else: putEnv("DISPLAY", ":" & display)
  putEnv("XDG_SESSION_TYPE", mode)

  let socket = runtime / "lame-standalone"
  let wmLog = runtime / "window-manager.log"
  let terminalLog = runtime / "terminal.log"
  let managerSocket = if mode == "wayland" and wm.len > 0: runtime / "wm" else: ""
  var compositorArgs = args[5 .. ^1] & @["--socket", socket]
  if managerSocket.len > 0:
    compositorArgs.add(["--window-manager-socket", managerSocket])

  var files: DisplayFiles
  if display.len > 0:
    files.socketPath = "/tmp/.X11-unix/X" & display
    files.lockPath = "/tmp/.X" & display & "-lock"
  defer: files.clean()
  var compositor = launch(lame, compositorArgs)
  defer: compositor.stop()
  while true:
    let status = stopStatus(stopFd)
    if status != 0: return status
    if not compositor.running():
      stderr.writeLine("LAME exited before the display was ready.")
      return max(1, compositor.code())
    if ready(socket, managerSocket, compositor.pid, files): break
    sleep(50)

  var manager, term: Child
  defer: manager.stop()
  defer: term.stop()
  let startupStatus = stopStatus(stopFd)
  if startupStatus != 0: return startupStatus
  if mode == "x11":
    term = launch(terminal, @["-geometry", "80x24+40+40"], terminalLog)
    manager = launch(wm, @[], wmLog)
  else:
    if wm.len > 0:
      manager = launch(wm, @[managerSocket], wmLog)
    term = launch(terminal, @[], terminalLog)

  while true:
    let shutdownStatus = stopStatus(stopFd)
    if shutdownStatus != 0: return shutdownStatus
    if not compositor.running():
      reportFailure("LAME", compositor.code())
      return max(1, compositor.code())
    if manager.pid != 0 and not manager.running():
      let status = manager.code()
      if status != 0: reportFailure(wm, status, wmLog)
      if mode == "x11": return status
    if term.pid != 0 and not term.running():
      let status = term.code()
      if status != 0: reportFailure(terminal, status, terminalLog)
      if mode == "wayland": return status
    sleep(50)

proc superviseSeat(seat: string, args: seq[string]): int =
  # Keep the launcher in the console's foreground group. seatd-launch sits in
  # a separate session so terminal signals cannot interrupt seatd cleanup.
  # The writer belongs only to this process. EOF also stops the session if
  # the launcher itself dies before forwarding a signal.
  for sig in [SIGHUP, SIGINT, SIGTERM]:
    signal(sig, requestStop)
  var descriptors: array[2, cint]
  if pipe(descriptors) < 0:
    raiseOSError(osLastError(), "creating the launcher shutdown pipe")
  let input = descriptors[0]
  var output = descriptors[1]
  var inputOpen = true
  defer:
    if inputOpen: discard posix.close(input)
    if output >= 0: discard posix.close(output)
  if fcntl(input, F_SETFL, O_NONBLOCK) < 0 or fcntl(output, F_SETFD, FD_CLOEXEC) < 0:
    raiseOSError(osLastError(), "configuring the launcher shutdown pipe")
  if stopSignal != 0: return 128 + int(stopSignal)
  var wrapper = launch(seat, @["--", getAppFilename(), "--seat-session", $input] & args,
    detached = true)
  discard posix.close(input)
  inputOpen = false
  signal(SIGPIPE, SIG_IGN)
  while wrapper.running():
    if stopSignal != 0 and output >= 0:
      var requested = uint8(stopSignal)
      discard posix.write(output, addr requested, 1)
      discard posix.close(output)
      output = -1
    sleep(50)
  wrapper.code()

proc startDesktop(args: seq[string]): int =
  var i = 0
  var mode = "wayland"
  if args.len > 0 and not args[0].startsWith('-'):
    mode = args[0]
    inc i
    if mode notin ["x11", "wayland"]: fail(Usage)

  let dir = getAppDir()
  let lame = dir / "lame-standalone"
  if not fileExists(lame):
    fail("Build " & lame & " first using docs/standalone.md.")
  discard executable(lame)
  let configDir = getEnv("XDG_CONFIG_HOME")
  var config = (if configDir.len > 0: configDir else: getHomeDir() / ".config") /
    "lame/window-managers.json"
  var explicitConfig = false
  var display = ""
  while i < args.len and args[i] in ["--config", "--x11-display"]:
    let option = args[i]
    inc i
    if i == args.len or args[i].len == 0: fail("Missing value after " & option & ".")
    if option == "--config":
      config = args[i]
      explicitConfig = true
    else:
      display = args[i]
    inc i

  var selected = ""
  if explicitConfig or fileExists(config) or dirExists(config) or symlinkExists(config):
    if not fileExists(config): fail("Cannot read window manager configuration " & config)
    selected = configuredManager(mode, config)
  var wm, terminal: string
  if mode == "x11":
    wm = getEnv("LAME_X11_WM")
    if wm.len == 0: wm = if selected.len > 0: selected else: "fluxbox"
    terminal = executable("xterm")
    if display.len == 0: display = "91"
  else:
    wm = getEnv("LAME_WAYLAND_WM")
    if wm.len == 0: wm = if selected.len > 0: selected else: "builtin"
    terminal = executable("foot")
    if wm == "builtin": wm = ""
    if wm == "lame-tiler": wm = dir / wm
  if wm.len > 0: wm = executable(wm)

  var compositorArgs = if i < args.len: args[i .. ^1] else: @DefaultDevices
  if display.len > 0:
    if display.len > 5 or (display.len > 1 and display[0] == '0') or
        not display.allCharsInSet(Digits) or parseInt(display) > 65535:
      fail("Specify a decimal X11 display number from 0 to 65535 without leading zeros.")
    compositorArgs = @["--x11-display", display] & compositorArgs

  let seat = executable("seatd-launch")
  putEnv("LIBSEAT_BACKEND", "seatd")
  superviseSeat(seat, @[mode, wm, terminal, display, lame] & compositorArgs)

proc exitWithStatus(status: int) {.noreturn.} =
  flushFile(stdout)
  flushFile(stderr)
  # Preserve the conventional 128 + signal status on Nim 2.2.
  exitnow(cint(status))

when isMainModule:
  try:
    let args = commandLineParams()
    if args in [@["--help"], @["-h"]]:
      echo Usage
    elif args.len >= 2 and args[0] == "--seat-session":
      let fd = parseInt(args[1])
      if fd < 3 or fd > int(cint.high): fail(Usage)
      exitWithStatus(runSession(args[2 .. ^1], cint(fd)))
    else:
      exitWithStatus(startDesktop(args))
  except CatchableError as error:
    stderr.writeLine(error.msg)
    quit(1)
