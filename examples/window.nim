## Display the composited pixels of a built-in Wayland client on macOS.

when not (defined(nimony) and defined(macosx)):
  {.error: "Build this macOS example with Nimony's C backend.".}

import std/[dirs, files, monotimes, syncio, tempfiles, times]
import lame
import lame/transport
import ../tests/fixtures/localclient

{.compile("macos/window.m", "-fobjc-arc").}
{.passL: "-framework AppKit -framework CoreGraphics".}

proc lameWindowOpen(width, height: cint): cint {.importc, cdecl.}
proc lameWindowEvents(): cint {.importc, cdecl.}
proc lameWindowPresent(pixels: ptr uint32, width, height: cint): cint {.importc, cdecl.}
proc lameWindowClose() {.importc, cdecl.}

const
  width = 720
  height = 480
  panelWidth = 390
  panelHeight = 250
  cardWidth = 238
  cardHeight = 166

func isRoundedRect(x, y, width, height, radius: int): bool =
  let dx = max(0, max(radius - x, x - (width - 1 - radius)))
  let dy = max(0, max(radius - y, y - (height - 1 - radius)))
  dx * dx + dy * dy <= radius * radius

func backdrop(x, y: int): uint32 =
  let light = uint32((width - x + height - y) div 75)
  if (x mod 24 == 0 and y mod 24 == 0) or (y == 0 and x < 280):
    0xff355366'u32
  else:
    0xff0a192a'u32 + (light shl 16) + (2 * light shl 8) + 2 * light

func panel(x, y: int): uint32 =
  if not isRoundedRect(x, y, panelWidth, panelHeight, 15):
    return 0
  if y < 47:
    if (x - 24) * (x - 24) + (y - 24) * (y - 24) <= 64:
      return 0xff46ddbb'u32
    if y in 21 .. 27 and x in 46 .. 122:
      return 0xff8aacc9'u32
    return 0xff233a54'u32
  if x in 25 .. 363 and y in 72 .. 218:
    let wave = 119 + (x * 19 mod 67) div 6 + (x - 200) * (x - 200) div 1250
    if y in wave .. (wave + 2):
      return 0xff5dedd4'u32
    if y > wave:
      return 0xff1a5962'u32
    if x mod 34 == 25 or y mod 34 == 4:
      return 0xff42617a'u32
    return 0xff173148'u32
  0xff1e354d'u32

func card(x, y: int): uint32 =
  if not isRoundedRect(x, y, cardWidth, cardHeight, 14):
    return 0
  if y in 22 .. 28 and x in 23 .. 97:
    return 0xffede9ff'u32
  if y in 46 .. 54 and x in 23 .. 189:
    return 0xffa19acf'u32
  if y in 83 .. 134 and x in 23 .. 207:
    let peak = 132 - (x - 22) * 47 div 186
    if y >= peak:
      return 0xffc98eff'u32
    return 0xf0433866'u32
  0xf042315d'u32

proc writePixels(
    file: File, width, height: int, pixel: proc(x, y: int): uint32 {.nimcall.}
) {.raises: LameError.} =
  var pixels = newSeq[uint32](width * height)
  for y in 0 ..< height:
    for x in 0 ..< width:
      pixels[y * width + x] = pixel(x, y)
  let bytes = pixels.len * sizeof(uint32)
  if file.writeBuffer(addr pixels[0], bytes) != bytes:
    raise LameError(msg: "Unable to write the demo client's pixel buffer.")

proc createPopup(
    peer: Transport,
    display: DisplayServer,
    first, buffer: uint32,
    x, y, width, height: uint32,
) {.raises: LameError.} =
  let surface = first
  let shell = first + 1
  let positioner = first + 2
  let popup = first + 3
  peer.request(4, 0, [surface])
  peer.request(6, 2, [shell, surface])
  peer.request(6, 1, [positioner])
  peer.request(positioner, 1, [width, height])
  peer.request(positioner, 2, [x, y, 1'u32, 1'u32])
  peer.request(positioner, 3, [5'u32]) # top-left anchor
  peer.request(positioner, 4, [8'u32]) # bottom-right gravity
  peer.request(shell, 2, [popup, 8'u32, positioner])
  peer.request(positioner, 0)
  peer.request(surface, 6)
  peer.exchange(display)
  discard peer.event(1, 1)
  discard peer.event(popup, 0)
  let message = peer.event(shell, 0)
  var pos = HeaderSize
  peer.request(shell, 4, [readUint(message, pos)])
  peer.request(surface, 1, [buffer, 0, 0])
  peer.request(surface, 6)
  peer.exchange(display)
  discard peer.event(buffer, 0)

proc populate(peer: Transport, display: DisplayServer) {.raises: LameError.} =
  let globals = peer.discover(display)
  peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", 4)
  peer.bindGlobal(globalId(globals, "wl_shm"), "wl_shm", 5)
  peer.bindGlobal(globalId(globals, "xdg_wm_base"), "xdg_wm_base", 6)
  peer.request(4, 0, [7'u32])
  peer.request(6, 2, [8'u32, 7'u32])
  peer.request(8, 1, [9'u32])
  peer.request(7, 6)
  peer.exchange(display)
  discard peer.event(5, 0)
  discard peer.event(5, 0)
  discard peer.event(9, 0)
  let message = peer.event(8, 0)
  var pos = HeaderSize
  peer.request(8, 4, [readUint(message, pos)])

  let backing =
    try:
      createTempFile("lame-window-pixels-", ".bin")
    except ErrorCode as error:
      raise LameError(msg: "Unable to create the demo client's buffer: " & $error)
  defer:
    backing.cfile.close()
    try:
      files.removeFile(backing.path)
    except ErrorCode:
      discard
  backing.cfile.writePixels(width, height, backdrop)
  backing.cfile.writePixels(panelWidth, panelHeight, panel)
  backing.cfile.writePixels(cardWidth, cardHeight, card)
  backing.cfile.flushFile()
  const
    panelOffset = uint32(width * height * 4)
    cardOffset = panelOffset + uint32(panelWidth * panelHeight * 4)
    total = cardOffset + uint32(cardWidth * cardHeight * 4)
  peer.request(5, 0, [10'u32, total], [backing.cfile.getFileHandle()])
  peer.request(
    10, 0, [11'u32, 0, uint32(width), uint32(height), uint32(width * 4), ShmArgb8888]
  )
  peer.request(
    10,
    0,
    [
      12'u32,
      panelOffset,
      uint32(panelWidth),
      uint32(panelHeight),
      uint32(panelWidth * 4),
      ShmArgb8888,
    ],
  )
  peer.request(
    10,
    0,
    [
      13'u32,
      cardOffset,
      uint32(cardWidth),
      uint32(cardHeight),
      uint32(cardWidth * 4),
      ShmArgb8888,
    ],
  )
  peer.request(10, 1)
  peer.request(7, 1, [11'u32, 0, 0])
  peer.request(7, 6)
  peer.exchange(display)
  discard peer.event(1, 1)
  discard peer.event(11, 0)

  peer.createPopup(display, 14, 12, 72, 81, uint32(panelWidth), uint32(panelHeight))
  peer.createPopup(display, 18, 13, 374, 233, uint32(cardWidth), uint32(cardHeight))

proc run() {.raises: LameError.} =
  let runtime =
    try:
      createTempDir("lame-window-", "", path("/tmp"))
    except ErrorCode as error:
      quit "Unable to create the demo socket directory: " & $error, 1
  defer:
    try:
      dirs.removeDir(runtime)
    except ErrorCode:
      discard
  let socketPath = $(runtime / path("wayland"))
  let display = newDisplayServer(socketPath, width, height, experimentalXdgShell = true)
  defer:
    display.close()
  let client = connectClient(socketPath)
  defer:
    client.close()
  client.populate(display)

  let windowId = lameWindowOpen(width.cint, height.cint)
  defer:
    lameWindowClose()
  if windowId <= 0:
    raise LameError(msg: "Unable to open the demo window.")
  echo "WAYLAND_DISPLAY=", socketPath
  echo "Window number ", windowId
  stdout.flushFile()

  let start = getMonoTime()
  while lameWindowEvents() != 0:
    display.step(16)
    let frame = display.compose()
    if lameWindowPresent(addr frame.pixels[0], cint(frame.width), cint(frame.height)) ==
        0:
      raise LameError(msg: "Unable to present the composed framebuffer.")
    let time = (getMonoTime() - start).inMilliseconds and int64(high(uint32))
    display.repaint(uint32(time))

try:
  run()
except LameError as error:
  quit error.msg, 1
