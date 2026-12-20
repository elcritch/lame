## Read the launcher's two window manager choices before opening a seat.
import std/[parsejson, streams, strutils, syncio]

proc configuredManager*(mode, path: string): string =
  ## A missing key leaves the launcher default in effect.
  if mode != "x11" and mode != "wayland":
    quit "Expected x11 or wayland.", 1
  let input = newFileStream(path, fmRead)
  if input == nil:
    quit "Cannot read window manager configuration " & path, 1
  var parser = default(JsonParser)
  parser.open(input, path)
  defer:
    parser.close()

  template advance() =
    parser.next()
    if parser.kind == jsonError:
      quit parser.errorMsg(), 1

  advance()
  if parser.kind != jsonObjectStart:
    quit path & " must contain a JSON object.", 1
  var seen: seq[string] = @[]
  result = ""
  advance()
  while parser.kind != jsonObjectEnd:
    if parser.kind != jsonString or parser.str notin ["x11", "wayland"]:
      quit path & " accepts only the keys x11 and wayland.", 1
    let key = parser.str
    if key in seen:
      quit path & " has a duplicate " & key & " key.", 1
    seen.add(key)
    advance()
    if parser.kind != jsonString or parser.str.strip().len == 0:
      quit path & " needs a nonempty executable name for " & key & ".", 1
    let value = parser.str
    for ch in value:
      if ch < ' ':
        quit path & " contains a control character in " & key & ".", 1
    if key == mode:
      result = value
    advance()
  if parser.getTok() != tkEof:
    quit path & " has extra data after the JSON object.", 1
