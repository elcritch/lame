## A virtual presenter for the real Screenshot portal integration test.

import std/[cmdline, monotimes, os, syncio, volatile]
import lame/[server, shm]
import lame/private/posixcompat
import ../../examples/portal/screenshotportal
include ../../src/lame/private/errorpragmas

{.feature: "assumeSync".}

var stopping: Sig_atomic
proc stop(signal: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc run() {.lameRaises.} =
  if paramCount() != 2:
    quit "Usage: screenshot-host absolute-socket-path absolute-grim-path", 1
  let path = paramStr(1)
  let holdCapture = path & ".hold"
  let display = newDisplayServer(path, width = 8, height = 4)
  defer:
    display.close()
  display.setOutputCaptureAvailable(true)
  discard signal(SIGTERM, stop)
  var portal = ScreenshotPortal()
  portal.start(paramStr(2), path)
  defer:
    portal.close()
  var frame = ShmFrame(width: 8, height: 4, pixels: newSeq[uint32](32))
  for y in 0 ..< frame.height:
    for x in 0 ..< frame.width:
      frame.pixels[y * frame.width + x] =
        if (x + y) mod 2 == 0: 0xff11_2233'u32 else: 0xffa0_b0c0'u32
  echo "READY"
  stdout.flushFile()
  while volatileLoad(addr stopping) == Sig_atomic(0):
    display.step(8)
    portal.step(display)
    if fileExists(holdCapture):
      continue
    let capture = display.prepareOutputCapture()
    if capture.captures():
      let time = uint64(getMonoTime().ticks)
      display.finishOutputCapture(
        capture,
        PresentationSample(
          seconds: time div 1_000_000_000'u64,
          nanoseconds: uint32(time mod 1_000_000_000'u64),
        ),
        withoutCursor = frame,
      )

try:
  run()
except LameError as error:
  quit error.msg, 1
