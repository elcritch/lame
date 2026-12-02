## A deterministic mapped toplevel for the interactive screenshot regression.

{.feature: "assumeSync".}

import std/[cmdline, sequtils, syncio, volatile]
import lame/[input, shm, waylandwindow]
import lame/private/posixcompat
include ../../src/lame/private/errorpragmas

var stopping: Sig_atomic

proc stop(signal: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc run() {.lameRaises.} =
  if paramCount() != 1 or (paramStr(1) != "first" and paramStr(1) != "second"):
    quit "Usage: screenshot-window first|second", 1
  discard signal(SIGTERM, stop)
  let color = if paramStr(1) == "first": 0xffc04020'u32 else: 0xff2255aa'u32
  let window = openWaylandWindow(
    120,
    90,
    paramStr(1),
    "org.lame.ScreenshotFixture",
    ShmXrgb8888,
    proc(event: InputEvent, width, height: int) {.lameRaises.} =
      if event.kind in {pointerButton, keyboardKey}:
        echo "LEAKED INPUT"
        stdout.flushFile()
    ,
  )
  defer:
    window.close()
  var mapped = false
  var reported = false
  while volatileLoad(addr stopping) == Sig_atomic(0) and not window.closed:
    window.dispatch(30)
    if not mapped and window.canPresent():
      let width = window.width
      let height = window.height
      var frame =
        ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
      for i in 0 ..< frame.pixels.len:
        frame.pixels[i] = color
      mapped = window.present(frame)
    if not reported and window.frames > 0:
      echo "MAPPED"
      stdout.flushFile()
      reported = true

try:
  run()
except LameError as error:
  quit error.msg, 1
