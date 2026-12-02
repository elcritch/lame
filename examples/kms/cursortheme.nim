## Load the standalone compositor's cursor shapes without an X server.

{.feature: "lenientnils".}
{.passC: "-Iexamples".}

import std/envvars
import lame/[server, shm]

type XcursorImage {.importc, header: "<X11/Xcursor/Xcursor.h>".} = object
  version, size, width, height, xhot, yhot, delay: uint32
  pixels: ptr uint32

{.push header: "<X11/Xcursor/Xcursor.h>", cdecl, raises: [].}
proc loadImage(
  name, theme: cstring, size: cint
): nil ptr XcursorImage {.importc: "XcursorLibraryLoadImage".}

proc destroy(image: ptr XcursorImage) {.importc: "XcursorImageDestroy".}
{.pop.}

proc cursorPixel(
  x, y: cint
): uint32 {.importc: "lame_cursor_pixel", header: "kms/cursor.h", cdecl, raises: [].}

proc defaultCursorImage(): CursorImage =
  const width = 8
  const height = 16
  var pixels = newSeq[uint32](width * height)
  for y in 0 ..< height:
    for x in 0 ..< width:
      pixels[y * width + x] = cursorPixel(cint(x), cint(y))
  CursorImage(frame: ShmFrame(width: width, height: height, pixels: move(pixels)))

# CSS names first, followed by conventional Xcursor aliases.
const names: array[CursorShapeCount, tuple[css, legacy: string]] = [
  ("default", "left_ptr"),
  ("context-menu", "right_ptr"),
  ("help", "question_arrow"),
  ("pointer", "hand2"),
  ("progress", "left_ptr_watch"),
  ("wait", "watch"),
  ("cell", "plus"),
  ("crosshair", "crosshair"),
  ("text", "xterm"),
  ("vertical-text", "xterm"),
  ("alias", "link"),
  ("copy", "dnd-copy"),
  ("move", "fleur"),
  ("no-drop", "dnd-none"),
  ("not-allowed", "crossed_circle"),
  ("grab", "openhand"),
  ("grabbing", "closedhand"),
  ("e-resize", "right_side"),
  ("n-resize", "top_side"),
  ("ne-resize", "top_right_corner"),
  ("nw-resize", "top_left_corner"),
  ("s-resize", "bottom_side"),
  ("se-resize", "bottom_right_corner"),
  ("sw-resize", "bottom_left_corner"),
  ("w-resize", "left_side"),
  ("ew-resize", "sb_h_double_arrow"),
  ("ns-resize", "sb_v_double_arrow"),
  ("nesw-resize", "fd_double_arrow"),
  ("nwse-resize", "bd_double_arrow"),
  ("col-resize", "split_h"),
  ("row-resize", "split_v"),
  ("all-scroll", "fleur"),
  ("zoom-in", "zoom_in"),
  ("zoom-out", "zoom_out"),
  ("dnd-ask", "dnd-ask"),
  ("all-resize", "fleur"),
]

func cursorSize(value: string): cint =
  var size = 0.cint
  for ch in value:
    if ch notin '0' .. '9' or size > 256:
      return 24
    size = size * 10 + cint(ord(ch) - ord('0'))
  if size in 1 .. 256: size else: 24

proc loadCursor(theme: string, index: int, size: cint): CursorImage =
  var css = names[index].css
  var legacy = names[index].legacy
  var themeName = theme
  var image = loadImage(css.toCString, themeName.toCString, size)
  if image == nil and css != legacy:
    image = loadImage(legacy.toCString, themeName.toCString, size)
  if image == nil:
    return CursorImage()
  defer:
    image.destroy()
  if image.width notin 1'u32 .. 256'u32 or image.height notin 1'u32 .. 256'u32 or
      image.xhot >= image.width or image.yhot >= image.height:
    return CursorImage()
  let width = int(image.width)
  let height = int(image.height)
  var pixels = newSeq[uint32](width * height)
  copyMem(addr pixels[0], image.pixels, pixels.len * sizeof(uint32))
  CursorImage(
    frame: ShmFrame(width: width, height: height, pixels: move(pixels)),
    hotspotX: int32(image.xhot),
    hotspotY: int32(image.yhot),
  )

proc loadCursorTheme*(useBuiltIn = false): CursorTheme =
  let size = cursorSize(getEnv("XCURSOR_SIZE"))
  let requested = getEnv("XCURSOR_THEME")
  var theme = if requested.len > 0: requested else: "default"
  result = default(CursorTheme)
  result[0] = loadCursor(theme, 0, size)
  if result[0].frame.width == 0 and requested.len == 0:
    theme = "Adwaita"
    result[0] = loadCursor(theme, 0, size)
  if result[0].frame.width > 0:
    for i in 1 ..< result.len:
      result[i] = loadCursor(theme, i, size)
  elif useBuiltIn:
    result[0] = defaultCursorImage()
