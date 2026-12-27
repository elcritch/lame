## Exercise a headless Xcursor theme load (libXcursor, or LAME's own reader with
## -d:lameNoXcursor) using ordinary cursor theme files.

import std/[assertions, envvars, os, syncio]
import ../../examples/kms/cursortheme
include ../fixtures/nimonyfiles

proc writeCursor(filename: string, pixel: uint32) {.raises.} =
  # Xcursor file header, one image TOC entry and one 2x1 image chunk.
  let words = [
    0x7275_6358'u32, 16, 0x10000, 1, 0xfffd_0002'u32, 24, 28, 36, 0xfffd_0002'u32, 24,
    1, 2, 1, 1, 0, 0, 0, pixel,
  ]
  var bytes = newString(words.len * 4)
  for i in 0 ..< words.len:
    for j in 0 .. 3:
      bytes[i * 4 + j] = char((words[i] shr (j * 8)) and 255)
  writeFile(filename, bytes)

proc run() =
  try:
    let root = createTempDir("lame-xcursor-", "")
    defer:
      removeDir(root)
    let cursors = root / "test-theme" / "cursors"
    createDir(path(cursors))
    writeCursor(cursors / "left_ptr", 0xff00_0080'u32)
    writeCursor(cursors / "xterm", 0x8080_0000'u32)
    putEnv("XCURSOR_PATH", root)
    putEnv("XCURSOR_THEME", "test-theme")
    putEnv("XCURSOR_SIZE", "24")
    let theme = loadCursorTheme()
    assert theme[0].frame.width == 2 and theme[0].frame.height == 1
    assert theme[0].hotspotX == 1 and theme[0].hotspotY == 0
    assert theme[0].frame.pixels == @[0'u32, 0xff00_0080'u32]
    assert theme[8].frame.pixels == @[0'u32, 0x8080_0000'u32]
    assert theme[35].frame.pixels.len == 0
  except LameError as error:
    quit(error.msg, 1)
  except ErrorCode as error:
    quit($error, 1)

run()
