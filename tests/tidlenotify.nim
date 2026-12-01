when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
else:
  import std/[tempfiles, unittest]
  {.pragma: untypedTemplate.}

import std/[monotimes, options, os, times]
import lame/[server, transport, wire]
import fixtures/localclient

const notifier = "ext_idle_notifier_v1"

template withIdleDisplay(peer, display, path, body: untyped) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-idle-notify-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display =
      newDisplayServer(path, enableInput = true, experimentalXdgShell = true)
    defer:
      display.close()
    display.enableIdleNotifications()
    let peer = connectClient(path)
    defer:
      peer.close()
    let globals = peer.discover(display)
    peer.bindGlobal(globalId(globals, "wl_seat"), "wl_seat", 3, 5)
    peer.bindGlobal(globalId(globals, notifier), notifier, 4, 2)
    peer.exchange(display)
    discard peer.event(3, 0)
    discard peer.event(3, 1)
    body

suite "Wayland idle notifications":
  test "a zero timer emits idled and resumed in order and survives manager destruction":
    withIdleDisplay(peer, display, path):
      peer.request(4, 2, [5'u32, 0, 3])
      peer.request(4, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      discard peer.event(5, 0)
      peer.exchange(display)
      check peer.peekHeader().isNone

      display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 1))
      peer.exchange(display)
      discard peer.event(5, 1)
      discard peer.event(5, 0)
      check peer.peekHeader().isNone

      peer.request(5, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 0))
      peer.exchange(display)
      check peer.peekHeader().isNone

  test "a timed notification wakes a blocking display step":
    withIdleDisplay(peer, display, path):
      let start = getMonoTime()
      peer.request(4, 1, [5'u32, 30, 3])
      peer.flush()
      display.step(0)
      display.step(250)
      peer.exchange(display)
      discard peer.event(5, 0)
      check (getMonoTime() - start).inMilliseconds >= 30

  test "a visible inhibitor suppresses the ordinary timer and leaves the input timer armed":
    withIdleDisplay(peer, display, path):
      display.setIdleInhibitAvailable(true)
      peer.exchange(display)
      discard peer.event(2, 0)
      let window = connectClient(path)
      defer:
        window.close()
      let globals = window.discover(display)
      for (name, id) in [
        ("wl_compositor", 3'u32),
        ("xdg_wm_base", 4'u32),
        ("wp_single_pixel_buffer_manager_v1", 5'u32),
        ("zwp_idle_inhibit_manager_v1", 6'u32),
      ]:
        window.bindGlobal(globalId(globals, name), name, id)
      window.request(3, 0, [7'u32])
      window.request(4, 2, [8'u32, 7])
      window.request(8, 1, [9'u32])
      window.request(7, 6)
      window.exchange(display)
      discard window.event(9, 0)
      var pos = HeaderSize
      let serial = window.event(8, 0).readUint(pos)
      window.request(8, 4, [serial])
      window.request(5, 1, [10'u32, 0, 0, 0, high(uint32)])
      window.request(7, 1, [10'u32, 0, 0])
      window.request(7, 6)
      window.request(6, 1, [11'u32, 7])
      window.exchange(display)
      check display.idleInhibited()

      peer.request(4, 1, [5'u32, 0, 3])
      peer.request(4, 2, [6'u32, 0, 3])
      peer.exchange(display)
      discard peer.event(6, 0)
      check peer.peekHeader().isNone

      window.request(11, 0)
      window.exchange(display)
      check not display.idleInhibited()
      peer.exchange(display)
      discard peer.event(5, 0)
      check peer.peekHeader().isNone
