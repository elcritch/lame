## Adapted from Merenda, copyright (c) 2026 Jaremy Creechley. See tools/mcp/LICENSE.
## MCP stdio server. Keep stdout protocol-only.
import std/[os, strutils]
import ./mcp/server

const Usage = """Usage: lame-mcp [--pid PID] [--timeout MS]
Serve LAME screenshots over MCP stdio. Defaults to the sole enabled session.
  --pid PID       Default compositor process ID
  --timeout MS    Screenshot timeout in milliseconds (default 15000)
"""

proc main() =
  let arguments = commandLineParams()
  var pid = 0
  var timeout = 15000
  var index = 0
  proc value(): string =
    inc index
    if index >= arguments.len:
      raise newException(ValueError, "Missing option value")
    arguments[index]

  while index < arguments.len:
    case arguments[index]
    of "--help", "-h":
      echo Usage
      return
    of "--pid":
      pid = parseInt(value())
      if pid notin 1..int32.high:
        raise newException(ValueError, "Invalid PID")
    of "--timeout":
      timeout = parseInt(value())
      if timeout <= 0:
        raise newException(ValueError, "Timeout must be positive")
    else:
      raise newException(
        ValueError, "Unexpected argument: " & arguments[index] & "\n" & Usage
      )
    inc index

  let server = McpServer(pid: pid, timeoutMs: timeout)
  var line: string
  while stdin.readLine(line):
    if line.strip().len == 0:
      continue
    let reply = server.handleMcpMessage(line)
    if reply.len > 0:
      stdout.write(reply)
      stdout.write('\n')
      stdout.flushFile()

when isMainModule:
  try:
    main()
  except CatchableError as error:
    stderr.writeLine(error.msg)
    quit(1)
