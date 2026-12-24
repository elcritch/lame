## Generates src/lame/protocol/generated.nim from the vendored protocol XML.
## The parser follows panno8M/wayland-nim's scanner. Its MIT notice is in
## protocols/wayland-nim-LICENSE. Only the generator needs an XML parser.

import std/[os, strutils, xmlparser]
import std/xmltree except escape
import ../src/lame/protocol/schema

const
  root = currentSourcePath().parentDir.parentDir
  generatedPath* = root / "src/lame/protocol/generated.nim"
  kindNames =
    ["akInt", "akUint", "akFixed", "akString", "akObject", "akNewId", "akArray", "akFd"]

proc required(node: XmlNode, field: string): string =
  result = node.attr(field)
  if result.len == 0:
    raise newException(ValueError, "missing " & field & " on <" & node.tag & ">")

proc parseMessages(node: XmlNode, tag: string): seq[MessageInfo] =
  for child in node.findAll(tag):
    let since = child.attr("since")
    var msg = MessageInfo(
      name: child.required("name"),
      opcode: uint16(result.len),
      since:
        if since.len == 0:
          1'u32
        else:
          uint32(parseInt(since)),
      isDestructor: child.attr("type") == "destructor",
    )
    for arg in child.findAll("arg"):
      let kind = parseEnum[ArgKind](arg.required("type"))
      msg.args.add ArgumentInfo(
        name: arg.required("name"),
        kind: kind,
        nullable: arg.attr("allow-null") == "true",
        interfaceName: arg.attr("interface"),
        enumName: arg.attr("enum"),
      )
      if kind == akFd:
        inc msg.fdCount
    result.add(msg)

proc loadInterfaces(path: string): seq[InterfaceInfo] =
  let protocol = loadXml(path)
  if protocol.tag != "protocol":
    raise newException(ValueError, "expected a Wayland protocol in " & path)
  for node in protocol.findAll("interface"):
    result.add InterfaceInfo(
      name: node.required("name"),
      version: uint32(parseInt(node.required("version"))),
      requests: parseMessages(node, "request"),
      events: parseMessages(node, "event"),
    )

func pascal(name: string): string =
  for part in name.split('_'):
    result.add(part.capitalizeAscii)

func fieldName(name: string): string =
  case name
  of "interface":
    "interfaceName"
  of "class_":
    "className"
  of "method":
    "`method`"
  else:
    var field = pascal(name)
    field[0] = field[0].toLowerAscii
    field

func nimType(arg: ArgumentInfo, input = false): string =
  case arg.kind
  of akInt:
    "int32"
  of akUint, akObject:
    "uint32"
  of akFixed:
    "WireFixed"
  of akString:
    if arg.nullable: "Option[string]" else: "string"
  of akNewId:
    if arg.interfaceName.len == 0: "DynamicNewId" else: "uint32"
  of akArray:
    if input: "openArray[byte]" else: "seq[byte]"
  of akFd:
    "cint"

proc metadata(outp: var string, msgs: seq[MessageInfo]) =
  outp.add("@[\n")
  for msg in msgs:
    outp.add(
      "      MessageInfo(name: " & msg.name.escape & ", opcode: " & $msg.opcode &
        ", since: " & $msg.since
    )
    if msg.isDestructor:
      outp.add(", isDestructor: true")
    if msg.fdCount > 0:
      outp.add(", fdCount: " & $msg.fdCount)
    if msg.args.len > 0:
      outp.add(", args: @[\n")
      for arg in msg.args:
        outp.add(
          "        ArgumentInfo(name: " & arg.name.escape & ", kind: " &
            kindNames[ord(arg.kind)]
        )
        if arg.nullable:
          outp.add(", nullable: true")
        if arg.interfaceName.len > 0:
          outp.add(", interfaceName: " & arg.interfaceName.escape)
        if arg.enumName.len > 0:
          outp.add(", enumName: " & arg.enumName.escape)
        outp.add("),\n")
      outp.add("      ]")
    outp.add("),\n")
  outp.add("    ]")

func readArg(arg: ArgumentInfo, fdIndex: int): string =
  case arg.kind
  of akInt:
    "cast[int32](readUint(bytes, pos))"
  of akUint:
    "readUint(bytes, pos)"
  of akFixed:
    "WireFixed(cast[int32](readUint(bytes, pos)))"
  of akString:
    if arg.nullable: "readNullableString(bytes, pos)" else: "readString(bytes, pos)"
  of akObject:
    if arg.nullable: "readObjectId(bytes, pos, true)" else: "readObjectId(bytes, pos)"
  of akNewId:
    if arg.interfaceName.len == 0:
      "readDynamicNewId(bytes, pos)"
    else:
      "readObjectId(bytes, pos)"
  of akArray:
    "readArray(bytes, pos)"
  of akFd:
    "fds[" & $fdIndex & "]"

proc decoder(outp: var string, iface: InterfaceInfo, msg: MessageInfo) =
  let name = pascal(iface.name) & pascal(msg.name)
  outp.add("type " & name & "Request* = object\n")
  for arg in msg.args:
    outp.add("  " & fieldName(arg.name) & "*: " & arg.nimType & "\n")
  outp.add(
    "\nproc decode" & name & "*(bytes: openArray[byte], fds: openArray[cint] = []): " &
      name & "Request {.lameRaises.} =\n"
  )
  let keyword = if msg.args.len == msg.fdCount: "let" else: "var"
  outp.add(
    "  " & keyword & " pos = startRequest(bytes, fds, " & $msg.opcode & ", " &
      $msg.fdCount & ")\n"
  )
  outp.add("  result = " & name & "Request()\n")
  var fdIndex = 0
  for arg in msg.args:
    outp.add("  result." & fieldName(arg.name) & " = " & readArg(arg, fdIndex) & "\n")
    if arg.kind == akFd:
      inc fdIndex
  outp.add("  finishRequest(bytes, pos)\n\n")

func writeArg(arg: ArgumentInfo): string =
  let name = fieldName(arg.name)
  case arg.kind
  of akInt:
    "addUint(cast[uint32](" & name & "))"
  of akUint:
    "addUint(" & name & ")"
  of akFixed:
    "addUint(cast[uint32](int32(" & name & ")))"
  of akString:
    if arg.nullable:
      "addNullableString(" & name & ")"
    else:
      "addString(" & name & ")"
  of akObject:
    if arg.nullable:
      "addObjectId(" & name & ", true)"
    else:
      "addObjectId(" & name & ")"
  of akNewId:
    if arg.interfaceName.len == 0:
      return
        "addString(" & name & ".interfaceName)\n  result.addUint(" & name &
        ".version)\n  result.addObjectId(" & name & ".id)"
    "addObjectId(" & name & ")"
  of akArray:
    "addArray(" & name & ")"
  of akFd:
    "addFd(" & name & ")"

proc encoder(outp: var string, iface: InterfaceInfo, msg: MessageInfo) =
  let name = pascal(iface.name) & pascal(msg.name)
  # wl_display.error already has a payload argument named object_id.
  var sender = "objectId"
  for arg in msg.args:
    if arg.name == "object_id":
      sender = "senderId"
  outp.add("proc encode" & name & "*(\n  " & sender & ": uint32")
  for arg in msg.args:
    outp.add(",\n  " & fieldName(arg.name) & ": " & arg.nimType(input = true))
  outp.add(
    "\n): WireMessage {.lameRaises.} =\n  result = initWireMessage(" & sender & ", " &
      $msg.opcode & ")\n"
  )
  for arg in msg.args:
    outp.add("  result." & writeArg(arg) & "\n")
  outp.add("  result.finishMessage()\n\n")

proc generateProtocol*(): string =
  ## Returns the bindings for the pinned protocol descriptions.
  var interfaces = loadInterfaces(root / "protocols/wayland.xml")
  interfaces.add(loadInterfaces(root / "protocols/xdg-shell.xml"))
  interfaces.add(loadInterfaces(root / "protocols/linux-dmabuf-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/xdg-activation-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/single-pixel-buffer-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/xdg-decoration-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/primary-selection-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/xdg-output-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/viewporter.xml"))
  interfaces.add(loadInterfaces(root / "protocols/fractional-scale-v1.xml"))
  interfaces.add(
    loadInterfaces(root / "protocols/keyboard-shortcuts-inhibit-unstable-v1.xml")
  )
  interfaces.add(loadInterfaces(root / "protocols/presentation-time.xml"))
  interfaces.add(loadInterfaces(root / "protocols/idle-inhibit-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/xdg-dialog-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/relative-pointer-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/alpha-modifier-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/cursor-shape-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/ext-idle-notify-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/pointer-constraints-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/xdg-foreign-unstable-v2.xml"))
  interfaces.add(loadInterfaces(root / "protocols/wlr-layer-shell-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/pointer-gestures-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/text-input-unstable-v3.xml"))
  interfaces.add(loadInterfaces(root / "protocols/ext-session-lock-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/ext-data-control-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/ext-image-capture-source-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/ext-image-copy-capture-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/input-method-unstable-v2.xml"))
  interfaces.add(loadInterfaces(root / "protocols/virtual-keyboard-unstable-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/river-window-management-v1.xml"))
  interfaces.add(loadInterfaces(root / "protocols/river-xkb-bindings-v1.xml"))
  result.add("# Generated by tools/waylandscan.nim from the XML in protocols/.\n\n")
  result.add("const interfaces* = [\n")
  for iface in interfaces:
    result.add(
      "  InterfaceInfo(name: " & iface.name.escape & ", version: " & $iface.version &
        ",\n"
    )
    result.add("    requests: ")
    result.metadata(iface.requests)
    result.add(",\n    events: ")
    result.metadata(iface.events)
    result.add("),\n")
  result.add("]\n\nfunc interfaceIndex(name: string): int =\n  case name\n")
  for i, iface in interfaces:
    result.add("  of " & iface.name.escape & ": " & $i & "\n")
  result.add("  else: -1\n\n")
  for iface in interfaces:
    for msg in iface.requests:
      result.decoder(iface, msg)
    for msg in iface.events:
      result.encoder(iface, msg)
  result.setLen(result.len - 1)

when isMainModule:
  if paramCount() == 0:
    writeFile(generatedPath, generateProtocol())
  elif paramCount() == 1 and paramStr(1) == "--check":
    if readFile(generatedPath) != generateProtocol():
      quit "generated bindings differ, regenerate with nim r tools/waylandscan.nim", 1
  else:
    quit "usage: waylandscan [--check]", 2
