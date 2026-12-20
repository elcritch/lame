## Serve X11 and report the entire software output to the integration harness.
import std/[os, strutils]
when defined(nimony):
  import std/syncio
  import lame/private/posixcompat
  {.feature: "assumeSync".}
else:
  import std/posix
  import lame/private/errors
import lame/[server, transport, wire]
import ../fixtures/localclient
include ../../src/lame/private/errorpragmas

proc mapBackdrop(peer: Transport, display: DisplayServer) {.lameRaises.} =
  let globals = peer.discover(display)
  for (name, id) in [
    ("wl_compositor", 4'u32),
    ("xdg_wm_base", 5'u32),
    ("wp_single_pixel_buffer_manager_v1", 6'u32),
    ("wp_viewporter", 7'u32),
  ]:
    peer.bindGlobal(globals.globalId(name), name, id)
  peer.request(4, 0, [8'u32]) # wl_surface
  peer.request(5, 2, [9'u32, 8]) # xdg_surface
  peer.request(9, 1, [10'u32]) # xdg_toplevel
  peer.request(8, 6)
  peer.exchange(display)
  discard peer.event(10, 0)
  let configure = peer.event(9, 0)
  var pos = HeaderSize
  peer.request(9, 4, [configure.readUint(pos)])
  peer.request(7, 1, [11'u32, 8])
  peer.request(11, 2, [12'u32, 12]) # Scale the blue Wayland pixel to the output.
  peer.request(6, 1, [12'u32, 0, 0, high(uint32), high(uint32)])
  peer.request(8, 1, [12'u32, 0, 0])
  peer.request(8, 6)
  peer.exchange(display)

proc main() {.lameRaises.} =
  let display = newDisplayServer(
    paramStr(1), 12, 12, experimentalXdgShell = true, enableInput = true
  )
  defer:
    display.close()
  var number = 0
  when defined(nimony):
    type NumberError = ErrorCode
  else:
    type NumberError = ValueError
  try:
    number = parseInt(paramStr(2))
  except NumberError:
    quit 1
  display.listenX11(number)
  let backdrop = connectClient(paramStr(1))
  defer:
    backdrop.close()
  backdrop.mapBackdrop(display)
  echo "ready"
  stdout.flushFile()
  var control = TPollfd(fd: 0, events: POLLIN)
  while true:
    display.step(-1, wakeFd = 0)
    if poll(addr control, Tnfds(1), 0) > 0:
      var cmd = default(char)
      proc read(fd: cint, dest: pointer, n: int): int {.importc, header: "<unistd.h>".}
      if read(0, addr cmd, 1) != 1 or cmd == 'q':
        break
      if cmd in {'p', 'm', 'h'}:
        if cmd == 'h':
          display.sendInput(InputEvent(kind: pointerMotion, x: WireFixed(2 * 256), y: WireFixed(2 * 256), motionTime: 123))
        if cmd == 'm':
          for batch in 0 ..< 4:
            let stamp = uint32(123 + batch * 18)
            for i in 0 ..< 16:
              display.sendInput(InputEvent(
                kind: pointerMotion, x: WireFixed((1 + i mod 3) * 256),
                y: WireFixed(2 * 256), motionTime: stamp + uint32(i)
              ))
            let state = uint32(1 - batch mod 2)
            display.sendInput(InputEvent(kind: pointerButton, code: 0x110, state: state, time: stamp + 16))
            display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: state, time: stamp + 17))
        echo "paused"
        stdout.flushFile()
        if read(0, addr cmd, 1) != 1:
          break
        if cmd == 'p':
          continue
        if cmd != 'f':
          break
        # Compose the cursor frame without a normal display step in between.
        display.dispatchX11PopupRedraw()
      if cmd == 'r':
        echo display.sceneRevision()
        stdout.flushFile()
        continue
      if cmd == 'i':
        display.sendInput(InputEvent(kind: pointerEnter, x: WireFixed(3 * 256), y: WireFixed(3 * 256)))
        display.sendInput(InputEvent(kind: pointerButton, code: 0x110, state: 1))
        display.sendInput(InputEvent(kind: pointerButton, code: 0x110, state: 0))
        display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 1))
        display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 0))
        continue
      let frame = display.compose()
      var pixels = ""
      for pixel in frame.pixels:
        pixels.add($pixel & " ")
      echo pixels
      stdout.flushFile()

try:
  main()
except LameError as err:
  quit err.msg, 1
