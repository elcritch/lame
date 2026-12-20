## Run the stdio adapter against an isolated mock display and a real lock peer.
import std/[base64, json, os, osproc, posix, streams, strutils, tempfiles, unittest]
import ../../examples/kms/devprotocol

proc absent(path: string): bool =
  # fileExists only recognizes regular files.
  var status: Stat
  lstat(path.cstring, status) == -1 and errno == ENOENT

proc stop(child: Process) =
  if child.running():
    child.terminate()
    if child.waitForExit(3000) == -1:
      child.kill()
      discard child.waitForExit()
  child.close()

proc waitForFile(path: string) =
  for _ in 0 ..< 500:
    if fileExists(path):
      return
    sleep(10)
  raise newException(IOError, "Missing " & path)

proc main() =
  disableParamFiltering()
  let mock = absolutePath(paramStr(1))
  let adapter = absolutePath(paramStr(2))
  let client = absolutePath(paramStr(3))
  let root = createTempDir("lame-mcp-", "")
  defer: removeDir(root)
  let wayland = root / "wayland"
  putEnv("XDG_RUNTIME_DIR", root)
  putEnv("WAYLAND_DISPLAY", wayland)
  delEnv("WAYLAND_SOCKET")
  delEnv("LAME_DEV_CONTROL")

  proc startDisplay(locker = false): Process =
    var args = @["--drm", "/dev/null", "--connector", "DP-3", "--socket", wayland]
    if locker:
      args.add(["--session-locker", findExe(getEnv("PYTHON", "python3")),
        "--locker-arg", absolutePath("tests/vnc/lock_desktop.py"),
        "--locker-arg", root, "--lock-on-start"])
    result = startProcess(mock, args = args, options = {poStdErrToStdOut})
    while true:
      let line = result.outputStream.readLine()
      if line.startsWith("WAYLAND_DISPLAY="):
        break
      if line.len == 0:
        result.stop()
        raise newException(IOError, "Mock compositor failed to start")

  let bridge = startProcess(adapter, args = ["--timeout", "4000"], options = {})
  defer: bridge.stop()

  proc rpc(message: string): JsonNode =
    bridge.inputStream.writeLine(message)
    bridge.inputStream.flush()
    parseJson(bridge.outputStream.readLine())

  proc call(name: string, args = newJObject()): JsonNode =
    let request = %*{"jsonrpc": "2.0", "id": 7, "method": "tools/call",
      "params": {"name": name, "arguments": args}}
    rpc($request)["result"]

  proc image(pid: int): string =
    let response = call("lame_screenshot", %*{"pid": pid})
    if response{"isError"}.getBool():
      raise newException(IOError, $response)
    let blocks = response["content"]
    check blocks[0]["type"].getStr() == "image"
    check blocks[0]["mimeType"].getStr() == "image/png"
    check parseJson(blocks[1]["text"].getStr()) == %*{"pid": pid, "width": 640, "height": 480}
    result = decode(blocks[0]["data"].getStr())
    check result.startsWith("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x02\x80\x00\x00\x01\xe0")

  suite "standalone screenshot MCP":
    test "stdio negotiates a revision, ignores notifications and handles invalid requests":
      let hello = rpc("""{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26"},"id":1}""")
      check hello["result"]["protocolVersion"].getStr() == "2025-03-26"
      bridge.inputStream.writeLine("""{"jsonrpc":"2.0","method":"notifications/initialized"}""")
      let tools = rpc("""{"jsonrpc":"2.0","method":"tools/list","id":2}""")["result"]["tools"]
      check tools.len == 2
      check tools[0]["name"].getStr() == "lame_sessions"
      check tools[1]["name"].getStr() == "lame_screenshot"
      check rpc("{")["error"]["code"].getInt() == -32700
      check call("lame_screenshot", %*{"pid": -1})["isError"].getBool()
      check call("lame_screenshot", %*{"output": "/tmp/file"})["isError"].getBool()

    test "the endpoint is absent by default":
      let host = startDisplay()
      defer: host.stop()
      check absent(devSocketPath(geteuid(), host.processID))
      check call("lame_screenshot", %*{"pid": host.processID})["isError"].getBool()

    test "enabled capture follows presentation, refuses lock and cleans up":
      putEnv("LAME_DEV_CONTROL", "1")
      let host = startDisplay(locker = true)
      let pid = host.processID
      let path = devSocketPath(geteuid(), pid)
      block:
        defer: host.stop()
        check getFilePermissions(path) == {fpUserRead, fpUserWrite}
        check getFilePermissions(path.parentDir) == {fpUserRead, fpUserWrite, fpUserExec}
        let listed = call("lame_sessions")["content"][0]["text"].getStr()
        check %pid in parseJson(listed)["pids"]
        let empty = image(pid)
        let animation = startProcess(client, options = {poStdErrToStdOut})
        defer: animation.stop()
        var changed = false
        for _ in 0 ..< 5:
          if image(pid) != empty:
            changed = true
            break
        check changed
        writeFile(root / "request-lock", "")
        waitForFile(root / "lock-confirmed")
        let locked = call("lame_screenshot", %*{"pid": pid})
        check locked["isError"].getBool()
        check "locked" in locked["content"][0]["text"].getStr()
        writeFile(root / "request-unlock", "")
        waitForFile(root / "unlocked")
        discard image(pid)
      check absent(path)

main()
