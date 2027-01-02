when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
  import ./fixtures/nimonyposix as posix
else:
  import std/[posix, tempfiles, unittest]
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[options, os, tables]
import lame/[server, transport, wire]
import fixtures/localclient

const
  managerName = "river_window_manager_v1"
  bindingsName = "river_xkb_bindings_v1"
  managerId = 4'u32
  bindingsId = 5'u32
  bindingId = 6'u32
  wmNode = 7'u32
  appCompositor = 3'u32
  appWmBase = 4'u32
  appSurface = 5'u32
  appXdgSurface = 6'u32
  appToplevel = 7'u32
  appSeat = 8'u32
  appKeyboard = 9'u32
  appPixels = 10'u32
  appViewporter = 11'u32
  appViewport = 12'u32
  appBuffer = 13'u32
  width = 64
  red = 0xffff_0000'u32
  # river_window_manager_v1 events and requests
  wmManageStart = 2'u16
  wmRenderStart = 3'u16
  wmWindow = 6'u16
  wmOutput = 7'u16
  wmSeat = 8'u16
  wmManageFinish = 2'u16
  wmRenderFinish = 4'u16

type Event = object
  id: uint32
  opcode: uint16
  bytes: seq[byte]

template withDisplay(host, path, body: untyped) {.untypedTemplate.} =
  block:
    let directory = createTempDir("lame-river-", "")
    defer:
      removeDir(directory)
    let path = directory / "display"
    let host = newDisplayServer(
      path,
      64,
      48,
      experimentalXdgShell = true,
      enableInput = true,
      manageWindows = true,
    )
    defer:
      host.close()
    body

proc connectManager(host: DisplayServer): Transport {.lameRaises.} =
  var pair = default(array[2, cint])
  check socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
  host.attachWindowManager(pair[0])
  newTransport(pair[1])

proc collect(peer: Transport, keyboard = 0'u32): seq[Event] {.lameRaises.} =
  result = @[]
  while peer.peekHeader().isSome:
    let h = peer.peekHeader().get()
    let n = if keyboard != 0 and h.objectId == keyboard and h.opcode == 0: 1 else: 0
    let packet = peer.popMessage(n).get()
    packet.closeFds()
    result.add(Event(id: h.objectId, opcode: h.opcode, bytes: packet.bytes))

proc find(events: seq[Event], id: uint32, opcode: uint16): int =
  result = -1
  for i in 0 ..< events.len:
    if events[i].id == id and events[i].opcode == opcode:
      return i

proc word(event: Event, index = 0): uint32 {.lameRaises.} =
  var pos = HeaderSize
  for i in 0 ..< index:
    discard event.bytes.readUint(pos)
  event.bytes.readUint(pos)

proc initializeSeat(host: DisplayServer) {.lameRaises.} =
  let (file, path) = createTempFile("lame-river-keymap-", "")
  defer:
    file.close()
  removeFile(path)
  host.sendInput(
    InputEvent(kind: seatCapabilities, capabilities: SeatPointer or SeatKeyboard)
  )
  host.sendInput(
    InputEvent(kind: keyboardKeymap, format: 1, fd: getFileHandle(file), size: 1)
  )
  host.sendInput(InputEvent(kind: keyboardEnter))

proc bindManager(
    wm: Transport, host: DisplayServer
): tuple[output, seat: uint32] {.lameRaises.} =
  result = (0'u32, 0'u32)
  let globals = wm.discover(host)
  wm.bindGlobal(globals.globalId(managerName), managerName, managerId, 4)
  wm.bindGlobal(globals.globalId(bindingsName), bindingsName, bindingsId, 1)
  wm.exchange(host)
  let events = wm.collect()
  check events.len > 0
  check events[^1].id == managerId and events[^1].opcode == wmManageStart
  result.output = events[events.find(managerId, wmOutput)].word()
  result.seat = events[events.find(managerId, wmSeat)].word()

proc finishSequences(wm: Transport, host: DisplayServer) {.lameRaises.} =
  ## Finishes the manage sequence in progress and the render sequence after it.
  wm.request(managerId, wmManageFinish)
  wm.exchange(host)
  check wm.collect().find(managerId, wmRenderStart) >= 0
  wm.request(managerId, wmRenderFinish)
  wm.exchange(host)

proc openWindow(app: Transport, host: DisplayServer) {.lameRaises.} =
  let globals = app.discover(host)
  # New ids must come in order.
  app.bindGlobal(globals.globalId("wl_compositor"), "wl_compositor", appCompositor, 6)
  app.bindGlobal(globals.globalId("xdg_wm_base"), "xdg_wm_base", appWmBase, 6)
  app.request(appCompositor, 0, [appSurface])
  app.request(appWmBase, 2, [appXdgSurface, appSurface])
  app.request(appXdgSurface, 1, [appToplevel])
  app.bindGlobal(globals.globalId("wl_seat"), "wl_seat", appSeat, 5)
  app.request(appSeat, 1, [appKeyboard])
  app.bindGlobal(
    globals.globalId("wp_single_pixel_buffer_manager_v1"),
    "wp_single_pixel_buffer_manager_v1",
    appPixels,
  )
  app.bindGlobal(globals.globalId("wp_viewporter"), "wp_viewporter", appViewporter)
  var title = initWireMessage(appToplevel, 2)
  title.addString("Terminal")
  title.finishMessage()
  app.enqueue(title.bytes)
  app.request(appSurface, 6) # initial commit
  app.exchange(host)

proc drawRed(app: Transport, host: DisplayServer, serial, w, h: uint32) {.lameRaises.} =
  app.request(appXdgSurface, 4, [serial])
  app.request(appViewporter, 1, [appViewport, appSurface])
  app.request(appViewport, 2, [w, h])
  app.request(appPixels, 1, [appBuffer, 0xffff_ffff'u32, 0, 0, 0xffff_ffff'u32])
  app.request(appSurface, 1, [appBuffer, 0, 0])
  app.request(appSurface, 6)
  app.exchange(host)

proc showWindow(
    wm, app: Transport, host: DisplayServer, seat: uint32
): uint32 {.lameRaises.} =
  ## Opens the app's window and has the manager size, focus and show it.
  app.openWindow(host)
  wm.exchange(host)
  var events = wm.collect()
  result = events[events.find(managerId, wmWindow)].word()
  wm.request(result, 3, [40'u32, 20'u32]) # propose_dimensions
  wm.request(result, 2, [wmNode]) # get_node
  wm.request(seat, 1, [result]) # focus_window
  wm.request(managerId, wmManageFinish)
  wm.exchange(host)
  app.exchange(host)
  let appEvents = app.collect(appKeyboard)
  app.drawRed(host, appEvents[appEvents.find(appXdgSurface, 0)].word(), 40, 20)
  wm.exchange(host)
  discard wm.collect()
  wm.request(wmNode, 2) # place_top
  wm.request(managerId, wmRenderFinish)
  wm.exchange(host)
  app.exchange(host)

suite "river-window-management-v1":
  test "only the attached window manager sees the globals, and only one manages":
    withDisplay(host, path):
      let public = connectClient(path)
      defer:
        public.close()
      let seen = public.discover(host)
      check managerName notin seen
      check bindingsName notin seen
      let wm = host.connectManager()
      defer:
        wm.close()
      discard wm.bindManager(host)
      let second = host.connectManager()
      defer:
        second.close()
      let globals = second.discover(host)
      second.bindGlobal(globals.globalId(managerName), managerName, managerId, 4)
      second.exchange(host)
      let events = second.collect()
      check events.len == 1
      check events[0].id == managerId and events[0].opcode == 0 # unavailable

  test "a manage_finish outside a manage sequence is a protocol error":
    withDisplay(host, path):
      let wm = host.connectManager()
      defer:
        wm.close()
      discard wm.bindManager(host)
      wm.finishSequences(host)
      wm.request(managerId, wmManageFinish)
      wm.exchange(host)
      let events = wm.collect()
      check events.len == 1
      check events[0].id == 1 and events[0].opcode == 0 # wl_display.error
      check events[0].word(0) == managerId
      check events[0].word(1) == 0 # sequence_order

  test "places, shows and focuses windows as the manager decides":
    withDisplay(host, path):
      host.initializeSeat()
      let wm = host.connectManager()
      defer:
        wm.close()
      let (_, seat) = wm.bindManager(host)
      wm.request(bindingsId, 1, [seat, bindingId, 0x31'u32, 64'u32]) # Super+1
      wm.request(bindingId, 2) # enable
      wm.finishSequences(host)

      let app = connectClient(path)
      defer:
        app.close()
      app.openWindow(host)
      # The display holds the first configure for the window manager.
      check app.collect(appKeyboard).find(appXdgSurface, 0) < 0
      wm.exchange(host)
      var events = wm.collect()
      let created = events.find(managerId, wmWindow)
      check created >= 0
      let window = events[created].word()
      let titled = events.find(window, 4)
      check titled >= 0
      var pos = HeaderSize
      check events[titled].bytes.readString(pos) == "Terminal"
      when defined(linux):
        # unreliable_pid: the test itself is the client
        let pid = events.find(window, 15)
        check pid >= 0 and events[pid].word() == uint32(getCurrentProcessId())
      check events[^1].id == managerId and events[^1].opcode == wmManageStart

      wm.request(window, 3, [40'u32, 20'u32]) # propose_dimensions
      wm.request(window, 2, [wmNode]) # get_node
      wm.request(seat, 1, [window]) # focus_window
      wm.request(managerId, wmManageFinish)
      wm.exchange(host)
      app.exchange(host)
      var appEvents = app.collect(appKeyboard)
      let configured = appEvents.find(appToplevel, 0)
      check configured >= 0
      check appEvents[configured].word(0) == 40
      check appEvents[configured].word(1) == 20
      let serial = appEvents[appEvents.find(appXdgSurface, 0)].word()

      app.drawRed(host, serial, 40, 20)
      # Mapped, but not displayed before the render sequence finishes.
      check host.compose().pixels[6 * width + 5] != red
      wm.exchange(host)
      events = wm.collect()
      let dimensions = events.find(window, 2)
      check dimensions >= 0
      check events[dimensions].word(0) == 40
      check events[dimensions].word(1) == 20
      check events[^1].id == managerId and events[^1].opcode == wmRenderStart
      wm.request(wmNode, 1, [5'u32, 6'u32]) # set_position
      wm.request(wmNode, 2) # place_top
      wm.request(managerId, wmRenderFinish)
      wm.exchange(host)
      let frame = host.compose()
      check frame.pixels[6 * width + 5] == red
      check frame.pixels[25 * width + 44] == red
      check frame.pixels[6 * width + 4] != red
      check frame.pixels[26 * width + 5] != red

      app.exchange(host)
      check app.collect(appKeyboard).find(appKeyboard, 1) >= 0 # wl_keyboard.enter

      # Super+1 goes to the window manager, not the focused window.
      host.sendInput(InputEvent(kind: keyboardModifiers, depressed: 64))
      host.sendInput(
        InputEvent(kind: keyboardKey, code: 2, state: 1, keysym: 0x21, baseKeysym: 0x31)
      )
      host.sendInput(InputEvent(kind: keyboardKey, code: 2, state: 0))
      wm.exchange(host)
      events = wm.collect()
      check events.find(bindingId, 0) >= 0 # pressed
      check events.find(bindingId, 1) >= 0 # released
      check events[^1].id == managerId and events[^1].opcode == wmManageStart
      app.exchange(host)
      check app.collect(appKeyboard).find(appKeyboard, 3) < 0 # no wl_keyboard.key
      wm.finishSequences(host)

      # Other keys reach the window.
      host.sendInput(InputEvent(kind: keyboardModifiers))
      host.sendInput(
        InputEvent(
          kind: keyboardKey, code: 30, state: 1, keysym: 0x61, baseKeysym: 0x61
        )
      )
      app.exchange(host)
      check app.collect(appKeyboard).find(appKeyboard, 3) >= 0

  test "closes windows and hands them back when the manager leaves":
    withDisplay(host, path):
      host.initializeSeat()
      let wm = host.connectManager()
      discard wm.bindManager(host)
      wm.finishSequences(host)
      let app = connectClient(path)
      defer:
        app.close()
      app.openWindow(host)
      wm.exchange(host)
      var events = wm.collect()
      let window = events[events.find(managerId, wmWindow)].word()
      wm.request(managerId, wmManageFinish)
      wm.exchange(host)
      discard wm.collect()
      wm.request(managerId, wmRenderFinish)
      wm.exchange(host)

      # Without a proposal the window waits; once the manager is gone the
      # display configures it itself.
      app.exchange(host)
      check app.collect(appKeyboard).find(appXdgSurface, 0) < 0
      wm.close()
      host.step(0)
      app.exchange(host)
      check app.collect(appKeyboard).find(appXdgSurface, 0) >= 0

      # A new manager sees the window and its closing.
      let next = host.connectManager()
      defer:
        next.close()
      let globals = next.discover(host)
      next.bindGlobal(globals.globalId(managerName), managerName, managerId, 4)
      next.exchange(host)
      events = next.collect()
      check events.find(managerId, wmWindow) >= 0
      let adopted = events[events.find(managerId, wmWindow)].word()
      check adopted != 0 and window != 0
      next.request(managerId, wmManageFinish)
      next.exchange(host)
      discard next.collect()
      next.request(managerId, wmRenderFinish)
      next.exchange(host)
      app.request(appToplevel, 0) # xdg_toplevel.destroy
      app.exchange(host)
      next.exchange(host)
      events = next.collect()
      check events.find(adopted, 0) >= 0 # closed
      check events[^1].id == managerId and events[^1].opcode == wmManageStart

  test "a layer surface that asks for the keyboard takes it from the managed window":
    withDisplay(host, path):
      host.initializeSeat()
      let wm = host.connectManager()
      defer:
        wm.close()
      let (_, seat) = wm.bindManager(host)
      wm.request(bindingsId, 1, [seat, bindingId, 0x31'u32, 64'u32]) # Super+1
      wm.request(bindingId, 2) # enable
      wm.finishSequences(host)
      let app = connectClient(path)
      defer:
        app.close()
      let window = wm.showWindow(app, host, seat)
      check app.collect(appKeyboard).find(appKeyboard, 1) >= 0 # enter

      # A popup on the overlay layer, keyboard on demand (as a Start menu).
      const
        menuCompositor = 3'u32
        menuShell = 4'u32
        menuSeat = 5'u32
        menuKeyboard = 6'u32
        menuPixels = 7'u32
        menuViewporter = 8'u32
        menuSurface = 9'u32
        menuLayer = 10'u32
        menuViewport = 11'u32
        menuBuffer = 12'u32
      let menu = connectClient(path)
      defer:
        menu.close()
      let globals = menu.discover(host)
      menu.bindGlobal(
        globals.globalId("wl_compositor"), "wl_compositor", menuCompositor, 6
      )
      menu.bindGlobal(
        globals.globalId("zwlr_layer_shell_v1"), "zwlr_layer_shell_v1", menuShell, 4
      )
      menu.bindGlobal(globals.globalId("wl_seat"), "wl_seat", menuSeat, 5)
      menu.request(menuSeat, 1, [menuKeyboard])
      menu.bindGlobal(
        globals.globalId("wp_single_pixel_buffer_manager_v1"),
        "wp_single_pixel_buffer_manager_v1",
        menuPixels,
      )
      menu.bindGlobal(
        globals.globalId("wp_viewporter"), "wp_viewporter", menuViewporter
      )
      menu.request(menuCompositor, 0, [menuSurface])
      var layer = initWireMessage(menuShell, 0)
      layer.addUint(menuLayer)
      layer.addUint(menuSurface)
      layer.addUint(0)
      layer.addUint(3) # overlay
      layer.addString("menu")
      layer.finishMessage()
      menu.enqueue(layer.bytes)
      menu.request(menuLayer, 0, [10'u32, 10'u32]) # set_size
      menu.request(menuLayer, 1, [2'u32 or 4'u32]) # set_anchor: bottom, left
      menu.request(menuLayer, 4, [2'u32]) # set_keyboard_interactivity: on demand
      menu.request(menuSurface, 6)
      menu.exchange(host)
      var events = menu.collect(menuKeyboard)
      let configure = events.find(menuLayer, 0)
      check configure >= 0
      menu.request(menuLayer, 6, [events[configure].word()]) # ack_configure
      menu.request(menuViewporter, 1, [menuViewport, menuSurface])
      menu.request(menuViewport, 2, [10'u32, 10'u32])
      menu.request(menuPixels, 1, [menuBuffer, 0xffff_ffff'u32, 0, 0, 0xffff_ffff'u32])
      menu.request(menuSurface, 1, [menuBuffer, 0, 0])
      menu.request(menuSurface, 6)
      menu.exchange(host)
      host.step(0)
      menu.exchange(host)
      check menu.collect(menuKeyboard).find(menuKeyboard, 1) >= 0 # enter
      app.exchange(host)
      check app.collect(appKeyboard).find(appKeyboard, 2) >= 0 # leave

      # The manager focusing the same window again leaves the keyboard alone.
      host.sendInput(InputEvent(kind: keyboardModifiers, depressed: 64))
      host.sendInput(
        InputEvent(kind: keyboardKey, code: 2, state: 1, keysym: 0x21, baseKeysym: 0x31)
      )
      host.sendInput(InputEvent(kind: keyboardKey, code: 2, state: 0))
      host.sendInput(InputEvent(kind: keyboardModifiers))
      wm.exchange(host)
      let started = wm.collect() # (one call: Nimony evaluates a call before [^1] twice)
      check started.len > 0 and started[^1].opcode == wmManageStart
      wm.request(seat, 1, [window]) # focus_window
      wm.finishSequences(host)
      app.exchange(host)
      check app.collect(appKeyboard).find(appKeyboard, 1) < 0
      menu.exchange(host)
      check menu.collect(menuKeyboard).find(menuKeyboard, 2) < 0

      # When the popup goes, the keyboard goes back to the manager's window.
      menu.request(menuSurface, 1, [0'u32, 0, 0]) # attach no buffer: unmap
      menu.request(menuSurface, 6)
      menu.exchange(host)
      host.step(0)
      app.exchange(host)
      check app.collect(appKeyboard).find(appKeyboard, 1) >= 0 # enter
