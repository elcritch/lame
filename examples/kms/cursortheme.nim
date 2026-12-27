## Load the standalone compositor's cursor shapes without an X server.

{.feature: "lenientnils".}
{.passC: "-Iexamples".}

import std/envvars
import lame/[server, shm]

# -d:lameNoXcursor: no libXcursor (and so no X11 libraries): the theme's Xcursor files are
# read here instead (xcursorfile below), searched for as libXcursor does.
when not defined(lameNoXcursor):
  type XcursorImage {.importc, header: "<X11/Xcursor/Xcursor.h>".} = object
    version, size, width, height, xhot, yhot, delay: uint32
    pixels: ptr uint32

  {.push header: "<X11/Xcursor/Xcursor.h>", cdecl, raises: [].}
  proc loadImage(
    name, theme: cstring, size: cint
  ): nil ptr XcursorImage {.importc: "XcursorLibraryLoadImage".}

  proc destroy(image: ptr XcursorImage) {.importc: "XcursorImageDestroy".}
  {.pop.}
else:
  import std/syncio

  const XcursorImageType = 0xfffd0002

  func le32(data: string, at: int): int =
    ## The little-endian 32-bit number at `at`, or -1 when it is not all there.
    if at < 0 or at + 4 > data.len:
      return -1
    ord(data[at]) or (ord(data[at + 1]) shl 8) or (ord(data[at + 2]) shl 16) or
      (ord(data[at + 3]) shl 24)

  proc readWhole(path: string): string =
    result = ""
    try:
      result = readFile(path)
    except ErrorCode:
      result = ""

  func xcursorImage(data: string, size: cint): CursorImage =
    ## The first image of the nominal size nearest `size` in an Xcursor file
    ## (the first frame, if the cursor is animated).
    result = CursorImage()
    if data.len < 16 or data[0] != 'X' or data[1] != 'c' or data[2] != 'u' or data[3] != 'r':
      return
    let headerLen = le32(data, 4)
    let count = le32(data, 12)
    if headerLen < 16 or count notin 1 .. 4096:
      return
    var best = -1
    var bestDistance = high(int)
    for i in 0 ..< count:
      let entry = headerLen + i * 12
      if le32(data, entry) != XcursorImageType:
        continue
      let nominal = le32(data, entry + 4)
      let distance = abs(nominal - int(size))
      if nominal > 0 and distance < bestDistance:
        best = le32(data, entry + 8)
        bestDistance = distance
    if best < 0 or le32(data, best + 4) != XcursorImageType:
      return
    let width = le32(data, best + 16)
    let height = le32(data, best + 20)
    let xhot = le32(data, best + 24)
    let yhot = le32(data, best + 28)
    let pixelsAt = best + le32(data, best)
    if width notin 1 .. 256 or height notin 1 .. 256 or xhot notin 0 ..< width or
        yhot notin 0 ..< height or le32(data, best) < 36 or
        pixelsAt + width * height * 4 > data.len:
      return
    var pixels = newSeq[uint32](width * height)
    for i in 0 ..< pixels.len:
      pixels[i] = uint32(le32(data, pixelsAt + i * 4))
    CursorImage(
      frame: ShmFrame(width: width, height: height, pixels: move(pixels)),
      hotspotX: int32(xhot),
      hotspotY: int32(yhot),
    )

  proc searchPath(): seq[string] =
    ## $XCURSOR_PATH, or libXcursor's own list (~ is $HOME).
    result = @[]
    var path = getEnv("XCURSOR_PATH")
    if path.len == 0:
      path = "~/.local/share/icons:~/.icons:/usr/share/icons:/usr/share/pixmaps"
    let home = getEnv("HOME")
    var dir = ""
    for i in 0 .. path.len:
      if i == path.len or path[i] == ':':
        if dir.len > 0:
          if dir[0] == '~':
            if home.len > 0:
              var full = home
              for j in 1 ..< dir.len:
                full.add dir[j]
              result.add full
          else:
            result.add dir
        dir = ""
      else:
        dir.add path[i]

  func inherits(index: string): string =
    ## The first theme named by "Inherits=" in an index.theme.
    result = ""
    var line = ""
    for i in 0 .. index.len:
      if i == index.len or index[i] == '\n':
        if line.len > 9 and line[0 .. 8] == "Inherits=":
          for j in 9 ..< line.len:
            if line[j] in {',', ';', ' ', '\r'}:
              break
            result.add line[j]
          return
        line = ""
      else:
        line.add index[i]

  proc themeImage(dirs: seq[string], theme, name: string, size: cint, depth: int): CursorImage =
    ## `name` from `theme`, or from the themes it inherits, as libXcursor looks.
    result = CursorImage()
    if theme.len == 0 or depth > 8:
      return
    for dir in dirs:
      result = xcursorImage(readWhole(dir & "/" & theme & "/cursors/" & name), size)
      if result.frame.width > 0:
        return
    for dir in dirs:
      let parent = inherits(readWhole(dir & "/" & theme & "/index.theme"))
      if parent.len > 0 and parent != theme:
        return themeImage(dirs, parent, name, size, depth + 1)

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
  when defined(lameNoXcursor):
    let dirs = searchPath()
    result = themeImage(dirs, theme, names[index].css, size, 0)
    if result.frame.width == 0 and names[index].css != names[index].legacy:
      result = themeImage(dirs, theme, names[index].legacy, size, 0)
  else:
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
    # Assign `result`: nimsem 0.6.4 asserts (`n.isTagLit`) on a `defer`
    # followed by a bare result expression inside a `when` branch.
    result = CursorImage(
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
  elif useBuiltIn or defined(lameNoXcursor):
    # no theme found: the built-in arrow, so clients can still ask for shapes
    result[0] = defaultCursorImage()
