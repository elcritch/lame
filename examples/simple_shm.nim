## Animated shared-memory Wayland client adapted from Weston's simple-shm 14.0.2.
## Build with Nimony and run inside a Wayland session. Pass a frame count to exit
## after that many frame callbacks.

#[
Copyright © 2011 Benjamin Franzke
Copyright © 2010 Intel Corporation

Permission is hereby granted, free of charge, to any person obtaining a
copy of this software and associated documentation files (the "Software"),
to deal in the Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice (including the next
paragraph) shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
]#

{.feature: "assumeSync".}

import std/[cmdline, strutils, syncio, volatile]
import lame/shm
import lame/waylandwindow
import lame/private/posixcompat
include ../src/lame/private/errorpragmas

var stopping: Sig_atomic
proc stop(sig: cint) {.noconv.} =
  volatileStore(addr stopping, Sig_atomic(1))

proc paint(pixels: var seq[uint32], width, height: int, time: uint32) =
  let
    padding = min(20, min(width, height) div 4)
    centerX = width div 2
    centerY = height div 2
    outer = max(0, min(centerX, centerY) - 8)
    inner = max(0, outer - 32)
  for y in 0 ..< height:
    for x in 0 ..< width:
      var pixel = 0xffffffff'u32
      if x >= padding and x < width - padding and y >= padding and y < height - padding:
        let distance = (x - centerX) * (x - centerX) + (y - centerY) * (y - centerY)
        let phase =
          if distance < inner * inner:
            uint32(distance div 32) + time div 64
          elif distance < outer * outer:
            uint32(y) + time div 32
          else:
            uint32(x) + time div 16
        pixel = (phase * 0x0080401'u32) and 0x00ffffff'u32
        if abs(x - y) > 6 and abs(x + y - height) > 6:
          pixel = pixel or 0xff000000'u32
      pixels[y * width + x] = pixel

proc frameLimit(): int {.lameRaises.} =
  if paramCount() == 0:
    return 0
  if paramCount() != 1:
    failWire("Usage: simple-shm [frame-count]")
  try:
    result = parseInt(paramStr(1))
  except ErrorCode:
    failWire("Frame count must be a positive integer")
  if result <= 0:
    failWire("Frame count must be a positive integer")

proc main() {.lameRaises.} =
  let limit = frameLimit()
  discard signal(SIGINT, stop)
  discard signal(SIGTERM, stop)
  let window =
    openWaylandWindow(250, 250, "Nimony simple-shm", "org.lame.simple-shm", ShmXrgb8888)
  defer:
    window.close()

  var frame = ShmFrame()
  while volatileLoad(addr stopping) == Sig_atomic(0) and not window.closed:
    if limit > 0 and window.frames >= limit:
      break
    if window.canPresent():
      frame.width = window.width
      frame.height = window.height
      frame.pixels.setLen(frame.width * frame.height)
      paint(frame.pixels, frame.width, frame.height, window.frameTime)
      discard window.present(frame)
    window.dispatch(100)
  echo "Completed ", window.frames, " frame callbacks"

try:
  main()
except LameError as error:
  quit error.msg, 1
