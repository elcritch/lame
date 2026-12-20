## Adapted from Merenda, copyright (c) 2026 Jaremy Creechley. See tools/mcp/LICENSE.
## Screenshot-only MCP adapter for standalone LAME.
import std/[base64, json]
import ./capture

const
  McpProtocolVersions* = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    ## Supported MCP revisions, newest first.
  McpServerName* = "lame-dev"
  McpServerVersion* = "0.4.5"
  McpParseError = -32700
  McpInvalidRequest = -32600
  McpMethodNotFound = -32601
  McpInvalidParams = -32602

  McpInstructions =
    """Use lame_sessions to list LAME desktops started with LAME_DEV_CONTROL=1.
Use lame_screenshot for an inline PNG of the primary display.
Specify pid when multiple desktops are running."""

type McpServer* = object
  pid*, timeoutMs*: int

proc tool(name, description: string, properties: JsonNode): JsonNode =
  %*{
    "name": name,
    "description": description,
    "inputSchema": {
      "type": "object", "properties": properties, "additionalProperties": false
    },
    "annotations": {"readOnlyHint": true, "openWorldHint": false},
  }

proc mcpTools(): JsonNode =
  result = newJArray()
  result.add tool("lame_sessions", "List local LAME sessions with screenshots enabled.",
    newJObject())
  result.add tool("lame_screenshot",
    "Capture a fresh PNG of the unlocked primary display, including the cursor.",
    %*{"pid": {"type": "integer", "minimum": 1, "maximum": int32.high,
      "description": "LAME PID from lame_sessions. Defaults to the only session."}})

proc textContent(text: string): JsonNode =
  %*{"type": "text", "text": text}

proc toolResult(content: JsonNode, isError = false): JsonNode =
  result = %*{"content": content}
  if isError:
    result["isError"] = %true

proc textResult(text: string, isError = false): JsonNode =
  toolResult(%[textContent(text)], isError)

proc isTool(name: string): bool =
  name in ["lame_sessions", "lame_screenshot"]

proc callTool(server: McpServer, name: string, arguments: JsonNode): JsonNode =
  try:
    for key in arguments.keys:
      if name != "lame_screenshot" or key != "pid":
        return textResult("Unsupported argument " & key, true)
    if name == "lame_sessions":
      return textResult($(%*{"pids": sessions()}))
    var pid = server.pid
    if arguments.hasKey("pid"):
      let target = arguments["pid"]
      if target.kind != JInt or target.getBiggestInt() notin 1..int32.high:
        return textResult("pid must be a positive integer", true)
      pid = target.getInt()
    if pid == 0:
      let targets = sessions()
      if targets.len == 0:
        return textResult("Start LAME with LAME_DEV_CONTROL=1 to enable screenshots", true)
      if targets.len > 1:
        return textResult("Select a pid from lame_sessions", true)
      pid = targets[0]
    let capture = screenshot(pid, server.timeoutMs)
    let metadata = %*{"pid": pid, "width": capture.width, "height": capture.height}
    toolResult(%[
      %*{"type": "image", "data": encode(capture.png), "mimeType": "image/png"},
      textContent($metadata),
    ])
  except CatchableError as error:
    textResult(error.msg, true)

proc rpcResult(id, payload: JsonNode): JsonNode =
  %*{"jsonrpc": "2.0", "id": id, "result": payload}

proc rpcError(id: JsonNode, code: int, message: string): JsonNode =
  %*{"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}

proc initializeResult(params: JsonNode): JsonNode =
  var version = McpProtocolVersions[0]
  let requested = params{"protocolVersion"}
  if not requested.isNil and requested.kind == JString and
      requested.getStr() in McpProtocolVersions:
    version = requested.getStr()
  %*{
    "protocolVersion": version,
    "capabilities": {"tools": {"listChanged": false}},
    "serverInfo": {
      "name": McpServerName,
      "title": "LAME desktop screenshots",
      "version": McpServerVersion,
    },
    "instructions": McpInstructions,
  }

proc handleMcpRequest*(server: McpServer, message: JsonNode): JsonNode =
  ## Handles one decoded JSON-RPC message. Returns nil for notifications.
  if message.kind != JObject or message{"jsonrpc"}.getStr() != "2.0" or
      message{"method"}.isNil or message["method"].kind != JString:
    let id =
      if message.kind == JObject:
        message{"id"}
      else:
        nil
    return rpcError(
      if id.isNil:
        newJNull()
      else:
        id,
      McpInvalidRequest,
      "Invalid JSON-RPC request",
    )
  if not message.hasKey("id"):
    return nil # Notifications, including initialized and cancelled, need no reply.
  let id = message["id"]
  if id.kind notin {JString, JInt}:
    return
      rpcError(newJNull(), McpInvalidRequest, "Request id must be a string or integer")
  let params = message{"params"}
  if not params.isNil and params.kind != JObject:
    return rpcError(id, McpInvalidParams, "params must be an object")
  case message["method"].getStr()
  of "initialize":
    rpcResult(
      id,
      initializeResult(
        if params.isNil:
          newJObject()
        else:
          params
      ),
    )
  of "ping":
    rpcResult(id, newJObject())
  of "tools/list":
    rpcResult(id, %*{"tools": mcpTools()})
  of "tools/call":
    let name =
      if params.isNil:
        ""
      else:
        params{"name"}.getStr()
    if not name.isTool():
      return rpcError(id, McpInvalidParams, "Unknown tool: " & name)
    var arguments = params{"arguments"}
    if arguments.isNil or arguments.kind == JNull:
      arguments = newJObject()
    if arguments.kind != JObject:
      return rpcError(id, McpInvalidParams, "Tool arguments must be an object")
    rpcResult(id, server.callTool(name, arguments))
  else:
    rpcError(id, McpMethodNotFound, "Method not found: " & message["method"].getStr())

proc handleMcpMessage*(server: McpServer, line: string): string =
  ## Handles one newline-delimited stdio message. Returns "" when no reply is due.
  var message: JsonNode
  try:
    message = parseJson(line)
  except JsonParsingError, ValueError:
    return $rpcError(newJNull(), McpParseError, "Parse error")
  let reply = server.handleMcpRequest(message)
  if not reply.isNil:
    result = $reply
