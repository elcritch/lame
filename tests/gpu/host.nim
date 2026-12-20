## Run the standalone renderer without claiming a display or changing a mode.
import std/[monotimes, os, strutils, times]
when defined(nimony):
  import std/syncio
  import lame/private/posixcompat
  {.feature: "lenientnils".}
else:
  import std/posix
  import lame/private/errors
import lame/server
import lame/private/oscompat
import ../../examples/kms/renderer
include ../../src/lame/private/errorpragmas

{.compile: "../../examples/kms/renderer.c".}
proc createRenderer(fd: cint): ptr NativeRenderer {.importc: "lame_renderer_create",
    header: "kms/renderer.h".}
proc destroyRenderer(renderer: ptr NativeRenderer) {.importc: "lame_renderer_destroy",
    header: "kms/renderer.h".}

func showsGears(pixels: seq[uint32]): bool =
  var red, green, blue = 0
  for pixel in pixels:
    let r = int((pixel shr 16) and 255)
    let g = int((pixel shr 8) and 255)
    let b = int(pixel and 255)
    if r > 48 and r > 2 * max(g, b): inc red
    if g > 48 and g > 2 * max(r, b): inc green
    if b > 48 and b > 2 * max(r, g): inc blue
  red > 20 and green > 20 and blue > 20

proc main() {.lameRaises.} =
  var card = paramStr(1)
  let fd = open(card.cPath, O_RDWR)
  if fd < 0:
    quit "Cannot open the DRM device"
  defer: discard close(fd)
  let gpu = createRenderer(fd)
  if gpu == nil:
    quit "Cannot initialize the EGL renderer"
  defer: destroyRenderer(gpu)
  let display = newDisplayServer(paramStr(2), 128, 128, experimentalXdgShell = true)
  defer: display.close()
  display.setRenderer(gpu.backend())
  when defined(lameNativeX11):
    if paramCount() >= 3:
      when defined(nimony):
        type NumberError = ErrorCode
      else:
        type NumberError = ValueError
      try:
        display.listenX11(parseInt(paramStr(3)))
      except NumberError:
        quit "Invalid X11 display"
  echo "ready"
  stdout.flushFile()
  let deadline = getMonoTime() + initDuration(seconds = 15)
  let gears = paramCount() >= 4 and paramStr(4) == "glxgears"
  var seen = false
  var firstGearFrame: seq[uint32] = @[]
  var control = TPollfd(fd: 0, events: POLLIN)
  while getMonoTime() < deadline:
    display.step(8, wakeFd = 0)
    if poll(addr control, Tnfds(1), 0) > 0:
      if seen:
        return
      quit "Client exited before presenting its GPU frame"
    display.repaint(uint32((getMonoTime().ticks div 1_000_000) and int64(high(uint32))))
    if not seen:
      let frame = display.compose()
      if gears:
        if frame.pixels.showsGears():
          if firstGearFrame.len == 0:
            firstGearFrame = frame.pixels
          elif frame.pixels != firstGearFrame:
            seen = true
      elif frame.pixels[32 * frame.width + 48] == 0xff00ff00'u32 and
          frame.pixels[80 * frame.width + 48] == 0xffff0000'u32:
        seen = true
      if seen:
        echo "GPU client frame received"
        stdout.flushFile()
  quit "No expected GPU client frame reached the scene"

try:
  main()
except LameError as err:
  quit err.msg
