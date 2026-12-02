## Headless Nimony client for the screenshot panel's FigDraw library.
import std/[cmdline, parseutils, syncio]
from std/posix/posix import O_WRONLY
import figdraw_panel

{.feature: "assumeSync".}

const
  MinWidth = 260
  MinHeight = 107
  MaxPixels = 16 * 1024 * 1024 div 4
  MaxLabelRunes = 128
  Replacement = 0xfffd'i32

proc dup(fd: cint): cint {.importc, header: "<unistd.h>".}
proc dup2(fd, target: cint): cint {.importc, header: "<unistd.h>".}
proc close(fd: cint): cint {.importc, header: "<unistd.h>".}
proc open(path: cstring, flags: cint): cint {.importc, header: "<fcntl.h>".}

proc nextRune(text: string, offset: var int): int32 =
  let first = ord(text[offset])
  inc offset
  if first < 0x80:
    return int32(first)
  let (continuations, lowest) =
    case first
    of 0xc2 .. 0xdf:
      (1, 0x80)
    of 0xe0 .. 0xef:
      (2, 0x800)
    of 0xf0 .. 0xf4:
      (3, 0x10000)
    else:
      return Replacement
  if continuations > text.len - offset:
    return Replacement
  var value = first and (0x7f shr (continuations + 1))
  for i in offset ..< offset + continuations:
    let b = ord(text[i])
    if b < 0x80 or b > 0xbf:
      return Replacement
    value = (value shl 6) or (b and 0x3f)
  if value < lowest or value > 0x10ffff or value in 0xd800 .. 0xdfff:
    return Replacement
  offset += continuations
  int32(value)

proc setLabel(
    labels: var PanelLabels, slot: int, text: string
) {.raises: ref BinnyError.} =
  var offset = 0
  for i in 0 ..< MaxLabelRunes:
    if offset == text.len:
      break
    let rune = nextRune(text, offset)
    # Keep joiners used by shaping. Replace controls that can introduce a new
    # line, change bidirectional ordering, or conceal parts of the identity.
    case int(rune)
    of 0 .. 0x1f,
        0x7f .. 0x9f,
        0xad,
        0x600 .. 0x605,
        0x61c,
        0x6dd,
        0x70f,
        0x890 .. 0x891,
        0x8e2,
        0x180e,
        0x200b,
        0x200e .. 0x200f,
        0x2028 .. 0x202e,
        0x2060 .. 0x206f,
        0xfeff,
        0xfff9 .. 0xfffb,
        0x110bd,
        0x110cd,
        0x13430 .. 0x1343f,
        0x1bca0 .. 0x1bca3,
        0x1d173 .. 0x1d17a,
        0xe0000 .. 0xe007f:
      labels.appendRune(slot, int32('?'))
    else:
      labels.appendRune(slot, rune)
  if offset < text.len:
    labels.appendRune(slot, 0x2026)

proc dimension(text: string): int =
  var value = 0'i64
  if parseBiggestInt(text, value) != text.len or value <= 0 or value > MaxPixels:
    quit "invalid consent panel dimension", 1
  int(value)

proc main() {.raises: ref BinnyError.} =
  if paramCount() != 7:
    quit "expected width, height, title, instructions, requester and two buttons", 1
  let width = dimension(paramStr(1))
  let height = dimension(paramStr(2))
  if width < MinWidth or height < MinHeight or width > MaxPixels div height:
    quit "invalid consent panel dimensions", 1
  # Reserve the pipe for RGBA. A staged FigDraw build can log font discovery to stdout.
  let pixelOutput = dup(1)
  if pixelOutput < 0:
    quit "could not open consent panel output", 1
  defer:
    discard close(pixelOutput)
  let logSink = open("/dev/null", O_WRONLY)
  if logSink < 0 or dup2(logSink, 1) < 0:
    quit "could not route consent panel diagnostics", 1
  discard close(logSink)
  var labels = newLabels()
  for slot in 0 ..< 5:
    labels.setLabel(slot, paramStr(3 + slot))
  labels.paintPanel(width, height, pixelOutput)

try:
  main()
except ref BinnyError as error:
  quit "lame-screenshot-panel: " & error.msg, 1
