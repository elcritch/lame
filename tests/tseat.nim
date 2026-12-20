when defined(nimony):
  include ./fixtures/nimonytest
  include ./fixtures/nimonyfiles
  include ../src/lame/private/errorpragmas
  import ./fixtures/nimonyposix as posix
else:
  import std/[posix, tempfiles, unittest]
  from lame/private/errors import failWire
  {.pragma: untypedTemplate.}
  {.pragma: lameRaises.}

import std/[endians, options, os, tables]
import lame/[server, shm, transport, wire]
import lame/private/textinput
import fixtures/localclient

const
  subcompositorId = 3'u32
  compositor = 4'u32
  shmId = 5'u32
  wmBase = 6'u32
  seatId = 7'u32
  core = 8'u32
  shell = 9'u32
  toplevel = 10'u32
  pool = 11'u32
  buffer = 12'u32
  pointerId = 13'u32
  keyboardId = 14'u32
  managerId = 15'u32
  dataDeviceId = 16'u32
  sourceId = 17'u32
  primaryManagerId = 17'u32
  primaryDeviceId = 18'u32
  primarySourceId = 19'u32
  idleManagerId = 14'u32
  exporterId = 14'u32
  importerId = 15'u32
  gesturesId = 14'u32

template withSeatOutput(
    display, path, width, height, manage, body: untyped
) {.untypedTemplate.} =
  block:
    let dir = createTempDir("lame-seat-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(
      path,
      width,
      height,
      experimentalXdgShell = true,
      enableInput = true,
      manageWindows = manage,
    )
    defer:
      display.close()
    body

template withSeat(display, path, body: untyped) {.untypedTemplate.} =
  withSeatOutput(display, path, 8, 8, false):
    body

proc mapWindow(
    peer: Transport,
    display: DisplayServer,
    width, capabilities: uint32,
    height = 1'u32,
    color = 0'u32,
    outputId = 0'u32,
    seatVersion = 1'u32,
    clipboardVersion = 0'u32,
    bindSubcompositor = false,
    bindActivation = false,
    bindShortcutInhibit = false,
    bindRelativePointer = false,
    bindPointerConstraints = false,
    xdgVersion = 1'u32,
    bindKeyboard = false,
    bindDialogManager = false,
    bindPrimarySelection = false,
    bindIdleInhibit = false,
    bindTextInput = false,
    bindForeign = false,
    gesturesVersion = 0'u32,
) {.lameRaises.} =
  let globals = peer.discover(display)
  if bindSubcompositor:
    peer.bindGlobal(
      globalId(globals, "wl_subcompositor"), "wl_subcompositor", subcompositorId
    )
  peer.bindGlobal(globalId(globals, "wl_compositor"), "wl_compositor", compositor)
  peer.bindGlobal(globalId(globals, "wl_shm"), "wl_shm", shmId)
  peer.bindGlobal(globalId(globals, "xdg_wm_base"), "xdg_wm_base", wmBase, xdgVersion)
  peer.bindGlobal(
    globalId(globals, "wl_seat"), "wl_seat", seatId, version = seatVersion
  )
  peer.request(compositor, 0, [core])
  peer.request(wmBase, 2, [shell, core])
  peer.request(shell, 1, [toplevel])
  peer.request(core, 6)
  peer.exchange(display)
  discard peer.event(shmId, 0)
  discard peer.event(shmId, 0)
  let caps = peer.event(seatId, 0)
  var pos = HeaderSize
  check caps.readUint(pos) == capabilities
  if seatVersion >= 2:
    let name = peer.event(seatId, 1)
    pos = HeaderSize
    check name.readString(pos) == "seat0"
  if xdgVersion >= 5:
    discard peer.event(toplevel, 3) # wm_capabilities
  if xdgVersion >= 4:
    discard peer.event(toplevel, 2) # configure_bounds
  discard peer.event(toplevel, 0)
  let config = peer.event(shell, 0)
  pos = HeaderSize
  peer.request(shell, 4, [config.readUint(pos)])

  let (file, path) = createTempFile("lame-seat-pixels-", ".bin")
  defer:
    file.close()
  removeFile(path)
  var pixels = newSeq[uint32](int(width * height))
  for i in 0 ..< pixels.len:
    littleEndian32(addr pixels[i], addr color)
  check file.writeBuffer(addr pixels[0], pixels.len * 4) == pixels.len * 4
  file.flushFile()
  peer.request(shmId, 0, [pool, width * height * 4], [getFileHandle(file)])
  peer.request(pool, 0, [buffer, 0, width, height, width * 4, ShmArgb8888])
  peer.request(core, 1, [buffer, 0, 0])
  peer.request(core, 6)
  peer.request(seatId, 0, [pointerId])
  peer.exchange(display)
  discard peer.event(buffer, 0)
  if bindTextInput:
    peer.request(seatId, 1, [keyboardId])
    peer.bindGlobal(
      globalId(globals, "zwp_text_input_manager_v3"), "zwp_text_input_manager_v3", 15
    )
    peer.request(15, 1, [16'u32, seatId])
    peer.exchange(display)
  if bindActivation:
    peer.bindGlobal(globalId(globals, "xdg_activation_v1"), "xdg_activation_v1", 14)
    peer.exchange(display)
  if bindShortcutInhibit:
    peer.request(seatId, 1, [keyboardId])
    peer.bindGlobal(
      globalId(globals, "zwp_keyboard_shortcuts_inhibit_manager_v1"),
      "zwp_keyboard_shortcuts_inhibit_manager_v1",
      15,
    )
    peer.exchange(display)
  if bindRelativePointer:
    peer.bindGlobal(
      globalId(globals, "zwp_relative_pointer_manager_v1"),
      "zwp_relative_pointer_manager_v1",
      14,
    )
    peer.request(14, 1, [15'u32, pointerId])
    if bindPointerConstraints:
      peer.bindGlobal(
        globalId(globals, "zwp_pointer_constraints_v1"),
        "zwp_pointer_constraints_v1",
        16,
      )
    peer.exchange(display)
  if outputId != 0:
    peer.bindGlobal(globalId(globals, "wl_output"), "wl_output", outputId, version = 2)
    peer.exchange(display)
  if clipboardVersion != 0 or bindKeyboard or bindDialogManager:
    peer.request(seatId, 1, [keyboardId])
  if bindDialogManager:
    peer.bindGlobal(
      globalId(globals, "xdg_wm_dialog_v1"), "xdg_wm_dialog_v1", managerId
    )
  if clipboardVersion != 0:
    peer.bindGlobal(
      globalId(globals, "wl_data_device_manager"),
      "wl_data_device_manager",
      managerId,
      version = clipboardVersion,
    )
    peer.request(managerId, 1, [dataDeviceId, seatId])
  if clipboardVersion != 0 or bindKeyboard or bindDialogManager:
    peer.exchange(display)
  if bindPrimarySelection:
    const iface = "zwp_primary_selection_device_manager_v1"
    peer.bindGlobal(globalId(globals, iface), iface, primaryManagerId)
    peer.request(primaryManagerId, 1, [primaryDeviceId, seatId])
  if clipboardVersion != 0 or bindKeyboard or bindDialogManager:
    peer.exchange(display)
  if bindIdleInhibit:
    const iface = "zwp_idle_inhibit_manager_v1"
    peer.bindGlobal(globalId(globals, iface), iface, idleManagerId)
    peer.exchange(display)
  if bindForeign:
    const
      exporter = "zxdg_exporter_v2"
      importer = "zxdg_importer_v2"
    peer.bindGlobal(globalId(globals, exporter), exporter, exporterId)
    peer.bindGlobal(globalId(globals, importer), importer, importerId)
    peer.exchange(display)
  if gesturesVersion != 0:
    const iface = "zwp_pointer_gestures_v1"
    peer.bindGlobal(globalId(globals, iface), iface, gesturesId, gesturesVersion)
    peer.exchange(display)

proc receive(peer: Transport, display: DisplayServer) {.lameRaises.} =
  display.step(0)
  discard peer.readAvailable()

proc location(kind: InputKind, x: int32): InputEvent =
  if kind == pointerEnter:
    InputEvent(kind: pointerEnter, x: WireFixed(x * 256), y: WireFixed(32))
  else:
    InputEvent(
      kind: pointerMotion, x: WireFixed(x * 256), y: WireFixed(32), motionTime: 50
    )

proc expectEnter(peer: Transport, x: uint32) {.lameRaises.} =
  let event = peer.event(pointerId, 0)
  var pos = HeaderSize
  check event.readUint(pos) != 0
  check event.readUint(pos) == core
  check event.readUint(pos) == x * 256
  check event.readUint(pos) == 32

proc readKeymap(peer: Transport) {.lameRaises.} =
  let map = peer.popMessage(1).get()
  defer:
    map.closeFds()
  let header = map.bytes.peekHeader().get()
  check header.objectId == keyboardId and header.opcode == 0
  var pos = HeaderSize
  check map.bytes.readUint(pos) == 1
  check map.bytes.readUint(pos) == 4
  let fd = map.fds()[0]
  check lseek(fd, Off(0), SEEK_SET) == 0
  var contents = default(array[4, char])
  check read(fd, addr contents[0], 4) == 4
  check contents == ['m', 'a', 'p', '\0']

proc installKeymap(display: DisplayServer) {.lameRaises.} =
  let (file, path) = createTempFile("lame-keymap-", ".bin")
  defer:
    file.close()
  removeFile(path)
  let bytes = ['m', 'a', 'p', '\0']
  check file.writeBuffer(addr bytes[0], 4) == 4
  file.flushFile()
  display.sendInput(
    InputEvent(kind: keyboardKeymap, format: 1, size: 4, fd: getFileHandle(file))
  )

suite "virtual Wayland seat":
  test "deliver pointer bursts, clicks and keys in order before another display step":
    withSeat(display, path):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let peer = connectClient(path)
      defer: peer.close()
      peer.mapWindow(display, 6, caps, seatVersion = 5)
      display.installKeymap()
      peer.request(seatId, 1, [keyboardId])
      peer.exchange(display)
      peer.readKeymap()
      discard peer.event(keyboardId, 5)
      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      peer.receive(display)
      peer.expectEnter(1)
      discard peer.event(pointerId, 5)
      discard peer.event(keyboardId, 1)
      discard peer.event(keyboardId, 4)

      for batch in 0 ..< 16:
        for i in 0 ..< 16:
          var motion = location(pointerMotion, int32(i mod 6))
          motion.motionTime = uint32(batch * 16 + i)
          display.sendInput(motion)
        let state = uint32(1 - batch mod 2)
        display.sendInput(InputEvent(kind: pointerButton, code: 272, state: state))
        display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: state))
        require peer.readAvailable()
        require peer.peekHeader().isSome
        for i in 0 ..< 16:
          let motion = peer.event(pointerId, 2)
          var pos = HeaderSize
          check motion.readUint(pos) == uint32(batch * 16 + i)
          check motion.readUint(pos) == uint32(i mod 6) * 256
          discard peer.event(pointerId, 5)
        var pos = HeaderSize + 12
        check peer.event(pointerId, 3).readUint(pos) == state
        discard peer.event(pointerId, 5)
        pos = HeaderSize + 12
        check peer.event(keyboardId, 3).readUint(pos) == state
        check peer.peekHeader().isNone

  test "send button release to the grabbed surface and then transfer pointer focus":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, SeatPointer)
      upper.mapWindow(display, 2, SeatPointer)
      display.sendInput(location(pointerEnter, 1))
      upper.receive(display)
      upper.expectEnter(1)
      display.sendInput(InputEvent(kind: pointerButton, time: 12, code: 272, state: 1))
      display.sendInput(location(pointerMotion, 4))
      display.sendInput(
        InputEvent(kind: pointerAxis, axisTime: 55, axis: 0, value: WireFixed(256))
      )
      display.sendInput(InputEvent(kind: pointerButton, time: 13, code: 272, state: 0))
      upper.receive(display)
      lower.receive(display)
      discard upper.event(pointerId, 3)
      let motion = upper.event(pointerId, 2)
      var pos = HeaderSize
      check motion.readUint(pos) == 50
      check motion.readUint(pos) == 4'u32 * 256
      discard upper.event(pointerId, 4)
      discard upper.event(pointerId, 3)
      discard upper.event(pointerId, 1)
      lower.expectEnter(4)

  test "apply a committed region snapshot after subsequent region edits":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 6, SeatPointer)
      peer.request(compositor, 1, [keyboardId])
      peer.request(keyboardId, 1, [0'u32, 0, 6, 1])
      peer.request(core, 5, [keyboardId])
      peer.request(keyboardId, 2, [0'u32, 0, 6, 1])
      peer.request(core, 6)
      peer.exchange(display)
      display.sendInput(location(pointerEnter, 1))
      peer.receive(display)
      peer.expectEnter(1)

      peer.request(core, 5, [keyboardId])
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(pointerId, 1)
      check peer.peekHeader().isNone

  test "send leave on unmap and forget focus when a surface ID is destroyed":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 6, SeatPointer)
      display.sendInput(location(pointerEnter, 1))
      peer.receive(display)
      peer.expectEnter(1)

      peer.request(core, 1, [0'u32, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(pointerId, 1)

      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(toplevel, 0)
      let config = peer.event(shell, 0)
      var pos = HeaderSize
      peer.request(shell, 4, [config.readUint(pos)])
      peer.request(core, 1, [buffer, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(buffer, 0)
      peer.expectEnter(1)

      peer.request(toplevel, 0)
      peer.request(shell, 0)
      peer.request(core, 0)
      peer.exchange(display)
      for id in [toplevel, shell, core]:
        let deleted = peer.event(1, 1)
        pos = HeaderSize
        check deleted.readUint(pos) == id
      peer.request(compositor, 0, [core])
      peer.exchange(display)
      check peer.peekHeader().isNone

  test "retain the keymap and held keys while transferring keyboard focus":
    withSeat(display, path):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, caps)
      upper.mapWindow(display, 2, caps)

      display.installKeymap()
      lower.request(seatId, 1, [keyboardId])
      lower.exchange(display)
      lower.readKeymap()
      upper.request(seatId, 1, [keyboardId])
      upper.exchange(display)
      upper.readKeymap()

      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      display.sendInput(InputEvent(kind: keyboardKey, time: 1, code: 42, state: 1))
      display.sendInput(InputEvent(kind: keyboardModifiers, depressed: 1))
      upper.receive(display)
      upper.expectEnter(1)
      discard upper.event(keyboardId, 1)
      discard upper.event(keyboardId, 4)
      discard upper.event(keyboardId, 3)
      discard upper.event(keyboardId, 4)

      display.sendInput(location(pointerMotion, 4))
      display.sendInput(InputEvent(kind: pointerButton, time: 42, code: 272, state: 1))
      upper.receive(display)
      lower.receive(display)
      discard upper.event(pointerId, 1)
      discard upper.event(keyboardId, 2)
      lower.expectEnter(4)
      let enter = lower.event(keyboardId, 1)
      var pos = HeaderSize
      check enter.readUint(pos) != 0
      check enter.readUint(pos) == core
      let held = enter.readArray(pos)
      var key = 0'u32
      check held.len == 4
      copyMem(addr key, addr held[0], 4)
      check key == 42
      let modifiers = lower.event(keyboardId, 4)
      pos = HeaderSize + 4
      check modifiers.readUint(pos) == 1
      discard lower.event(pointerId, 3)

      display.sendInput(InputEvent(kind: keyboardLeave))
      display.sendInput(InputEvent(kind: keyboardKey, time: 43, code: 42, state: 0))
      lower.receive(display)
      discard lower.event(keyboardId, 2)
      check lower.peekHeader().isNone

  test "pointer focus enters a subsurface while keyboard focus enters its main surface":
    withSeat(display, path):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 4, caps, bindSubcompositor = true)
      display.installKeymap()
      peer.request(seatId, 1, [keyboardId])
      peer.request(compositor, 0, [15'u32])
      peer.request(subcompositorId, 1, [16'u32, 15, core])
      peer.request(16, 1, [2'u32, 0])
      peer.request(15, 1, [buffer, 0, 0])
      peer.request(15, 6)
      peer.request(core, 6)
      peer.exchange(display)
      peer.readKeymap()
      discard peer.event(buffer, 0)

      display.sendInput(location(pointerEnter, 3))
      display.sendInput(InputEvent(kind: keyboardEnter))
      peer.receive(display)
      let enter = peer.event(pointerId, 0)
      var pos = HeaderSize + 4
      check enter.readUint(pos) == 15
      check enter.readUint(pos) == 256
      let focus = peer.event(keyboardId, 1)
      pos = HeaderSize + 4
      check focus.readUint(pos) == core
      discard peer.event(keyboardId, 4)
      check peer.peekHeader().isNone

proc point(kind: InputKind, x, y: int32): InputEvent =
  if kind == pointerEnter:
    InputEvent(kind: pointerEnter, x: WireFixed(x * 256), y: WireFixed(y * 256))
  else:
    InputEvent(kind: pointerMotion, x: WireFixed(x * 256), y: WireFixed(y * 256))

proc click(display: DisplayServer, state: uint32) {.lameRaises.} =
  display.sendInput(InputEvent(kind: pointerButton, code: 272, state: state))

proc expectConfigure(
    peer: Transport, width, height: uint32, expectedStates: openArray[uint32]
): uint32 {.lameRaises.} =
  let config = peer.event(toplevel, 0)
  var pos = HeaderSize
  check config.readUint(pos) == width
  check config.readUint(pos) == height
  let states = config.readArray(pos)
  check states.len == expectedStates.len * 4
  pos = 0
  for i in 0 ..< expectedStates.len:
    check states.readUint(pos) == expectedStates[i]
  let surfaceConfig = peer.event(shell, 0)
  pos = HeaderSize
  surfaceConfig.readUint(pos)

proc pixel(display: DisplayServer, x, y: int): uint32 {.lameRaises.} =
  let frame = display.compose()
  frame.pixels[y * frame.width + x]

proc seatEvents(
    peer: Transport
): tuple[
  pointerEnter, pointerLeave, keyboardEnter, keyboardLeave: uint32, buttons, keys: int
] {.lameRaises.} =
  result = (0'u32, 0'u32, 0'u32, 0'u32, 0, 0)
  while peer.peekHeader().isSome:
    let header = peer.peekHeader().get()
    let event = peer.event(header.objectId, header.opcode)
    var pos = HeaderSize + 4
    case header.objectId
    of pointerId:
      case header.opcode
      of 0:
        result.pointerEnter = event.readUint(pos)
      of 1:
        result.pointerLeave = event.readUint(pos)
      of 3:
        inc result.buttons
      else:
        discard
    of keyboardId:
      case header.opcode
      of 1:
        result.keyboardEnter = event.readUint(pos)
      of 2:
        result.keyboardLeave = event.readUint(pos)
      of 3:
        inc result.keys
      else:
        discard
    else:
      discard

suite "nested window management":
  test "maximize, enter and exit fullscreen, then restore the window bounds":
    withSeatOutput(display, path, 240, 180, true):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      const red = 0xffaa0000'u32
      const blue = 0xff0000aa'u32
      lower.mapWindow(display, 80, SeatPointer, 75, red)
      upper.mapWindow(display, 60, SeatPointer, 40, blue)

      upper.request(toplevel, 9) # set_maximized
      upper.exchange(display)
      let maximized = upper.expectConfigure(240, 180, [1'u32])
      check display.pixel(0, 0) == red
      upper.request(shell, 4, [maximized])
      upper.request(core, 6)
      upper.exchange(display)
      check display.pixel(0, 0) == blue

      upper.request(toplevel, 11, [0'u32]) # set_fullscreen
      upper.exchange(display)
      let fullscreen = upper.expectConfigure(240, 180, [2'u32])
      upper.request(shell, 4, [fullscreen])
      upper.request(core, 6)
      upper.exchange(display)
      check display.pixel(0, 0) == 0xff000000'u32
      check display.pixel(90, 70) == blue

      upper.request(toplevel, 12) # unset_fullscreen
      upper.exchange(display)
      let returnToMaximized = upper.expectConfigure(240, 180, [1'u32])
      upper.request(shell, 4, [returnToMaximized])
      upper.request(core, 6)
      upper.exchange(display)
      check display.pixel(0, 0) == blue

      upper.request(toplevel, 10) # unset_maximized
      upper.exchange(display)
      let restored = upper.expectConfigure(60, 40, [])
      upper.request(shell, 4, [restored])
      upper.request(core, 6)
      upper.exchange(display)
      check display.pixel(0, 0) == red
      check display.pixel(48, 32) == blue
      check display.pixel(108, 72) == 0

  test "minimize suspends a version 6 window until Alt+Tab restores it":
    withSeatOutput(display, path, 240, 180, true):
      const red = 0xffaa0000'u32
      const blue = 0xff0000aa'u32
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 80, caps, 75, red)
      upper.mapWindow(display, 60, caps, 40, blue, xdgVersion = 6)
      display.installKeymap()
      display.sendInput(InputEvent(kind: keyboardEnter))
      upper.receive(display)
      discard upper.expectConfigure(0, 0, [4'u32])
      upper.request(toplevel, 13) # set_minimized
      upper.exchange(display)
      discard upper.expectConfigure(0, 0, [4'u32, 9])
      discard upper.expectConfigure(0, 0, [9'u32])
      lower.receive(display)
      discard lower.expectConfigure(0, 0, [4'u32])
      check display.pixel(48, 32) == red

      display.sendInput(InputEvent(kind: keyboardKey, code: 56, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 15, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 15, state: 0))
      display.sendInput(InputEvent(kind: keyboardKey, code: 56, state: 0))
      upper.receive(display)
      discard upper.expectConfigure(0, 0, [])
      discard upper.expectConfigure(0, 0, [4'u32])
      check display.pixel(48, 32) == blue

  test "a modal dialog blocks its parent but leaves other windows interactive":
    withSeatOutput(display, path, 240, 180, true):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let parent = connectClient(path)
      defer:
        parent.close()
      let other = connectClient(path)
      defer:
        other.close()
      parent.mapWindow(display, 100, caps, 90, bindDialogManager = true)
      other.mapWindow(display, 95, caps, 55, bindKeyboard = true)
      display.installKeymap()
      parent.receive(display)
      parent.readKeymap()
      other.receive(display)
      other.readKeymap()
      display.sendInput(point(pointerEnter, 10, 10))
      display.sendInput(InputEvent(kind: keyboardEnter))
      parent.receive(display)
      let initial = parent.seatEvents()
      check initial.pointerEnter == core
      check initial.keyboardEnter == core

      const dialogCore = 16'u32
      const dialogShell = 17'u32
      const dialogToplevel = 18'u32
      const dialog = 19'u32
      const dialogBuffer = 20'u32
      parent.request(compositor, 0, [dialogCore])
      parent.request(wmBase, 2, [dialogShell, dialogCore])
      parent.request(dialogShell, 1, [dialogToplevel])
      parent.request(dialogToplevel, 1, [toplevel])
      parent.request(managerId, 1, [dialog, dialogToplevel])
      parent.request(dialog, 1) # set_modal before mapping
      parent.request(dialogCore, 6)
      parent.exchange(display)
      discard parent.event(dialogToplevel, 0)
      var pos = HeaderSize
      parent.request(dialogShell, 4, [parent.event(dialogShell, 0).readUint(pos)])
      parent.request(pool, 0, [dialogBuffer, 0, 30, 20, 120, ShmArgb8888])
      parent.request(dialogCore, 1, [dialogBuffer, 0, 0])
      parent.request(dialogCore, 6)
      parent.exchange(display)
      discard parent.event(dialogBuffer, 0)
      let modalMapped = parent.seatEvents()
      check modalMapped.pointerLeave == core
      check modalMapped.keyboardLeave == core
      check modalMapped.keyboardEnter == dialogCore
      display.click(1)
      display.click(0)
      display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 0))
      parent.receive(display)
      let modalInput = parent.seatEvents()
      check modalInput.buttons == 0
      check modalInput.keys == 2

      display.sendInput(point(pointerMotion, 120, 45))
      display.click(1)
      display.click(0)
      display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 30, state: 0))
      other.receive(display)
      let unrelatedInput = other.seatEvents()
      check unrelatedInput.pointerEnter == core
      check unrelatedInput.keyboardEnter == core
      check unrelatedInput.buttons == 2
      check unrelatedInput.keys == 2
      parent.receive(display)
      check parent.seatEvents().keyboardLeave == dialogCore

      display.sendInput(point(pointerMotion, 10, 10))
      display.click(1)
      display.click(0)
      parent.receive(display)
      let parentClick = parent.seatEvents()
      check parentClick.pointerEnter == 0
      check parentClick.buttons == 0
      check parentClick.keyboardEnter == dialogCore

      parent.request(dialog, 2) # unset_modal
      parent.exchange(display)
      let nonmodal = parent.seatEvents()
      check nonmodal.pointerEnter == core
      check nonmodal.keyboardEnter == core
      parent.request(dialog, 1)
      parent.exchange(display)
      let modalAgain = parent.seatEvents()
      check modalAgain.pointerLeave == core
      check modalAgain.keyboardEnter == dialogCore
      parent.request(dialog, 0)
      parent.exchange(display)
      let dialogDestroyed = parent.seatEvents()
      check dialogDestroyed.pointerEnter == core
      check dialogDestroyed.keyboardEnter == core

  test "nested popup grabs follow submenu focus and dismiss when clicking another client":
    withSeatOutput(display, path, 240, 180, true):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 80, caps, 75)
      upper.mapWindow(display, 60, caps, 40, xdgVersion = 3)
      display.installKeymap()
      upper.request(seatId, 1, [keyboardId])
      upper.exchange(display)
      upper.readKeymap()
      display.sendInput(point(pointerEnter, 49, 33))
      display.sendInput(InputEvent(kind: keyboardEnter))
      display.click(1)
      upper.receive(display)
      discard upper.event(pointerId, 0)
      discard upper.expectConfigure(0, 0, [4'u32])
      discard upper.event(keyboardId, 1)
      discard upper.event(keyboardId, 4)
      let button = upper.event(pointerId, 3)
      var pos = HeaderSize
      let serial = button.readUint(pos)

      const positioner = 15'u32
      const popupCore = 16'u32
      const popupShell = 17'u32
      const popup = 18'u32
      upper.request(wmBase, 1, [positioner])
      upper.request(positioner, 1, [10'u32, 10])
      upper.request(positioner, 2, [10'u32, 10, 2, 2])
      upper.request(compositor, 0, [popupCore])
      upper.request(wmBase, 2, [popupShell, popupCore])
      upper.request(popupShell, 2, [popup, shell, positioner])
      upper.request(popup, 1, [seatId, serial])
      upper.request(popupCore, 6)
      upper.exchange(display)
      discard upper.event(popup, 0)
      let configure = upper.event(popupShell, 0)
      pos = HeaderSize
      upper.request(popupShell, 4, [configure.readUint(pos)])
      upper.request(popupCore, 1, [buffer, 0, 0])
      upper.request(popupCore, 6)
      upper.exchange(display)
      discard upper.event(buffer, 0)
      upper.receive(display)
      discard upper.event(keyboardId, 2)
      let enter = upper.event(keyboardId, 1)
      pos = HeaderSize + 4
      check enter.readUint(pos) == popupCore
      discard upper.event(keyboardId, 4)

      display.click(0)
      upper.receive(display)
      discard upper.event(pointerId, 3)

      const submenuCore = 19'u32
      const submenuShell = 20'u32
      const submenu = 21'u32
      upper.request(positioner, 2, [1'u32, 1, 1, 1])
      upper.request(compositor, 0, [submenuCore])
      upper.request(wmBase, 2, [submenuShell, submenuCore])
      upper.request(submenuShell, 2, [submenu, popupShell, positioner])
      upper.request(submenu, 1, [seatId, serial]) # same grab, after button release
      upper.request(submenuCore, 6)
      upper.exchange(display)
      discard upper.event(submenu, 0)
      pos = HeaderSize
      upper.request(submenuShell, 4, [upper.event(submenuShell, 0).readUint(pos)])
      upper.request(submenuCore, 1, [buffer, 0, 0])
      upper.request(submenuCore, 6)
      upper.exchange(display)
      discard upper.event(buffer, 0)
      discard upper.event(keyboardId, 2)
      pos = HeaderSize + 4
      check upper.event(keyboardId, 1).readUint(pos) == submenuCore
      discard upper.event(keyboardId, 4)
      upper.request(submenu, 0)
      upper.exchange(display)
      discard upper.event(1, 1)
      discard upper.event(keyboardId, 2)
      pos = HeaderSize + 4
      check upper.event(keyboardId, 1).readUint(pos) == popupCore
      discard upper.event(keyboardId, 4)

      check not display.pointerOverPopup()
      display.sendInput(point(pointerMotion, 60, 45))
      require upper.readAvailable()
      check upper.seatEvents().pointerEnter == popupCore
      check display.pointerOverPopup()
      let revision = display.sceneRevision()
      upper.request(popupCore, 1, [buffer, 0, 0])
      upper.request(popupCore, 6)
      upper.flush()
      display.step(1)
      check display.sceneRevision() > revision
      require upper.readAvailable()
      discard upper.event(buffer, 0)

      display.sendInput(point(pointerMotion, 20, 20))
      check not display.pointerOverPopup()
      upper.receive(display)
      discard upper.event(pointerId, 1)
      lower.receive(display)
      check lower.peekHeader().isNone

      display.click(1)
      display.click(0)
      upper.receive(display)
      discard upper.event(popup, 1)
      discard upper.event(keyboardId, 2)
      let parent = upper.event(keyboardId, 1)
      pos = HeaderSize + 4
      check parent.readUint(pos) == core
      discard upper.event(keyboardId, 4)
      lower.receive(display)
      discard lower.event(pointerId, 0)
      check lower.peekHeader().isNone

  test "cascade windows and click an exposed window to raise and activate it":
    withSeatOutput(display, path, 240, 180, true):
      const red = 0xffff0000'u32
      const blue = 0xff0000ff'u32
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 120, caps, 100, red)
      upper.mapWindow(display, 120, caps, 100, blue)
      check display.pixel(30, 20) == red
      check display.pixel(60, 50) == blue
      check display.pixel(140, 50) == blue

      display.installKeymap()
      display.sendInput(point(pointerEnter, 60, 50))
      display.sendInput(InputEvent(kind: keyboardEnter))
      upper.receive(display)
      let enter = upper.event(pointerId, 0)
      var pos = HeaderSize + 8
      check enter.readUint(pos) == 12'u32 * 256
      check enter.readUint(pos) == 18'u32 * 256
      discard upper.expectConfigure(0, 0, [4'u32])

      display.sendInput(point(pointerMotion, 30, 20))
      display.click(1)
      display.click(0)
      upper.receive(display)
      lower.receive(display)
      discard upper.event(pointerId, 1)
      discard upper.expectConfigure(0, 0, [])
      discard lower.event(pointerId, 0)
      discard lower.expectConfigure(0, 0, [4'u32])
      discard lower.event(pointerId, 3)
      discard lower.event(pointerId, 3)
      check display.pixel(60, 50) == red
      check display.pixel(140, 50) == blue

  test "anchor a top-left resize to committed geometry with later configures pending":
    withSeatOutput(display, path, 240, 180, true):
      const color = 0xff455667'u32
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 120, SeatPointer, 100, color)
      display.sendInput(point(pointerEnter, 28, 24))
      display.click(1)
      peer.receive(display)
      discard peer.event(pointerId, 0)
      let button = peer.event(pointerId, 3)
      var pos = HeaderSize
      let pressed = button.readUint(pos)

      peer.request(toplevel, 6, [seatId, pressed + 1, 5])
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(toplevel, 6, [seatId, pressed, 5])
      peer.exchange(display)
      let first = peer.expectConfigure(120, 100, [3'u32])
      discard peer.event(pointerId, 1)

      display.sendInput(point(pointerMotion, 48, 36))
      display.sendInput(point(pointerMotion, 58, 44))
      peer.receive(display)
      let middle = peer.expectConfigure(100, 88, [3'u32])
      discard peer.expectConfigure(90, 80, [3'u32])
      check display.pixel(0, 0) == color
      check display.pixel(119, 99) == color

      peer.request(pool, 0, [keyboardId, 0, 96, 82, 96'u32 * 4, ShmArgb8888])
      peer.request(shell, 4, [middle])
      peer.request(core, 1, [keyboardId, 0, 0])
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(keyboardId, 0)
      check display.pixel(23, 18) == 0
      check display.pixel(24, 17) == 0
      check display.pixel(24, 18) == color
      check display.pixel(119, 99) == color

      display.click(0)
      peer.receive(display)
      let finished = peer.expectConfigure(90, 80, [])
      discard peer.event(pointerId, 0)
      peer.request(shell, 4, [finished])
      peer.request(core, 6)
      peer.exchange(display)
      check display.pixel(119, 99) == color
      peer.request(shell, 4, [first])
      peer.exchange(display)
      let err = peer.event(1, 0)
      pos = HeaderSize
      check err.readUint(pos) == shell
      check err.readUint(pos) == 4

  test "commit size limits together and reject inconsistent bounds":
    withSeatOutput(display, path, 240, 180, true):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 120, SeatPointer, 100)
      peer.request(toplevel, 8, [80'u32, 50])
      peer.request(toplevel, 7, [70'u32, 0])
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(toplevel, 7, [100'u32, 0])
      peer.request(core, 6)
      peer.exchange(display)
      check peer.peekHeader().isNone
      peer.request(toplevel, 7, [70'u32, 0])
      peer.request(core, 6)
      peer.exchange(display)
      let err = peer.event(1, 0)
      var pos = HeaderSize
      check err.readUint(pos) == toplevel
      check err.readUint(pos) == 2

proc expectOutputMode(
    peer: Transport, outputId, width, height, refreshMilliHz: uint32
) {.lameRaises.} =
  let mode = peer.event(outputId, 1)
  var pos = HeaderSize
  check mode.readUint(pos) == 3
  check mode.readUint(pos) == width
  check mode.readUint(pos) == height
  check mode.readUint(pos) == refreshMilliHz
  discard peer.event(outputId, 2)

proc activationToken(
    peer: Transport, display: DisplayServer, serial: uint32
): string {.lameRaises.} =
  peer.request(14, 1, [15'u32]) # xdg_activation_v1.get_activation_token
  peer.request(15, 0, [serial, seatId])
  peer.request(15, 2, [core])
  peer.request(15, 3) # commit
  peer.exchange(display)
  let done = peer.event(15, 0)
  var pos = HeaderSize
  result = done.readString(pos)
  peer.request(15, 4)
  peer.exchange(display)
  discard peer.event(1, 1)

proc requestActivation(peer: Transport, token: string) {.lameRaises.} =
  var request = initWireMessage(14, 2)
  request.addString(token)
  request.addUint(core)
  request.finishMessage()
  peer.enqueue(request.bytes)

suite "Wayland application activation":
  test "a focused client can transfer focus with a single-use token":
    withSeatOutput(display, path, 240, 180, true):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      const red = 0xffff0000'u32
      const blue = 0xff0000ff'u32
      lower.mapWindow(display, 80, SeatPointer, 75, red, bindActivation = true)
      upper.mapWindow(display, 60, SeatPointer, 45, blue, bindActivation = true)
      display.sendInput(point(pointerEnter, 60, 42))
      display.click(1)
      display.click(0)
      upper.receive(display)
      discard upper.event(pointerId, 0)
      let button = upper.event(pointerId, 3)
      var pos = HeaderSize
      let serial = button.readUint(pos)
      discard upper.event(pointerId, 3)

      let rejected = lower.activationToken(display, serial)
      check rejected.len == 32
      lower.requestActivation(rejected)
      lower.exchange(display)
      check display.pixel(60, 42) == blue

      let token = upper.activationToken(display, serial)
      check token.len == 32 and token != rejected
      lower.requestActivation(token)
      lower.exchange(display)
      check display.pixel(60, 42) == red

      upper.requestActivation(token)
      upper.exchange(display)
      check display.pixel(60, 42) == red

suite "Wayland shortcut inhibition":
  test "forward Alt+Tab to the focused surface and retain Alt+Shift+Tab":
    withSeatOutput(display, path, 240, 180, true):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      const red = 0xffff0000'u32
      const blue = 0xff0000ff'u32
      lower.mapWindow(display, 80, caps, 75, red)
      upper.mapWindow(display, 60, caps, 45, blue, bindShortcutInhibit = true)
      display.installKeymap()
      display.sendInput(InputEvent(kind: keyboardEnter))
      upper.receive(display)
      upper.readKeymap()
      discard upper.expectConfigure(0, 0, [4'u32])
      discard upper.event(keyboardId, 1)
      discard upper.event(keyboardId, 4)

      upper.request(15, 1, [16'u32, core, seatId])
      upper.exchange(display)
      upper.receive(display)
      discard upper.event(16, 0)
      display.sendInput(InputEvent(kind: keyboardKey, code: 56, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 15, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 15, state: 0))
      upper.receive(display)
      discard upper.event(keyboardId, 3)
      let tab = upper.event(keyboardId, 3)
      var pos = HeaderSize + 8
      check tab.readUint(pos) == 15
      check tab.readUint(pos) == 1
      discard upper.event(keyboardId, 3)
      check display.pixel(60, 42) == blue

      display.sendInput(InputEvent(kind: keyboardKey, code: 42, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 15, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 15, state: 0))
      display.sendInput(InputEvent(kind: keyboardKey, code: 42, state: 0))
      display.sendInput(InputEvent(kind: keyboardKey, code: 56, state: 0))
      check display.pixel(60, 42) == red

suite "Wayland relative pointer":
  test "deliver raw and accelerated deltas exclusively to the pointer focus":
    withSeatOutput(display, path, 240, 180, true):
      display.enableRelativePointer()
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(
        display, 120, SeatPointer, 100, seatVersion = 5, bindRelativePointer = true
      )
      upper.mapWindow(
        display, 120, SeatPointer, 100, seatVersion = 5, bindRelativePointer = true
      )
      display.sendInput(point(pointerEnter, 60, 42))
      upper.receive(display)
      discard upper.event(pointerId, 0)
      discard upper.event(pointerId, 5)

      let motion = InputEvent(
        kind: pointerRelativeMotion,
        motionUsec: 0x1234_5678_89ab_cdef'u64,
        dx: WireFixed(1024),
        dy: WireFixed(-512),
        dxUnaccel: WireFixed(512),
        dyUnaccel: WireFixed(-256),
      )
      display.sendInput(motion)
      lower.receive(display)
      check lower.peekHeader().isNone
      upper.receive(display)
      let delta = upper.event(15, 0)
      var pos = HeaderSize
      check delta.readUint(pos) == 0x1234_5678'u32
      check delta.readUint(pos) == 0x89ab_cdef'u32
      check delta.readUint(pos) == 1024
      check cast[int32](delta.readUint(pos)) == -512
      check delta.readUint(pos) == 512
      check cast[int32](delta.readUint(pos)) == -256
      check upper.peekHeader().isNone

      upper.request(pointerId, 1)
      upper.exchange(display)
      discard upper.event(1, 1)
      display.sendInput(motion)
      upper.receive(display)
      check upper.peekHeader().isNone

suite "Wayland pointer constraints":
  test "a lock holds coordinates, hides the cursor and keeps raw relative and button input":
    withSeat(display, path):
      display.enableRelativePointer()
      display.enablePointerConstraints()
      var theme = default(CursorTheme)
      theme[0] =
        CursorImage(frame: ShmFrame(width: 1, height: 1, pixels: @[0xffffffff'u32]))
      display.setCursorTheme(theme)
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(
        display,
        7,
        SeatPointer,
        7,
        bindRelativePointer = true,
        bindPointerConstraints = true,
      )
      const lock = 18'u32
      peer.request(compositor, 1, [17'u32])
      peer.request(17, 1, [1'u32, 1, 6, 6])
      peer.request(16, 1, [lock, core, pointerId, 17, 2])
      peer.exchange(display)
      check peer.peekHeader().isNone
      display.sendInput(point(pointerEnter, 0, 0))
      peer.receive(display)
      discard peer.event(pointerId, 0)
      check peer.peekHeader().isNone
      check display.pointerState().visible
      check display.composeCursor().frame.pixels == @[0xffffffff'u32]
      display.sendInput(point(pointerMotion, 2, 2))
      peer.receive(display)
      discard peer.event(lock, 0)
      check not display.pointerState().visible
      check display.composeCursor().frame.pixels.len == 0
      display.sendInput(point(pointerMotion, 7, 7))
      display.sendInput InputEvent(
        kind: pointerRelativeMotion,
        motionUsec: 1123,
        dx: WireFixed(1200),
        dy: WireFixed(800),
        dxUnaccel: WireFixed(500),
        dyUnaccel: WireFixed(250),
      )
      display.click(1)
      display.click(0)
      peer.receive(display)
      let delta = peer.event(15, 0)
      var pos = HeaderSize + 4
      check delta.readUint(pos) == 1123
      check delta.readUint(pos) == 1200
      check delta.readUint(pos) == 800
      check delta.readUint(pos) == 500
      check delta.readUint(pos) == 250
      discard peer.event(pointerId, 3)
      discard peer.event(pointerId, 3)
      check peer.peekHeader().isNone
      check int32(display.pointerState().x) == 2 * 256
      check int32(display.pointerState().y) == 2 * 256

      peer.request(lock, 1, [768'u32, 1024])
      peer.request(core, 6)
      peer.request(lock, 1, [1280'u32, 1536]) # pending hint must be ignored
      peer.request(lock, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      check peer.peekHeader().isNone
      let cursor = display.pointerState()
      check cursor.visible
      check int32(cursor.x) == 3 * 256
      check int32(cursor.y) == 4 * 256
      let overlay = display.composeCursor()
      check overlay.x == 3 and overlay.y == 4
      check overlay.frame.pixels == @[0xffffffff'u32]

  test "confinement intersects the input region and cannot skip a subtracted hole":
    withSeat(display, path):
      display.enableRelativePointer()
      display.enablePointerConstraints()
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(
        display,
        8,
        SeatPointer,
        8,
        bindRelativePointer = true,
        bindPointerConstraints = true,
      )
      const confine = 19'u32
      peer.request(compositor, 1, [17'u32])
      peer.request(17, 1, [1'u32, 1, 6, 6])
      peer.request(17, 2, [3'u32, 1, 1, 6])
      peer.request(compositor, 1, [18'u32])
      peer.request(18, 1, [0'u32, 0, 8, 4])
      peer.request(core, 5, [18'u32])
      peer.request(core, 6)
      peer.request(16, 2, [confine, core, pointerId, 17, 2])
      peer.request(17, 1, [0'u32, 0, 8, 8]) # modifier holds the earlier snapshot
      peer.exchange(display)
      display.sendInput(point(pointerEnter, 2, 2))
      peer.receive(display)
      discard peer.event(pointerId, 0)
      discard peer.event(confine, 0)
      display.sendInput(point(pointerMotion, 5, 6))
      peer.receive(display)
      let clipped = peer.event(pointerId, 2)
      var pos = HeaderSize + 4
      check clipped.readUint(pos) == 767
      check clipped.readUint(pos) == 1023
      check display.pointerState().visible

      display.sendInput(point(pointerMotion, 0, 0))
      peer.receive(display)
      discard peer.event(pointerId, 2)
      check int32(display.pointerState().x) == 256
      check int32(display.pointerState().y) == 256
      peer.request(compositor, 1, [20'u32])
      peer.request(20, 1, [1'u32, 1, 1, 1])
      peer.request(confine, 1, [20'u32])
      peer.exchange(display)
      display.sendInput(point(pointerMotion, 2, 2))
      peer.receive(display)
      discard peer.event(pointerId, 2)
      check int32(display.pointerState().x) == 512
      peer.request(core, 6)
      peer.exchange(display)
      discard peer.event(confine, 1)
      display.sendInput(point(pointerMotion, 1, 1))
      peer.receive(display)
      discard peer.event(confine, 0)
      discard peer.event(pointerId, 2)
      display.sendInput(point(pointerMotion, 4, 3))
      peer.receive(display)
      discard peer.event(pointerId, 2)
      check int32(display.pointerState().x) == 2 * 256 - 1
      check int32(display.pointerState().y) == 2 * 256 - 1

  test "one-shot constraints expire on focus loss and persistent locks recover after device loss":
    withSeat(display, path):
      display.enableRelativePointer()
      display.enablePointerConstraints()
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(
        display,
        8,
        SeatPointer,
        8,
        bindRelativePointer = true,
        bindPointerConstraints = true,
      )
      const oneShot = 17'u32
      const persistent = 18'u32
      peer.request(16, 1, [oneShot, core, pointerId, 0, 1])
      peer.exchange(display)
      display.sendInput(point(pointerEnter, 2, 2))
      peer.receive(display)
      discard peer.event(pointerId, 0)
      discard peer.event(oneShot, 0)
      display.sendInput(InputEvent(kind: pointerLeave))
      peer.receive(display)
      discard peer.event(oneShot, 1)
      discard peer.event(pointerId, 1)
      display.sendInput(point(pointerEnter, 2, 2))
      peer.receive(display)
      discard peer.event(pointerId, 0)
      check peer.peekHeader().isNone
      check display.pointerState().visible

      peer.request(16, 1, [persistent, core, pointerId, 0, 2])
      peer.request(oneShot, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      discard peer.event(persistent, 0)
      display.sendInput(InputEvent(kind: seatCapabilities))
      peer.receive(display)
      discard peer.event(persistent, 1)
      discard peer.event(pointerId, 1)
      discard peer.event(seatId, 0)
      check not display.pointerState().visible
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      peer.receive(display)
      discard peer.event(seatId, 0)
      peer.request(seatId, 0, [19'u32])
      peer.exchange(display)
      display.sendInput(point(pointerEnter, 2, 2))
      peer.receive(display)
      discard peer.event(19, 0)
      discard peer.event(persistent, 0)
      check not display.pointerState().visible

  test "a synchronized subsurface applies its lock hint on the parent commit":
    withSeat(display, path):
      display.enableRelativePointer()
      display.enablePointerConstraints()
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(
        display,
        3,
        SeatPointer,
        3,
        bindSubcompositor = true,
        bindRelativePointer = true,
        bindPointerConstraints = true,
      )
      const child = 17'u32
      const childRole = 18'u32
      const lock = 19'u32
      peer.request(compositor, 0, [child])
      peer.request(subcompositorId, 1, [childRole, child, core])
      peer.request(childRole, 1, [2'u32, 2])
      peer.request(child, 1, [buffer, 0, 0])
      peer.request(child, 6)
      peer.request(core, 6)
      peer.request(16, 1, [lock, child, pointerId, 0, 2])
      peer.exchange(display)
      discard peer.event(buffer, 0)
      display.sendInput(point(pointerEnter, 3, 3))
      peer.receive(display)
      let enter = peer.event(pointerId, 0)
      var pos = HeaderSize + 4
      check enter.readUint(pos) == child
      discard peer.event(lock, 0)

      peer.request(lock, 1, [256'u32, 512])
      peer.request(child, 6)
      peer.request(core, 6)
      peer.request(lock, 1, [512'u32, 256])
      peer.request(child, 6)
      peer.request(lock, 0)
      peer.exchange(display)
      discard peer.event(1, 1)
      let cursor = display.pointerState()
      check cursor.visible
      check int32(cursor.x) == 3 * 256
      check int32(cursor.y) == 4 * 256

  test "a surface cannot have two constraints for different pointer objects of the seat":
    withSeat(display, path):
      display.enableRelativePointer()
      display.enablePointerConstraints()
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(
        display,
        8,
        SeatPointer,
        8,
        bindRelativePointer = true,
        bindPointerConstraints = true,
      )
      peer.request(seatId, 0, [17'u32])
      peer.request(16, 1, [18'u32, core, pointerId, 0, 1])
      peer.request(16, 2, [19'u32, core, 17, 0, 2])
      peer.exchange(display)
      let error = peer.event(1, 0)
      var pos = HeaderSize
      check error.readUint(pos) == 16
      check error.readUint(pos) == 1

proc takeTextEvent(peer: Transport, opcode: uint16): seq[byte] {.lameRaises.} =
  while peer.peekHeader().isSome:
    let header = peer.peekHeader().get()
    let bytes = peer.event(header.objectId, header.opcode)
    if header.objectId == 16 and header.opcode == opcode:
      return bytes
  failWire("expected text-input event " & $opcode)

proc setSurrounding(
    peer: Transport, text: string, cursor, anchor: uint32
) {.lameRaises.} =
  var msg = initWireMessage(16, 3)
  msg.addString(text)
  msg.addUint(cursor)
  msg.addUint(anchor)
  msg.finishMessage()
  peer.enqueue(msg.bytes)

suite "Wayland text input forwarding":
  test "atomically tracks field state and isolates upstream edits across downstream focus":
    withSeatOutput(display, path, 240, 180, true):
      display.setTextInputAvailable(true)
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 120, caps, 100, bindTextInput = true)
      upper.mapWindow(display, 120, caps, 100, bindTextInput = true)
      upper.request(16, 1)
      upper.setSurrounding("unfocused", 9, 9)
      upper.request(16, 7)
      upper.exchange(display)
      check display.textInputUpdate().generation == 0
      display.installKeymap()
      lower.receive(display)
      lower.readKeymap()
      upper.receive(display)
      upper.readKeymap()
      display.sendInput(point(pointerEnter, 10, 10))
      display.sendInput(InputEvent(kind: keyboardEnter))
      lower.receive(display)
      var pos = HeaderSize
      check lower.takeTextEvent(0).readUint(pos) == core
      lower.request(16, 1)
      lower.setSurrounding("éx", 2, 3)
      lower.request(16, 4, [1'u32])
      lower.request(16, 5, [3'u32, 1])
      lower.request(16, 6, [4'u32, 6, 2, 14])
      lower.exchange(display)
      check display.textInputUpdate().generation == 0
      lower.request(16, 7)
      lower.exchange(display)
      let prior = display.textInputUpdate()
      check prior.generation != 0
      check prior.serial == 1
      check prior.fields.surrounding.get().text == "éx"
      check prior.fields.surrounding.get().cursor == 2
      check prior.fields.surrounding.get().anchor == 3
      check prior.fields.content.get().hint == 3
      check prior.fields.changeCause == 1
      check prior.fields.rectangle.get().x == 4
      check prior.fields.rectangle.get().y == 6
      lower.setSurrounding("éx", 1, 3) # byte offset inside a codepoint
      lower.request(16, 7)
      lower.exchange(display)
      check display.textInputUpdate().fields.surrounding.get().cursor == 2
      check display.textInputUpdate().fields.changeCause == 0

      display.sendTextInput(
        TextInputBatch(
          generation: prior.generation,
          serial: prior.serial,
          hasDelete: true,
          beforeLength: 2,
          hasCommit: true,
          committed: some("猫"),
          hasPreedit: true,
          preedit: some("é"),
          cursorBegin: 2,
          cursorEnd: 2,
        )
      )
      lower.receive(display)
      pos = HeaderSize
      check lower.takeTextEvent(4).readUint(pos) == 2
      pos = HeaderSize
      check lower.takeTextEvent(3).readNullableString(pos).get() == "猫"
      pos = HeaderSize
      check lower.takeTextEvent(2).readNullableString(pos).get() == "é"
      pos = HeaderSize
      check lower.takeTextEvent(5).readUint(pos) == 1

      display.sendInput(point(pointerMotion, 145, 80))
      display.click(1)
      display.click(0)
      lower.receive(display)
      pos = HeaderSize
      check lower.takeTextEvent(1).readUint(pos) == core
      upper.receive(display)
      pos = HeaderSize
      check upper.takeTextEvent(0).readUint(pos) == core
      check display.textInputUpdate().generation == 0
      upper.request(16, 1)
      upper.request(16, 6, [4'u32, 6, 2, 14])
      upper.request(16, 7)
      upper.exchange(display)
      let current = display.textInputUpdate()
      check current.serial == 2
      check current.generation != prior.generation
      check current.fields.surrounding.isNone
      check current.fields.rectangle.get().x == 52
      check current.fields.rectangle.get().y == 38
      let scaled = current.fields.rectangle.get().scaleRectangle(240, 180, 480, 360)
      check scaled.x == 104 and scaled.y == 76 and scaled.width == 4 and
        scaled.height == 28
      discard upper.seatEvents()
      discard lower.seatEvents()
      display.sendTextInput(
        TextInputBatch(
          generation: prior.generation,
          serial: 2,
          hasCommit: true,
          committed: some("stale"),
        )
      )
      lower.receive(display)
      upper.receive(display)
      check lower.peekHeader().isNone
      check upper.peekHeader().isNone
      display.sendTextInput(
        TextInputBatch(
          generation: current.generation,
          serial: 2,
          hasCommit: true,
          committed: some("fresh"),
        )
      )
      upper.receive(display)
      pos = HeaderSize
      check upper.takeTextEvent(3).readNullableString(pos).get() == "fresh"
      pos = HeaderSize
      check upper.takeTextEvent(5).readUint(pos) == 2

      upper.request(16, 2)
      upper.exchange(display)
      check display.textInputUpdate().generation == current.generation
      upper.request(16, 7)
      upper.exchange(display)
      check display.textInputUpdate().generation == 0
      display.setTextInputAvailable(false)
      upper.receive(display)
      pos = HeaderSize
      check upper.takeTextEvent(1).readUint(pos) == core
      display.setTextInputAvailable(true)
      upper.receive(display)
      pos = HeaderSize
      check upper.takeTextEvent(0).readUint(pos) == core

  test "removed host focus invalidates pending serials without renumbering later commits":
    var serials = TextInputSerials()
    var batch = TextInputBatch()
    serials.record(TextInputUpdate(generation: 44, serial: 7))
    serials.record(TextInputUpdate(generation: 44, serial: 9))
    check serials.resolve(1, batch)
    check batch.generation == 44 and batch.serial == 7
    check serials.resolve(2, batch)
    check batch.serial == 9
    serials.forgetPending()
    check not serials.resolve(2, batch)
    serials.record(TextInputUpdate(generation: 45, serial: 8))
    check serials.resolve(3, batch)
    check batch.generation == 45 and batch.serial == 8
    for i in 0 ..< 64:
      serials.record(TextInputUpdate(generation: 45, serial: uint32(i)))
    check not serials.resolve(3, batch)
    check serials.resolve(67, batch)
    check batch.serial == 63

suite "live output mode":
  test "update a bound output in place and keep mapped buffers and frame callbacks":
    withSeatOutput(display, path, 240, 180, true):
      const red = 0xffff0000'u32
      const blue = 0xff0000ff'u32
      const outputId = keyboardId
      const frameId = 15'u32
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 120, SeatPointer, 100, red)
      upper.mapWindow(display, 120, SeatPointer, 100, blue, outputId)

      discard upper.event(outputId, 0)
      let scale = upper.event(outputId, 3)
      var pos = HeaderSize
      check scale.readUint(pos) == 1
      upper.expectOutputMode(outputId, 240, 180, 60_000)
      let entered = upper.event(core, 0)
      pos = HeaderSize
      check entered.readUint(pos) == outputId
      check display.pixel(48, 32) == blue

      upper.request(core, 3, [frameId])
      upper.request(core, 6)
      upper.exchange(display)
      check upper.peekHeader().isNone
      display.setOutputMode(64, 48, 59_940)
      upper.receive(display)
      upper.expectOutputMode(outputId, 64, 48, 59_940)
      let resized = display.compose()
      check resized.width == 64 and resized.height == 48
      check resized.pixels[23 * 64 + 31] == red
      check resized.pixels[24 * 64 + 32] == blue
      check display.clientCount == 2

      display.setOutputMode(64, 48, 59_940)
      upper.receive(display)
      check upper.peekHeader().isNone
      display.repaint(625)
      discard upper.readAvailable()
      let complete = upper.event(frameId, 0)
      pos = HeaderSize
      check complete.readUint(pos) == 625
      discard upper.event(1, 1)

      upper.request(core, 1, [0'u32, 0, 0])
      upper.request(core, 6)
      upper.exchange(display)
      let left = upper.event(core, 1)
      pos = HeaderSize
      check left.readUint(pos) == outputId

suite "seat capability recovery":
  test "retire v5 pointer objects after capability loss and focus a replacement":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 6, SeatPointer, seatVersion = 5)
      display.sendInput(location(pointerEnter, 1))
      peer.receive(display)
      peer.expectEnter(1)
      discard peer.event(pointerId, 5)

      display.sendInput(InputEvent(kind: seatCapabilities))
      peer.receive(display)
      discard peer.event(pointerId, 1)
      discard peer.event(pointerId, 5)
      let paused = peer.event(seatId, 0)
      var pos = HeaderSize
      check paused.readUint(pos) == 0

      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      display.sendInput(location(pointerEnter, 2))
      peer.receive(display)
      let resumed = peer.event(seatId, 0)
      pos = HeaderSize
      check resumed.readUint(pos) == SeatPointer
      check peer.peekHeader().isNone

      peer.request(pointerId, 1)
      peer.request(seatId, 0, [keyboardId])
      peer.exchange(display)
      let deleted = peer.event(1, 1)
      pos = HeaderSize
      check deleted.readUint(pos) == pointerId
      discard peer.event(keyboardId, 0)
      discard peer.event(keyboardId, 5)
      peer.request(seatId, 3)
      peer.exchange(display)
      discard peer.event(1, 1)
      display.sendInput(location(pointerMotion, 3))
      peer.receive(display)
      discard peer.event(keyboardId, 2)
      discard peer.event(keyboardId, 5)

const
  plainText = "text/plain"
  utf8Text = "text/plain;charset=utf-8"
  clipboardCaps = SeatPointer or SeatKeyboard

proc mimeRequest(
    peer: Transport, id: uint32, opcode: uint16, mime: string, fds: openArray[cint] = []
) {.lameRaises.} =
  var msg = initWireMessage(id, opcode)
  msg.addString(mime)
  msg.finishMessage()
  peer.enqueue(msg.bytes, fds)

proc expectWord(peer: Transport, id: uint32, opcode: uint16): uint32 {.lameRaises.} =
  let event = peer.event(id, opcode)
  var pos = HeaderSize
  event.readUint(pos)

proc expectSelection(peer: Transport, types: openArray[string]): uint32 {.lameRaises.} =
  result = peer.expectWord(dataDeviceId, 0)
  check result >= 0xff00_0000'u32
  for mime in types:
    let event = peer.event(result, 0)
    var pos = HeaderSize
    check event.readString(pos) == mime
  check peer.expectWord(dataDeviceId, 5) == result

proc makeSource(peer: Transport, types: openArray[string]) {.lameRaises.} =
  peer.request(managerId, 0, [sourceId])
  for mime in types:
    peer.mimeRequest(sourceId, 0, mime)

proc requestPaste(
    peer: Transport,
    display: DisplayServer,
    offer: uint32,
    mime: string,
    receiveOpcode = 1'u16,
): cint {.lameRaises.} =
  var pipe = default(array[2, cint])
  check posix.pipe(pipe) == 0
  check fcntl(pipe[0], F_SETFL, fcntl(pipe[0], F_GETFL) or O_NONBLOCK) == 0
  result = -1
  defer:
    if result < 0:
      discard posix.close(pipe[0])
    discard posix.close(pipe[1])
  peer.mimeRequest(offer, receiveOpcode, mime, [pipe[1]])
  peer.exchange(display)
  result = pipe[0]

proc expectPaste(
    source, target: Transport,
    display: DisplayServer,
    offer: uint32,
    mime, payload: string,
    sourceObject = sourceId,
    receiveOpcode = 1'u16,
    sendOpcode = 1'u16,
) {.lameRaises.} =
  let reader = target.requestPaste(display, offer, mime, receiveOpcode)
  defer:
    discard posix.close(reader)
  source.receive(display)
  let packet = source.popMessage(1).get()
  defer:
    packet.closeFds()
  let h = packet.bytes.peekHeader().get()
  check h.objectId == sourceObject and h.opcode == sendOpcode
  var pos = HeaderSize
  check packet.bytes.readString(pos) == mime
  var outgoing = default(array[64, char])
  require payload.len <= outgoing.len
  for i in 0 ..< payload.len:
    outgoing[i] = payload[i]
  check posix.write(packet.fds()[0], addr outgoing[0], payload.len) == payload.len
  packet.closeFds()
  var received = default(array[64, char])
  check posix.read(reader, addr received[0], received.len) == payload.len
  check received == outgoing
  check posix.read(reader, addr received[0], 1) == 0

proc expectRejectedPaste(
    source, target: Transport,
    display: DisplayServer,
    offer: uint32,
    mime: string,
    receiveOpcode = 1'u16,
) {.lameRaises.} =
  let reader = target.requestPaste(display, offer, mime, receiveOpcode)
  defer:
    discard posix.close(reader)
  source.receive(display)
  check source.peekHeader().isNone
  var received = '\0'
  check posix.read(reader, addr received, 1) == 0

proc focusClipboard(
    previous, current: Transport, display: DisplayServer, x: int32, mime: string
): uint32 {.lameRaises.} =
  display.sendInput(location(pointerMotion, x))
  display.click(1)
  display.click(0)
  previous.receive(display)
  discard previous.event(pointerId, 1)
  discard previous.event(keyboardId, 2)
  check previous.peekHeader().isNone
  current.receive(display)
  current.expectEnter(uint32(x))
  if mime == plainText:
    result = current.expectSelection([plainText, utf8Text])
  else:
    result = current.expectSelection([mime])
  discard current.event(keyboardId, 1)
  discard current.event(keyboardId, 4)
  discard current.event(pointerId, 3)
  discard current.event(pointerId, 3)
  check current.peekHeader().isNone

suite "Wayland clipboard":
  test "transfer MIME data both ways and reject serials and offers from outside focus":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, clipboardCaps, clipboardVersion = 1)
      upper.mapWindow(display, 2, clipboardCaps, clipboardVersion = 3)
      display.installKeymap()
      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      display.sendInput(InputEvent(kind: keyboardKey, code: 46, state: 1))
      display.sendInput(InputEvent(kind: keyboardKey, code: 46, state: 0))
      lower.receive(display)
      lower.readKeymap()
      check lower.peekHeader().isNone
      upper.receive(display)
      upper.readKeymap()
      upper.expectEnter(1)
      check upper.expectWord(dataDeviceId, 5) == 0
      discard upper.event(keyboardId, 1)
      discard upper.event(keyboardId, 4)
      discard upper.event(keyboardId, 3)
      let release = upper.expectWord(keyboardId, 3)

      lower.makeSource([utf8Text])
      lower.request(dataDeviceId, 1, [sourceId, release])
      lower.exchange(display)
      check lower.peekHeader().isNone
      check upper.peekHeader().isNone

      upper.makeSource([plainText, utf8Text, plainText])
      upper.request(dataDeviceId, 1, [sourceId, release + 100])
      upper.exchange(display)
      check upper.peekHeader().isNone
      upper.request(dataDeviceId, 1, [sourceId, release])
      upper.exchange(display)
      let firstOffer = upper.expectSelection([plainText, utf8Text])
      let lowerOffer = focusClipboard(upper, lower, display, 4, plainText)
      expectRejectedPaste(upper, upper, display, firstOffer, utf8Text)
      expectRejectedPaste(upper, lower, display, lowerOffer, "image/png")
      expectPaste(upper, lower, display, lowerOffer, utf8Text, "from upper")

      upper.request(firstOffer, 2) # server-created IDs do not emit delete_id
      upper.exchange(display)
      check upper.peekHeader().isNone
      display.sendInput(InputEvent(kind: keyboardModifiers, depressed: 1))
      lower.receive(display)
      let modifiers = lower.expectWord(keyboardId, 4)
      lower.request(dataDeviceId, 1, [sourceId, modifiers])
      lower.exchange(display)
      discard lower.expectSelection([utf8Text])
      upper.receive(display)
      discard upper.event(sourceId, 2)
      let reverse = focusClipboard(lower, upper, display, 1, utf8Text)
      check reverse == firstOffer # the name can be reused after destruction
      expectPaste(lower, upper, display, reverse, utf8Text, "from lower")

      lower.request(sourceId, 1)
      lower.exchange(display)
      check lower.expectWord(1, 1) == sourceId
      upper.receive(display)
      check upper.expectWord(dataDeviceId, 5) == 0
      expectRejectedPaste(lower, upper, display, reverse, utf8Text)

  test "renew clipboard offers after a capability loss and clear a disconnected source":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, clipboardCaps, clipboardVersion = 3)
      upper.mapWindow(display, 2, clipboardCaps, clipboardVersion = 3)
      display.installKeymap()
      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      lower.receive(display)
      lower.readKeymap()
      upper.receive(display)
      upper.readKeymap()
      upper.expectEnter(1)
      check upper.expectWord(dataDeviceId, 5) == 0
      let serial = upper.expectWord(keyboardId, 1)
      discard upper.event(keyboardId, 4)
      upper.makeSource([utf8Text])
      upper.request(dataDeviceId, 1, [sourceId, serial])
      upper.exchange(display)
      discard upper.expectSelection([utf8Text])

      let dragSource = sourceId + 1
      display.click(1)
      upper.receive(display)
      let dragSerial = upper.expectWord(pointerId, 3)
      upper.request(managerId, 0, [dragSource])
      upper.request(dragSource, 2, [1'u32])
      upper.request(dataDeviceId, 0, [dragSource, core, 0'u32, dragSerial])
      upper.exchange(display)
      discard upper.event(pointerId, 1)
      let dragOffer = upper.expectWord(dataDeviceId, 0)
      check upper.expectWord(dragOffer, 1) == 1
      discard upper.event(dataDeviceId, 1)
      display.sendInput(location(pointerMotion, 7))
      upper.receive(display)
      discard upper.event(dataDeviceId, 2)
      display.click(0)
      display.sendInput(location(pointerMotion, 1))
      upper.receive(display)
      discard upper.event(dragSource, 2)
      upper.expectEnter(1)
      let original = focusClipboard(upper, lower, display, 4, utf8Text)

      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      lower.receive(display)
      discard lower.event(keyboardId, 2)
      check lower.expectWord(seatId, 0) == SeatPointer
      upper.receive(display)
      check upper.expectWord(seatId, 0) == SeatPointer
      expectRejectedPaste(upper, lower, display, original, utf8Text)
      lower.request(dataDeviceId, 2)
      lower.exchange(display)
      check lower.expectWord(1, 1) == dataDeviceId

      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      lower.receive(display)
      check lower.expectWord(seatId, 0) == clipboardCaps
      upper.receive(display)
      check upper.expectWord(seatId, 0) == clipboardCaps
      lower.request(seatId, 1, [sourceId]) # the application recreates its keyboard
      lower.request(managerId, 1, [dataDeviceId, seatId])
      lower.exchange(display)
      check lower.peekHeader().isNone
      display.installKeymap()
      display.sendInput(InputEvent(kind: keyboardEnter))
      lower.receive(display)
      let keymap = lower.popMessage(1).get()
      check keymap.bytes.peekHeader().get().objectId == sourceId
      keymap.closeFds()
      let renewed = lower.expectSelection([utf8Text])
      check renewed != original
      discard lower.event(sourceId, 1)
      discard lower.event(sourceId, 4)
      expectPaste(upper, lower, display, renewed, utf8Text, "kept across seat loss")

      upper.close()
      lower.receive(display)
      lower.receive(display)
      check lower.expectWord(dataDeviceId, 5) == 0

proc expectPrimarySelection(
    peer: Transport, types: openArray[string], device = primaryDeviceId
): uint32 {.lameRaises.} =
  result = peer.expectWord(device, 0)
  check result >= 0xff00_0000'u32
  for mime in types:
    let event = peer.event(result, 0)
    var pos = HeaderSize
    check event.readString(pos) == mime
  check peer.expectWord(device, 1) == result

proc makePrimarySource(peer: Transport, types: openArray[string]) {.lameRaises.} =
  peer.request(primaryManagerId, 0, [primarySourceId])
  for mime in types:
    peer.mimeRequest(primarySourceId, 0, mime)

suite "Wayland primary selection":
  test "offer selected text on focus and transfer it independently of the clipboard":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(
        display, 6, clipboardCaps, clipboardVersion = 3, bindPrimarySelection = true
      )
      upper.mapWindow(
        display, 2, clipboardCaps, clipboardVersion = 3, bindPrimarySelection = true
      )
      display.installKeymap()
      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      display.click(1)
      display.click(0)
      lower.receive(display)
      lower.readKeymap()
      upper.receive(display)
      upper.readKeymap()
      upper.expectEnter(1)
      check upper.expectWord(dataDeviceId, 5) == 0
      check upper.expectWord(primaryDeviceId, 1) == 0
      discard upper.event(keyboardId, 1)
      discard upper.event(keyboardId, 4)
      discard upper.event(pointerId, 3)
      let selected = upper.expectWord(pointerId, 3)

      lower.makePrimarySource([utf8Text])
      lower.request(primaryDeviceId, 0, [primarySourceId, selected])
      lower.exchange(display)
      check lower.peekHeader().isNone

      upper.makePrimarySource([plainText, utf8Text, plainText])
      upper.request(primaryDeviceId, 0, [primarySourceId, selected + 100])
      upper.exchange(display)
      check upper.peekHeader().isNone
      upper.request(primaryDeviceId, 0, [primarySourceId, selected])
      upper.exchange(display)
      let original = upper.expectPrimarySelection([plainText, utf8Text])

      let clipboardSource = primarySourceId + 1
      upper.request(managerId, 0, [clipboardSource])
      upper.mimeRequest(clipboardSource, 0, utf8Text)
      upper.request(dataDeviceId, 1, [clipboardSource, selected])
      upper.exchange(display)
      discard upper.expectSelection([utf8Text])

      display.sendInput(location(pointerMotion, 4))
      display.click(1)
      display.click(0)
      upper.receive(display)
      discard upper.event(pointerId, 1)
      check upper.expectWord(primaryDeviceId, 1) == 0
      discard upper.event(keyboardId, 2)
      lower.receive(display)
      lower.expectEnter(4)
      let clipboard = lower.expectSelection([utf8Text])
      let primary = lower.expectPrimarySelection([plainText, utf8Text])
      discard lower.event(keyboardId, 1)
      discard lower.event(keyboardId, 4)
      let pressed = lower.expectWord(pointerId, 3)
      let released = lower.expectWord(pointerId, 3)
      expectRejectedPaste(upper, upper, display, original, utf8Text, receiveOpcode = 0)
      expectRejectedPaste(
        upper, lower, display, primary, "image/png", receiveOpcode = 0
      )
      expectPaste(
        upper,
        lower,
        display,
        primary,
        utf8Text,
        "selected text",
        sourceObject = primarySourceId,
        receiveOpcode = 0,
        sendOpcode = 0,
      )
      expectPaste(
        upper,
        lower,
        display,
        clipboard,
        utf8Text,
        "explicitly copied",
        sourceObject = clipboardSource,
      )

      lower.request(primaryDeviceId, 0, [primarySourceId, released])
      lower.exchange(display)
      let replaced = lower.expectPrimarySelection([utf8Text])
      upper.receive(display)
      discard upper.event(primarySourceId, 1)
      lower.request(primaryDeviceId, 0, [0'u32, pressed])
      lower.exchange(display)
      check lower.peekHeader().isNone
      expectRejectedPaste(upper, lower, display, primary, utf8Text, receiveOpcode = 0)
      expectPaste(
        lower,
        lower,
        display,
        replaced,
        utf8Text,
        "new selection",
        sourceObject = primarySourceId,
        receiveOpcode = 0,
        sendOpcode = 0,
      )

      lower.request(primaryDeviceId, 0, [0'u32, released])
      lower.exchange(display)
      discard lower.event(primarySourceId, 1)
      check lower.expectWord(primaryDeviceId, 1) == 0
      expectPaste(
        upper,
        lower,
        display,
        clipboard,
        utf8Text,
        "clipboard kept",
        sourceObject = clipboardSource,
      )
      lower.request(primarySourceId, 1)
      lower.request(primaryManagerId, 0, [primarySourceId])
      lower.mimeRequest(primarySourceId, 0, plainText)
      lower.request(primaryDeviceId, 0, [primarySourceId, released])
      lower.exchange(display)
      check lower.expectWord(1, 1) == primarySourceId
      let destroyed = lower.expectPrimarySelection([plainText])
      lower.request(primarySourceId, 1)
      lower.exchange(display)
      check lower.expectWord(1, 1) == primarySourceId
      check lower.expectWord(primaryDeviceId, 1) == 0
      expectRejectedPaste(
        lower, lower, display, destroyed, plainText, receiveOpcode = 0
      )

  test "renew primary offers after focus loss and clear a disconnected source":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(
        display, 6, clipboardCaps, clipboardVersion = 3, bindPrimarySelection = true
      )
      upper.mapWindow(
        display, 2, clipboardCaps, clipboardVersion = 3, bindPrimarySelection = true
      )
      display.installKeymap()
      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      lower.receive(display)
      lower.readKeymap()
      upper.receive(display)
      upper.readKeymap()
      upper.expectEnter(1)
      check upper.expectWord(dataDeviceId, 5) == 0
      check upper.expectWord(primaryDeviceId, 1) == 0
      let serial = upper.expectWord(keyboardId, 1)
      discard upper.event(keyboardId, 4)
      upper.makePrimarySource([utf8Text])
      upper.request(primaryManagerId, 2)
      upper.request(primaryDeviceId, 0, [primarySourceId, serial])
      upper.exchange(display)
      check upper.expectWord(1, 1) == primaryManagerId
      discard upper.expectPrimarySelection([utf8Text])

      display.sendInput(location(pointerMotion, 4))
      display.click(1)
      display.click(0)
      upper.receive(display)
      discard upper.event(pointerId, 1)
      check upper.expectWord(primaryDeviceId, 1) == 0
      discard upper.event(keyboardId, 2)
      lower.receive(display)
      lower.expectEnter(4)
      check lower.expectWord(dataDeviceId, 5) == 0
      let original = lower.expectPrimarySelection([utf8Text])
      discard lower.event(keyboardId, 1)
      discard lower.event(keyboardId, 4)
      discard lower.event(pointerId, 3)
      discard lower.event(pointerId, 3)

      lower.request(primaryDeviceId, 1)
      lower.exchange(display)
      check lower.expectWord(1, 1) == primaryDeviceId
      expectRejectedPaste(upper, lower, display, original, utf8Text, receiveOpcode = 0)
      lower.request(original, 1)
      lower.request(primaryManagerId, 1, [primaryDeviceId, seatId])
      lower.exchange(display)
      let renewed = lower.expectPrimarySelection([utf8Text])
      check renewed == original
      upper.close()
      lower.receive(display)
      lower.receive(display)
      check lower.expectWord(primaryDeviceId, 1) == 0
      let reader = lower.requestPaste(display, renewed, utf8Text, receiveOpcode = 0)
      defer:
        discard posix.close(reader)
      var received = '\0'
      check posix.read(reader, addr received, 1) == 0

const
  controlInterface = "ext_data_control_manager_v1"
  controlManagerId = 3'u32
  controlSeatId = 4'u32
  controlDeviceId = 5'u32
  firstControlSource = 6'u32
  secondControlSource = 7'u32

proc connectClipboardManager(display: DisplayServer): Transport {.lameRaises.} =
  var fds = default(array[2, cint])
  require socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
  display.attachClipboardManager(fds[0])
  newTransport(fds[1])

proc bindClipboardManager(peer: Transport, display: DisplayServer) {.lameRaises.} =
  let globals = peer.discover(display)
  check "ext_session_lock_manager_v1" notin globals
  peer.bindGlobal(
    globals.globalId(controlInterface), controlInterface, controlManagerId
  )
  peer.bindGlobal(globals.globalId("wl_seat"), "wl_seat", controlSeatId)
  peer.request(controlManagerId, 1, [controlDeviceId, controlSeatId])
  peer.exchange(display)
  discard peer.event(controlSeatId, 0)
  check peer.expectWord(controlDeviceId, 1) == 0
  check peer.expectWord(controlDeviceId, 3) == 0

proc expectControlSelection(
    peer: Transport, mime: string, primary = false
): uint32 {.lameRaises.} =
  result = peer.expectWord(controlDeviceId, 0)
  check result >= 0xff00_0000'u32
  let event = peer.event(result, 0)
  var pos = HeaderSize
  check event.readString(pos) == mime
  check peer.expectWord(controlDeviceId, if primary: 3'u16 else: 1'u16) == result

proc expectDisplayError(peer: Transport, id, code: uint32) {.lameRaises.} =
  let event = peer.event(1, 0)
  var pos = HeaderSize
  check event.readUint(pos) == id
  check event.readUint(pos) == code

suite "Wayland privileged clipboard management":
  test "public connections cannot discover or bind data control":
    withSeat(display, path):
      let manager = display.connectClipboardManager()
      defer:
        manager.close()
      let app = connectClient(path)
      defer:
        app.close()
      let protectedName = manager.discover(display).globalId(controlInterface)
      check controlInterface notin app.discover(display)
      app.bindGlobal(protectedName, controlInterface, controlManagerId)
      app.exchange(display)
      app.expectDisplayError(2, 0)

  test "transfer binary selections without focus and provide them after their owner exits":
    withSeat(display, path):
      const binaryMime = "application/octet-stream"
      const binaryPayload = "\x00\xff\x01\x80\x00\x7f"
      const primaryPayload = "primary \xe2\x82\xac"
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let manager = display.connectClipboardManager()
      defer:
        manager.close()
      manager.bindClipboardManager(display)
      let owner = connectClient(path)
      defer:
        owner.close()
      owner.mapWindow(
        display, 6, clipboardCaps, clipboardVersion = 3, bindPrimarySelection = true
      )
      display.installKeymap()
      display.sendInput(location(pointerEnter, 1))
      display.sendInput(InputEvent(kind: keyboardEnter))
      owner.receive(display)
      owner.readKeymap()
      owner.expectEnter(1)
      check owner.expectWord(dataDeviceId, 5) == 0
      check owner.expectWord(primaryDeviceId, 1) == 0
      let serial = owner.expectWord(keyboardId, 1)
      discard owner.event(keyboardId, 4)

      const regularSource = primarySourceId + 1
      owner.makePrimarySource([utf8Text])
      owner.request(managerId, 0, [regularSource])
      owner.mimeRequest(regularSource, 0, binaryMime)
      owner.request(dataDeviceId, 1, [regularSource, serial])
      owner.request(primaryDeviceId, 0, [primarySourceId, serial])
      owner.exchange(display)
      discard owner.expectSelection([binaryMime])
      discard owner.expectPrimarySelection([utf8Text])
      manager.receive(display)
      let oldClipboard = manager.expectControlSelection(binaryMime)
      let oldPrimary = manager.expectControlSelection(utf8Text, primary = true)
      display.sendInput(InputEvent(kind: keyboardLeave))
      owner.receive(display)
      discard owner.event(primaryDeviceId, 1)
      discard owner.event(keyboardId, 2)

      expectRejectedPaste(
        owner, manager, display, oldClipboard, utf8Text, receiveOpcode = 0
      )
      expectPaste(
        owner,
        manager,
        display,
        oldClipboard,
        binaryMime,
        binaryPayload,
        sourceObject = regularSource,
        receiveOpcode = 0,
      )
      expectPaste(
        owner,
        manager,
        display,
        oldPrimary,
        utf8Text,
        primaryPayload,
        sourceObject = primarySourceId,
        receiveOpcode = 0,
        sendOpcode = 0,
      )

      owner.close()
      manager.receive(display)
      manager.receive(display)
      check manager.expectWord(controlDeviceId, 1) == 0
      check manager.expectWord(controlDeviceId, 3) == 0
      let oldReader =
        manager.requestPaste(display, oldClipboard, binaryMime, receiveOpcode = 0)
      var discarded = '\0'
      check posix.read(oldReader, addr discarded, 1) == 0
      discard posix.close(oldReader)
      manager.request(oldClipboard, 1)
      manager.request(oldPrimary, 1)
      manager.request(controlManagerId, 0, [firstControlSource])
      manager.mimeRequest(firstControlSource, 0, binaryMime)
      manager.request(controlManagerId, 0, [secondControlSource])
      manager.mimeRequest(secondControlSource, 0, utf8Text)
      manager.request(controlManagerId, 2)
        # Existing device and sources survive manager teardown.
      manager.request(controlDeviceId, 0, [firstControlSource])
      manager.request(controlDeviceId, 2, [secondControlSource])
      manager.exchange(display)
      check manager.expectWord(1, 1) == controlManagerId
      discard manager.expectControlSelection(binaryMime)
      discard manager.expectControlSelection(utf8Text, primary = true)

      let target = connectClient(path)
      defer:
        target.close()
      target.mapWindow(
        display, 6, clipboardCaps, clipboardVersion = 3, bindPrimarySelection = true
      )
      target.expectEnter(1)
      target.readKeymap()
      display.sendInput(InputEvent(kind: keyboardEnter))
      target.receive(display)
      let clipboard = target.expectSelection([binaryMime])
      let primary = target.expectPrimarySelection([utf8Text])
      let targetSerial = target.expectWord(keyboardId, 1)
      discard target.event(keyboardId, 4)
      expectPaste(
        manager,
        target,
        display,
        clipboard,
        binaryMime,
        binaryPayload,
        sourceObject = firstControlSource,
        sendOpcode = 0,
      )
      expectPaste(
        manager,
        target,
        display,
        primary,
        utf8Text,
        primaryPayload,
        sourceObject = secondControlSource,
        receiveOpcode = 0,
        sendOpcode = 0,
      )

      target.makePrimarySource([utf8Text])
      target.request(primaryDeviceId, 0, [primarySourceId, targetSerial])
      target.exchange(display)
      discard target.expectPrimarySelection([utf8Text])
      manager.receive(display)
      discard manager.event(secondControlSource, 1)
      discard manager.expectControlSelection(utf8Text, primary = true)
      manager.request(firstControlSource, 1)
      manager.exchange(display)
      check manager.expectWord(1, 1) == firstControlSource
      check manager.expectWord(controlDeviceId, 1) == 0
      target.receive(display)
      check target.expectWord(dataDeviceId, 5) == 0

  test "reject source reuse and MIME declarations after installation":
    for reuse in [false, true]:
      withSeat(display, path):
        let manager = display.connectClipboardManager()
        defer:
          manager.close()
        manager.bindClipboardManager(display)
        manager.request(controlManagerId, 0, [firstControlSource])
        manager.mimeRequest(firstControlSource, 0, plainText)
        manager.request(controlDeviceId, 0, [firstControlSource])
        manager.exchange(display)
        discard manager.expectControlSelection(plainText)
        if reuse:
          manager.request(controlDeviceId, 2, [firstControlSource])
        else:
          manager.mimeRequest(firstControlSource, 0, utf8Text)
        manager.exchange(display)
        manager.expectDisplayError(
          if reuse: controlDeviceId else: firstControlSource, 1
        )

  test "suspend outstanding offers during a session lock and advertise fresh offers on unlock":
    withSeat(display, path):
      let manager = display.connectClipboardManager()
      defer:
        manager.close()
      manager.bindClipboardManager(display)
      manager.request(controlManagerId, 0, [firstControlSource])
      manager.mimeRequest(firstControlSource, 0, plainText)
      manager.request(controlDeviceId, 0, [firstControlSource])
      manager.exchange(display)
      let oldOffer = manager.expectControlSelection(plainText)

      var fds = default(array[2, cint])
      require socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
      display.attachSessionLocker(fds[0])
      let locker = newTransport(fds[1])
      defer:
        locker.close()
      const lockInterface = "ext_session_lock_manager_v1"
      let globals = locker.discover(display)
      check controlInterface notin globals
      locker.bindGlobal(globals.globalId(lockInterface), lockInterface, 3)
      locker.request(3, 1, [4'u32])
      locker.exchange(display)
      check display.sessionLocked()
      manager.receive(display)
      check manager.expectWord(controlDeviceId, 1) == 0
      manager.request(controlManagerId, 0, [secondControlSource])
      manager.mimeRequest(secondControlSource, 0, utf8Text)
      manager.request(controlDeviceId, 0, [secondControlSource])
      manager.exchange(display)
      discard manager.event(secondControlSource, 1)
      manager.request(controlDeviceId, 0, [0'u32])
      expectRejectedPaste(
        manager, manager, display, oldOffer, plainText, receiveOpcode = 0
      )

      display.confirmSessionLock(display.sessionLockFrame())
      locker.exchange(display)
      discard locker.event(4, 0)
      locker.request(4, 2)
      locker.exchange(display)
      check not display.sessionLocked()
      manager.receive(display)
      let newOffer = manager.expectControlSelection(plainText)
      check oldOffer != newOffer
      expectRejectedPaste(
        manager, manager, display, oldOffer, plainText, receiveOpcode = 0
      )
      expectPaste(
        manager,
        manager,
        display,
        newOffer,
        plainText,
        "desktop clipboard",
        sourceObject = firstControlSource,
        receiveOpcode = 0,
        sendOpcode = 0,
      )
      manager.request(controlDeviceId, 1)
      manager.exchange(display)
      check manager.expectWord(1, 1) == controlDeviceId
      expectRejectedPaste(
        manager, manager, display, newOffer, plainText, receiveOpcode = 0
      )

suite "Wayland idle inhibition":
  test "inhibit for visible surfaces and retire on destruction or disconnect":
    let dir = createTempDir("lame-idle-", "")
    defer:
      removeDir(dir)
    let path = dir / "display"
    let display = newDisplayServer(
      path,
      96,
      96,
      experimentalXdgShell = true,
      enableInput = true,
      manageWindows = true,
    )
    defer:
      display.close()
    display.setIdleInhibitAvailable(true)
    display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
    let lower = connectClient(path)
    defer:
      lower.close()
    lower.mapWindow(display, 80, SeatPointer, 75, bindIdleInhibit = true)
    check not display.idleInhibited()

    const
      firstInhibitor = 15'u32
      secondInhibitor = 16'u32
    lower.request(idleManagerId, 1, [firstInhibitor, core])
    lower.request(idleManagerId, 1, [secondInhibitor, core])
    lower.request(idleManagerId, 0)
    lower.exchange(display)
    check lower.expectWord(1, 1) == idleManagerId
    check display.idleInhibited()
    lower.request(firstInhibitor, 0)
    lower.exchange(display)
    check lower.expectWord(1, 1) == firstInhibitor
    check display.idleInhibited()

    lower.request(core, 1, [0'u32, 0, 0])
    lower.request(core, 6)
    lower.exchange(display)
    check not display.idleInhibited()
    lower.request(core, 6)
    lower.exchange(display)
    let restored = lower.expectConfigure(0, 0, [])
    lower.request(shell, 4, [restored])
    lower.request(core, 1, [buffer, 0, 0])
    lower.request(core, 6)
    lower.exchange(display)
    discard lower.event(buffer, 0)
    check display.idleInhibited()

    display.setIdleInhibitAvailable(false)
    lower.receive(display)
    let withdrawnName = lower.expectWord(2, 1)
    check not display.idleInhibited()
    const idleInterface = "zwp_idle_inhibit_manager_v1"
    lower.bindGlobal(withdrawnName, idleInterface, idleManagerId)
    lower.request(idleManagerId, 1, [firstInhibitor, core])
    lower.exchange(display)
    check lower.peekHeader().isNone
    display.setIdleInhibitAvailable(true)
    lower.receive(display)
    let announced = lower.event(2, 0)
    var pos = HeaderSize
    let availableName = announced.readUint(pos)
    check announced.readString(pos) == idleInterface
    check announced.readUint(pos) == 1
    check display.idleInhibited()
    lower.request(secondInhibitor, 0)
    lower.exchange(display)
    check lower.expectWord(1, 1) == secondInhibitor
    check not display.idleInhibited()
    lower.request(idleManagerId, 0)
    lower.exchange(display)
    check lower.expectWord(1, 1) == idleManagerId
    lower.bindGlobal(availableName, idleInterface, idleManagerId)
    lower.request(idleManagerId, 1, [secondInhibitor, core])
    lower.exchange(display)
    check display.idleInhibited()

    let upper = connectClient(path)
    defer:
      upper.close()
    upper.mapWindow(display, 40, SeatPointer, 40, bindIdleInhibit = true)
    upper.request(toplevel, 11, [0'u32]) # set_fullscreen
    upper.exchange(display)
    let fullscreen = upper.expectConfigure(96, 96, [2'u32])
    upper.request(shell, 4, [fullscreen])
    upper.request(core, 6)
    upper.exchange(display)
    check not display.idleInhibited()
    upper.request(toplevel, 12) # unset_fullscreen
    upper.exchange(display)
    let windowed = upper.expectConfigure(40, 40, [])
    upper.request(shell, 4, [windowed])
    upper.request(core, 6)
    upper.exchange(display)
    check display.idleInhibited()

    lower.request(toplevel, 0)
    lower.request(shell, 0)
    lower.request(core, 0)
    lower.exchange(display)
    check not display.idleInhibited()
    lower.request(secondInhibitor, 0)
    lower.exchange(display)
    check lower.expectWord(1, 1) == toplevel
    check lower.expectWord(1, 1) == shell
    check lower.expectWord(1, 1) == core
    check lower.expectWord(1, 1) == secondInhibitor

    upper.request(idleManagerId, 1, [firstInhibitor, core])
    upper.exchange(display)
    check display.idleInhibited()
    upper.close()
    display.step(0)
    check not display.idleInhibited()

proc expectDragEnter(
    peer: Transport, offer, x: uint32, surfaceId = core
): uint32 {.lameRaises.} =
  let enter = peer.event(dataDeviceId, 1)
  var pos = HeaderSize
  result = enter.readUint(pos)
  check result != 0
  check enter.readUint(pos) == surfaceId
  check enter.readUint(pos) == x * 256
  check enter.readUint(pos) == 32
  check enter.readUint(pos) == offer

proc expectDragOffer(
    peer: Transport, types: openArray[string], actions: uint32, version = 3'u32
): uint32 {.lameRaises.} =
  result = peer.expectWord(dataDeviceId, 0)
  check result >= 0xff00_0000'u32
  for mime in types:
    let event = peer.event(result, 0)
    var pos = HeaderSize
    check event.readString(pos) == mime
  if version >= 3:
    check peer.expectWord(result, 1) == actions

proc acceptDrag(
    peer: Transport, offer, serial: uint32, mime: Option[string]
) {.lameRaises.} =
  var msg = initWireMessage(offer, 0)
  msg.addUint(serial)
  msg.addNullableString(mime)
  msg.finishMessage()
  peer.enqueue(msg.bytes)

proc expectDragMime(peer: Transport, mime: Option[string]) {.lameRaises.} =
  let target = peer.event(sourceId, 0)
  var pos = HeaderSize
  check target.readNullableString(pos) == mime

proc expectError(peer: Transport, id, code: uint32) {.lameRaises.} =
  let event = peer.event(1, 0)
  var pos = HeaderSize
  check event.readUint(pos) == id
  check event.readUint(pos) == code

proc sendGesture(display: DisplayServer, event: GestureEvent) {.lameRaises.} =
  display.sendInput InputEvent(kind: pointerGesture, gesture: event)

proc expectGesture(
    peer: Transport, id: uint32, opcode: uint16, words: openArray[uint32], serial = true
) {.lameRaises.} =
  let event = peer.event(id, opcode)
  var pos = HeaderSize
  if serial:
    check event.readUint(pos) != 0
  for word in words:
    check event.readUint(pos) == word

suite "Wayland pointer gestures":
  test "deliver swipes, pinches and holds to one focus with matched begin and end":
    withSeat(display, path):
      display.enablePointerGestures()
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, SeatPointer, gesturesVersion = 3)
      upper.mapWindow(display, 2, SeatPointer, gesturesVersion = 3)
      const
        swipe = 15'u32
        pinch = 16'u32
        hold = 17'u32
        latePinch = 18'u32
      for peer in [lower, upper]:
        peer.request(gesturesId, 0, [swipe, pointerId])
        peer.request(gesturesId, 1, [pinch, pointerId])
        peer.request(gesturesId, 3, [hold, pointerId])
        peer.exchange(display)
      upper.request(gesturesId, 2)
      upper.exchange(display)
      check upper.expectWord(1, 1) == gesturesId
      display.sendInput(location(pointerEnter, 1))
      display.sendGesture(
        GestureEvent(kind: gestureSwipe, phase: gestureBegin, time: 12, fingers: 3)
      )
      display.sendGesture GestureEvent(
        kind: gestureSwipe,
        phase: gestureUpdate,
        time: 13,
        dx: WireFixed(256),
        dy: WireFixed(-128),
      )
      upper.receive(display)
      upper.expectEnter(1)
      upper.expectGesture(swipe, 0, [12'u32, core, 3])
      upper.expectGesture(
        swipe, 1, [13'u32, 256, cast[uint32](-128'i32)], serial = false
      )
      lower.receive(display)
      check lower.peekHeader().isNone

      display.sendInput(location(pointerMotion, 4))
      upper.receive(display)
      upper.expectGesture(swipe, 2, [13'u32, 1])
      discard upper.event(pointerId, 1)
      lower.receive(display)
      lower.expectEnter(4)
      display.sendGesture(
        GestureEvent(kind: gestureSwipe, phase: gestureUpdate, time: 14)
      )
      display.sendGesture(GestureEvent(kind: gestureSwipe, phase: gestureEnd, time: 15))

      display.sendGesture(
        GestureEvent(kind: gesturePinch, phase: gestureBegin, time: 16, fingers: 2)
      )
      lower.receive(display)
      lower.expectGesture(pinch, 0, [16'u32, core, 2])
      lower.request(gesturesId, 1, [latePinch, pointerId])
      lower.exchange(display)
      display.sendGesture GestureEvent(
        kind: gesturePinch,
        phase: gestureUpdate,
        time: 17,
        dx: WireFixed(-64),
        dy: WireFixed(128),
        scale: WireFixed(320),
        rotation: WireFixed(-24),
      )
      display.sendGesture(GestureEvent(kind: gesturePinch, phase: gestureEnd, time: 18))
      lower.receive(display)
      lower.expectGesture(
        pinch,
        1,
        [17'u32, cast[uint32](-64'i32), 128, 320, cast[uint32](-24'i32)],
        serial = false,
      )
      lower.expectGesture(pinch, 2, [18'u32, 0])
      check lower.peekHeader().isNone
      lower.request(latePinch, 0)
      lower.exchange(display)
      check lower.expectWord(1, 1) == latePinch

      display.sendGesture(
        GestureEvent(kind: gestureHold, phase: gestureBegin, time: 19, fingers: 1)
      )
      display.sendGesture(
        GestureEvent(kind: gestureHold, phase: gestureUpdate, time: 20)
      )
      display.sendGesture(
        GestureEvent(kind: gestureHold, phase: gestureEnd, time: 21, cancelled: true)
      )
      lower.receive(display)
      lower.expectGesture(hold, 0, [19'u32, core, 1])
      lower.expectGesture(hold, 1, [21'u32, 1])
      check lower.peekHeader().isNone
      check upper.peekHeader().isNone

  test "cancel on base pointer release and keep old subscriptions inert after ID reuse":
    withSeat(display, path):
      display.enablePointerGestures()
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 6, SeatPointer, seatVersion = 3, gesturesVersion = 3)
      const
        oldHold = 15'u32
        newHold = 16'u32
      peer.request(gesturesId, 3, [oldHold, pointerId])
      peer.exchange(display)
      display.sendInput(location(pointerEnter, 1))
      display.sendGesture(
        GestureEvent(kind: gestureHold, phase: gestureBegin, time: 22, fingers: 1)
      )
      peer.receive(display)
      peer.expectEnter(1)
      peer.expectGesture(oldHold, 0, [22'u32, core, 1])
      peer.request(pointerId, 1)
      peer.exchange(display)
      peer.expectGesture(oldHold, 1, [22'u32, 1])
      check peer.expectWord(1, 1) == pointerId
      peer.request(seatId, 0, [pointerId])
      peer.request(gesturesId, 3, [newHold, pointerId])
      peer.exchange(display)
      peer.expectEnter(1)
      display.sendGesture(
        GestureEvent(kind: gestureHold, phase: gestureBegin, time: 23, fingers: 2)
      )
      display.sendInput(InputEvent(kind: seatCapabilities))
      peer.receive(display)
      peer.expectGesture(newHold, 0, [23'u32, core, 2])
      peer.expectGesture(newHold, 1, [23'u32, 1])
      discard peer.event(pointerId, 1)
      check peer.expectWord(seatId, 0) == 0
      check peer.peekHeader().isNone

  test "hide the manager without a backend and reject requests above the bound version":
    withSeat(display, path):
      let peer = connectClient(path)
      defer:
        peer.close()
      check not peer.discover(display).hasKey("zwp_pointer_gestures_v1")
    for (version, opcode) in [(1'u32, 2'u16), (2'u32, 3'u16)]:
      withSeat(display, path):
        display.enablePointerGestures()
        let peer = connectClient(path)
        defer:
          peer.close()
        const iface = "zwp_pointer_gestures_v1"
        let globals = peer.discover(display)
        peer.bindGlobal(globalId(globals, iface), iface, 3, version)
        peer.request(3, opcode)
        peer.exchange(display)
        peer.expectError(1, 1)

  test "publish the backend version and prevent a v3 bind on a v2 backend":
    withSeat(display, path):
      display.enablePointerGestures(2)
      let peer = connectClient(path)
      defer:
        peer.close()
      const iface = "zwp_pointer_gestures_v1"
      let globals = peer.discover(display)
      peer.bindGlobal(globalId(globals, iface), iface, 3, 3)
      peer.exchange(display)
      peer.expectError(2, 0)

proc exportHandle(
    peer: Transport, display: DisplayServer, id: uint32
): string {.lameRaises.} =
  peer.request(exporterId, 1, [id, core])
  peer.exchange(display)
  let event = peer.event(id, 0)
  var pos = HeaderSize
  result = event.readString(pos)
  check result.len == 32

proc importHandle(peer: Transport, id: uint32, handle: string) {.lameRaises.} =
  var request = initWireMessage(importerId, 1)
  request.addUint(id)
  request.addString(handle)
  request.finishMessage()
  peer.enqueue(request.bytes)

suite "Wayland foreign toplevels":
  test "stack cross-client children and revoke only the relationship using the handle":
    withSeatOutput(display, path, 240, 180, true):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let parent = connectClient(path)
      defer:
        parent.close()
      let child = connectClient(path)
      defer:
        child.close()
      let other = connectClient(path)
      defer:
        other.close()
      const
        red = 0xffaa0000'u32
        blue = 0xff0000aa'u32
        green = 0xff00aa00'u32
        first = 16'u32
        second = 17'u32
      parent.mapWindow(display, 160, SeatPointer, 110, red, bindForeign = true)
      child.mapWindow(
        display, 130, SeatPointer, 80, blue, xdgVersion = 6, bindForeign = true
      )
      other.mapWindow(display, 130, SeatPointer, 90, green)
      check display.pixel(110, 82) == green

      let handle = parent.exportHandle(display, first)
      let unused = parent.exportHandle(display, second)
      check handle != unused
      parent.request(exporterId, 0)
      parent.exchange(display)
      check parent.expectWord(1, 1) == exporterId
      child.importHandle(first, handle)
      child.importHandle(second, handle)
      child.request(first, 1, [core])
      child.request(second, 1, [core])
      child.exchange(display)
      check child.peekHeader().isNone
      check display.pixel(110, 82) == blue

      parent.request(toplevel, 13) # set_minimized
      parent.exchange(display)
      child.receive(display)
      discard child.expectConfigure(0, 0, [9'u32])
      check display.pixel(60, 50) == 0
      child.request(first, 0)
      child.exchange(display)
      check child.expectWord(1, 1) == first
      check display.pixel(60, 50) == 0
      child.request(second, 0)
      child.exchange(display)
      check child.expectWord(1, 1) == second
      discard child.expectConfigure(0, 0, [])
      check display.pixel(60, 50) == blue
      child.importHandle(second, handle)
      child.request(second, 1, [core])
      child.exchange(display)
      discard child.expectConfigure(0, 0, [9'u32])
      check display.pixel(60, 50) == 0

      parent.request(first, 0)
      parent.exchange(display)
      check parent.expectWord(1, 1) == first
      child.receive(display)
      discard child.event(second, 0) # destroyed
      discard child.expectConfigure(0, 0, [])
      check display.pixel(60, 50) == blue
      child.request(second, 1, [core]) # A revoked import is inert.
      child.request(second, 0)
      child.importHandle(first, handle)
      child.exchange(display)
      check child.expectWord(1, 1) == second
      discard child.event(first, 0)
      child.request(first, 0)
      child.exchange(display)
      check child.expectWord(1, 1) == first
      check child.peekHeader().isNone

  test "revoke imported handles on toplevel destruction and exporter disconnect":
    for disconnect in [false, true]:
      withSeat(display, path):
        display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
        let parent = connectClient(path)
        defer:
          parent.close()
        let child = connectClient(path)
        defer:
          child.close()
        const handleId = 16'u32
        parent.mapWindow(display, 6, SeatPointer, bindForeign = true)
        child.mapWindow(display, 4, SeatPointer, bindForeign = true)
        let handle = parent.exportHandle(display, handleId)
        child.importHandle(handleId, handle)
        child.request(importerId, 0)
        child.request(handleId, 1, [core])
        child.exchange(display)
        check child.expectWord(1, 1) == importerId
        check child.peekHeader().isNone
        if disconnect:
          parent.close()
          display.step(0)
        else:
          parent.request(toplevel, 0)
          parent.exchange(display)
          check parent.expectWord(1, 1) == toplevel
          parent.request(handleId, 0)
          parent.exchange(display)
          check parent.expectWord(1, 1) == handleId
        child.receive(display)
        discard child.event(handleId, 0)
        child.request(handleId, 0)
        child.exchange(display)
        check child.expectWord(1, 1) == handleId
        check child.peekHeader().isNone

  test "reject a parent cycle spanning two Wayland connections":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatPointer))
      let left = connectClient(path)
      defer:
        left.close()
      let right = connectClient(path)
      defer:
        right.close()
      const
        exportId = 16'u32
        importId = 17'u32
      left.mapWindow(display, 6, SeatPointer, bindForeign = true)
      right.mapWindow(display, 4, SeatPointer, bindForeign = true)
      let leftHandle = left.exportHandle(display, exportId)
      let rightHandle = right.exportHandle(display, exportId)
      right.importHandle(importId, leftHandle)
      right.request(importId, 1, [core])
      right.exchange(display)
      check right.peekHeader().isNone
      left.importHandle(importId, rightHandle)
      left.request(importId, 1, [core])
      left.exchange(display)
      left.expectError(toplevel, 1)
      right.receive(display)
      discard right.event(importId, 0)
      check display.clientCount == 1

suite "Wayland drag-and-drop":
  test "negotiate and finish an ask drop across clients while drawing the icon":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      let background = 0xff667788'u32
      let foreground = 0xff123456'u32
      lower.mapWindow(
        display, 6, clipboardCaps, color = background, clipboardVersion = 3
      )
      upper.mapWindow(
        display,
        2,
        clipboardCaps,
        color = foreground,
        clipboardVersion = 3,
        bindSubcompositor = true,
      )
      display.sendInput(location(pointerEnter, 1))
      upper.receive(display)
      upper.expectEnter(1)
      display.click(1)
      upper.receive(display)
      let button = upper.expectWord(pointerId, 3)
      let icon = sourceId + 1
      let child = icon + 1
      let subsurface = child + 1
      upper.makeSource([plainText, utf8Text])
      upper.request(sourceId, 2, [7'u32])
      upper.request(compositor, 0, [icon])
      upper.request(compositor, 0, [child])
      upper.request(subcompositorId, 1, [subsurface, child, icon])
      upper.request(subsurface, 1, [1'u32, 1'u32])
      upper.request(child, 1, [buffer, 0, 0])
      upper.request(child, 6)
      upper.request(icon, 1, [buffer, 0, 0])
      upper.request(icon, 6)
      upper.request(dataDeviceId, 0, [sourceId, core, icon, button + 100])
      upper.exchange(display)
      discard upper.event(buffer, 0)
      discard upper.event(buffer, 0)
      check upper.peekHeader().isNone
      check display.compose().pixels[2] == background

      upper.request(dataDeviceId, 0, [sourceId, core, icon, button])
      upper.exchange(display)
      discard upper.event(pointerId, 1)
      let originOffer = upper.expectDragOffer([plainText, utf8Text], 7)
      discard upper.expectDragEnter(originOffer, 1)
      check display.compose().pixels[2] == foreground
      check display.compose().pixels[10] == foreground

      display.sendInput(location(pointerMotion, 4))
      upper.receive(display)
      discard upper.event(dataDeviceId, 2)
      lower.receive(display)
      let offer = lower.expectDragOffer([plainText, utf8Text], 7)
      let serial = lower.expectDragEnter(offer, 4)
      check display.compose().pixels[2] == background
      check display.compose().pixels[5] == foreground
      check display.compose().pixels[13] == foreground
      expectRejectedPaste(upper, upper, display, originOffer, plainText)
      upper.request(originOffer, 2)
      upper.exchange(display)

      display.sendInput(location(pointerMotion, 5))
      lower.receive(display)
      let motion = lower.event(dataDeviceId, 3)
      var pos = HeaderSize
      check motion.readUint(pos) == 50
      check motion.readUint(pos) == 5'u32 * 256
      check motion.readUint(pos) == 32
      lower.acceptDrag(offer, serial + 100, some(plainText))
      lower.exchange(display)
      upper.receive(display)
      check upper.peekHeader().isNone

      lower.request(offer, 4, [7'u32, 4'u32])
      lower.acceptDrag(offer, serial, some(plainText))
      lower.exchange(display)
      check lower.expectWord(offer, 2) == 4
      upper.receive(display)
      check upper.expectWord(sourceId, 5) == 4
      upper.expectDragMime(some(plainText))
      expectRejectedPaste(upper, lower, display, offer, "image/png")
      expectPaste(upper, lower, display, offer, plainText, "preview")

      display.click(0)
      lower.receive(display)
      discard lower.event(dataDeviceId, 4)
      discard lower.event(dataDeviceId, 2)
      lower.expectEnter(5)
      upper.receive(display)
      discard upper.event(sourceId, 3)
      check display.compose().pixels[5] == background
      check display.compose().pixels[14] == 0

      expectPaste(upper, lower, display, offer, utf8Text, "drop payload")
      lower.request(offer, 4, [3'u32, 2'u32])
      lower.request(offer, 3)
      lower.request(offer, 2)
      lower.exchange(display)
      check lower.peekHeader().isNone
      upper.receive(display)
      check upper.expectWord(sourceId, 5) == 2
      discard upper.event(sourceId, 4)
      check upper.peekHeader().isNone

  test "use implicit copy with a legacy destination and finish when it destroys the offer":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, clipboardCaps, clipboardVersion = 1)
      upper.mapWindow(display, 2, clipboardCaps, clipboardVersion = 3)
      display.sendInput(location(pointerEnter, 1))
      upper.receive(display)
      upper.expectEnter(1)
      display.click(1)
      upper.receive(display)
      let button = upper.expectWord(pointerId, 3)
      upper.makeSource([plainText])
      upper.request(sourceId, 2, [1'u32])
      upper.request(dataDeviceId, 0, [sourceId, core, 0'u32, button])
      upper.exchange(display)
      discard upper.event(pointerId, 1)
      let firstOffer = upper.expectDragOffer([plainText], 1)
      discard upper.expectDragEnter(firstOffer, 1)
      display.sendInput(location(pointerMotion, 4))
      upper.receive(display)
      discard upper.event(dataDeviceId, 2)
      check upper.expectWord(sourceId, 5) == 1
      lower.receive(display)
      let offer = lower.expectDragOffer([plainText], 1, version = 1)
      discard lower.expectDragEnter(offer, 4)
      display.click(0)
      lower.receive(display)
      discard lower.event(dataDeviceId, 4)
      discard lower.event(dataDeviceId, 2)
      lower.expectEnter(4)
      upper.receive(display)
      discard upper.event(sourceId, 3)
      expectPaste(upper, lower, display, offer, plainText, "legacy target")
      lower.request(offer, 2)
      lower.exchange(display)
      upper.receive(display)
      discard upper.event(sourceId, 4)

  test "keep source-free drag-and-drop on the originating client":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, clipboardCaps, clipboardVersion = 3)
      upper.mapWindow(display, 2, clipboardCaps, clipboardVersion = 3)
      display.sendInput(location(pointerEnter, 1))
      upper.receive(display)
      upper.expectEnter(1)
      display.click(1)
      upper.receive(display)
      let button = upper.expectWord(pointerId, 3)
      upper.request(dataDeviceId, 0, [0'u32, core, 0'u32, button])
      upper.exchange(display)
      discard upper.event(pointerId, 1)
      discard upper.expectDragEnter(0, 1)
      display.sendInput(location(pointerMotion, 4))
      upper.receive(display)
      discard upper.event(dataDeviceId, 2)
      lower.receive(display)
      check lower.peekHeader().isNone
      display.sendInput(location(pointerMotion, 0))
      upper.receive(display)
      discard upper.expectDragEnter(0, 0)
      display.click(0)
      upper.receive(display)
      discard upper.event(dataDeviceId, 4)
      discard upper.event(dataDeviceId, 2)
      upper.expectEnter(0)

  test "invalidate a drag when its source is destroyed and suppress the old release":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, clipboardCaps, clipboardVersion = 3)
      upper.mapWindow(display, 2, clipboardCaps, clipboardVersion = 1)
      display.sendInput(location(pointerEnter, 1))
      upper.receive(display)
      upper.expectEnter(1)
      display.click(1)
      upper.receive(display)
      let button = upper.expectWord(pointerId, 3)
      upper.makeSource([plainText])
      upper.request(dataDeviceId, 0, [sourceId, core, 0'u32, button])
      upper.exchange(display)
      discard upper.event(pointerId, 1)
      let selfOffer = upper.expectDragOffer([plainText], 1, version = 1)
      discard upper.expectDragEnter(selfOffer, 1)
      display.sendInput(location(pointerMotion, 4))
      upper.receive(display)
      discard upper.event(dataDeviceId, 2)
      lower.receive(display)
      let offer = lower.expectDragOffer([plainText], 1)
      let serial = lower.expectDragEnter(offer, 4)
      lower.request(offer, 4, [3'u32, 2'u32])
      lower.acceptDrag(offer, serial, some(plainText))
      lower.exchange(display)
      check lower.expectWord(offer, 2) == 1
      upper.receive(display)
      upper.expectDragMime(some(plainText))

      upper.request(sourceId, 1)
      upper.exchange(display)
      check upper.expectWord(1, 1) == sourceId
      lower.receive(display)
      discard lower.event(dataDeviceId, 2)
      lower.expectEnter(4)
      expectRejectedPaste(upper, lower, display, offer, plainText)
      display.click(0)
      lower.receive(display)
      check lower.peekHeader().isNone
      display.click(1)
      lower.receive(display)
      check lower.expectWord(pointerId, 3) != 0

  test "reject action masks, preferred actions, and premature finish on an active offer":
    for invalidRequest in 0 ..< 3:
      withSeat(display, path):
        display.sendInput(
          InputEvent(kind: seatCapabilities, capabilities: clipboardCaps)
        )
        let peer = connectClient(path)
        defer:
          peer.close()
        peer.mapWindow(display, 2, clipboardCaps, clipboardVersion = 3)
        display.sendInput(location(pointerEnter, 1))
        peer.receive(display)
        peer.expectEnter(1)
        display.click(1)
        peer.receive(display)
        let button = peer.expectWord(pointerId, 3)
        peer.makeSource([plainText])
        peer.request(sourceId, 2, [1'u32])
        peer.request(dataDeviceId, 0, [sourceId, core, 0'u32, button])
        peer.exchange(display)
        discard peer.event(pointerId, 1)
        let offer = peer.expectDragOffer([plainText], 1)
        discard peer.expectDragEnter(offer, 1)
        case invalidRequest
        of 0:
          peer.request(offer, 4, [8'u32, 0'u32])
          peer.exchange(display)
          peer.expectError(offer, 1)
        of 1:
          peer.request(offer, 4, [1'u32, 2'u32])
          peer.exchange(display)
          peer.expectError(offer, 2)
        else:
          peer.request(offer, 3)
          peer.exchange(display)
          peer.expectError(offer, 0)

  test "cancel a dropped offer when its destination disconnects during another drag":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 6, clipboardCaps, clipboardVersion = 3)
      upper.mapWindow(display, 2, clipboardCaps, clipboardVersion = 3)
      display.sendInput(location(pointerEnter, 1))
      upper.receive(display)
      upper.expectEnter(1)
      display.click(1)
      upper.receive(display)
      let button = upper.expectWord(pointerId, 3)
      upper.makeSource([plainText])
      upper.request(sourceId, 2, [1'u32])
      upper.request(dataDeviceId, 0, [sourceId, core, 0'u32, button])
      upper.exchange(display)
      discard upper.event(pointerId, 1)
      let selfOffer = upper.expectDragOffer([plainText], 1)
      discard upper.expectDragEnter(selfOffer, 1)
      display.sendInput(location(pointerMotion, 4))
      upper.receive(display)
      discard upper.event(dataDeviceId, 2)
      lower.receive(display)
      let offer = lower.expectDragOffer([plainText], 1)
      let serial = lower.expectDragEnter(offer, 4)
      lower.request(offer, 4, [1'u32, 1'u32])
      lower.acceptDrag(offer, serial, some(plainText))
      lower.exchange(display)
      check lower.expectWord(offer, 2) == 1
      upper.receive(display)
      check upper.expectWord(sourceId, 5) == 1
      upper.expectDragMime(some(plainText))
      display.click(0)
      lower.receive(display)
      discard lower.event(dataDeviceId, 4)
      discard lower.event(dataDeviceId, 2)
      lower.expectEnter(4)
      upper.receive(display)
      discard upper.event(sourceId, 3)

      display.sendInput(location(pointerMotion, 1))
      display.click(1)
      upper.receive(display)
      upper.expectEnter(1)
      let nextButton = upper.expectWord(pointerId, 3)
      let nextSource = sourceId + 1
      upper.request(managerId, 0, [nextSource])
      upper.mimeRequest(nextSource, 0, plainText)
      upper.request(nextSource, 2, [1'u32])
      upper.request(dataDeviceId, 0, [nextSource, core, 0'u32, nextButton])
      upper.exchange(display)
      discard upper.event(pointerId, 1)
      let nextOffer = upper.expectDragOffer([plainText], 1)
      discard upper.expectDragEnter(nextOffer, 1)

      expectPaste(upper, lower, display, offer, plainText, "previous drop")
      discard lower.event(pointerId, 1)
      lower.close()
      upper.receive(display)
      upper.receive(display)
      discard upper.event(sourceId, 2)
      check upper.peekHeader().isNone
      display.sendInput(location(pointerMotion, 0))
      upper.receive(display)
      discard upper.event(dataDeviceId, 3)
      display.click(0)
      upper.receive(display)
      discard upper.event(dataDeviceId, 2)
      discard upper.event(nextSource, 2)
      upper.expectEnter(0)

  test "renew the drag offer when the data device is released and cancel on pointer loss":
    withSeat(display, path):
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: clipboardCaps))
      let peer = connectClient(path)
      defer:
        peer.close()
      peer.mapWindow(display, 2, clipboardCaps, clipboardVersion = 3)
      display.sendInput(location(pointerEnter, 1))
      peer.receive(display)
      peer.expectEnter(1)
      display.click(1)
      peer.receive(display)
      let button = peer.expectWord(pointerId, 3)
      peer.makeSource([plainText])
      peer.request(sourceId, 2, [1'u32])
      peer.request(dataDeviceId, 0, [sourceId, core, 0'u32, button])
      peer.exchange(display)
      discard peer.event(pointerId, 1)
      let firstOffer = peer.expectDragOffer([plainText], 1)
      let firstSerial = peer.expectDragEnter(firstOffer, 1)
      peer.request(dataDeviceId, 2)
      peer.exchange(display)
      check peer.expectWord(1, 1) == dataDeviceId
      expectRejectedPaste(peer, peer, display, firstOffer, plainText)

      peer.request(managerId, 1, [dataDeviceId, seatId])
      peer.exchange(display)
      let nextOffer = peer.expectDragOffer([plainText], 1)
      let nextSerial = peer.expectDragEnter(nextOffer, 1)
      check nextOffer != firstOffer and nextSerial != firstSerial

      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: SeatKeyboard))
      peer.receive(display)
      discard peer.event(dataDeviceId, 2)
      discard peer.event(sourceId, 2)
      check peer.expectWord(seatId, 0) == SeatKeyboard
      check peer.peekHeader().isNone

const
  imeManagerName = "zwp_input_method_manager_v2"
  virtualKeyboardName = "zwp_virtual_keyboard_manager_v1"
  imeSeat = 3'u32
  imeManager = 4'u32
  imeObject = 5'u32

proc connectInputMethod(display: DisplayServer): Transport {.lameRaises.} =
  var pair = default(array[2, cint])
  check socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
  display.attachInputMethod(pair[0])
  newTransport(pair[1])

proc bindInputMethod(
    ime: Transport, display: DisplayServer, globals: Table[string, uint32]
) {.lameRaises.} =
  ime.bindGlobal(globals.globalId("wl_seat"), "wl_seat", imeSeat)
  ime.bindGlobal(globals.globalId(imeManagerName), imeManagerName, imeManager)
  ime.request(imeManager, 0, [imeSeat, imeObject])
  ime.exchange(display)
  discard ime.event(imeSeat, 0)

proc methodString(
    ime: Transport, opcode: uint16, value: string, positions: openArray[uint32] = []
) {.lameRaises.} =
  var message = initWireMessage(imeObject, opcode)
  message.addString(value)
  for position in positions:
    message.addUint(position)
  message.finishMessage()
  ime.enqueue(message.bytes)

proc readEdit(peer: Transport, text: string, serial: uint32) {.lameRaises.} =
  var pos = HeaderSize
  check peer.takeTextEvent(3).readNullableString(pos).get() == text
  pos = HeaderSize
  check peer.takeTextEvent(5).readUint(pos) == serial

proc expectPopupRectangle(
    peer: Transport, popup: uint32, x, y, width, height: int32
) {.lameRaises.} =
  let bytes = peer.event(popup, 0)
  var pos = HeaderSize
  for expected in [x, y, width, height]:
    check cast[int32](bytes.readUint(pos)) == expected

suite "Trusted Wayland input method":
  test "only a private peer can bind the manager and only one method owns the seat":
    withSeat(display, path):
      let ime = display.connectInputMethod()
      defer:
        ime.close()
      let trusted = ime.discover(display)
      check "zwp_text_input_manager_v3" notin trusted
      check "ext_data_control_manager_v1" notin trusted
      check "ext_session_lock_manager_v1" notin trusted
      for manager in [imeManagerName, virtualKeyboardName]:
        let public = connectClient(path)
        defer:
          public.close()
        check manager notin public.discover(display)
        public.bindGlobal(trusted.globalId(manager), manager, 3)
        public.exchange(display)
        public.expectDisplayError(2, 0)
      var pos = HeaderSize
      ime.bindInputMethod(display, trusted)
      let notice = ime.event(2, 0)
      pos = HeaderSize
      let textInputGlobal = notice.readUint(pos)
      check notice.readString(pos) == "zwp_text_input_manager_v3"
      ime.request(imeManager, 0, [imeSeat, 6'u32])
      ime.exchange(display)
      discard ime.event(6, 6)
      ime.request(imeObject, 6)
      ime.exchange(display)
      discard ime.event(1, 1)
      pos = HeaderSize
      check ime.event(2, 1).readUint(pos) == textInputGlobal

  test "places candidate popups at the committed caret and keeps keyboard focus on the field":
    withSeatOutput(display, path, 100, 80, true):
      const
        appColor = 0xff224466'u32
        popupColor = 0xffff0000'u32
        popup = 8'u32
        popupSurface = 7'u32
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let ime = display.connectInputMethod()
      defer:
        ime.close()
      let globals = ime.discover(display)
      ime.bindInputMethod(display, globals)
      discard ime.event(2, 0)
      ime.bindGlobal(globals.globalId("wl_compositor"), "wl_compositor", 6)
      ime.request(6, 0, [popupSurface])
      ime.request(imeObject, 4, [popup, popupSurface])
      ime.bindGlobal(globals.globalId("wp_viewporter"), "wp_viewporter", 9)
      ime.request(9, 1, [10'u32, popupSurface])
      ime.request(10, 2, [24'u32, 12])
      const pixelManager = "wp_single_pixel_buffer_manager_v1"
      ime.bindGlobal(globals.globalId(pixelManager), pixelManager, 11)
      ime.request(11, 1, [12'u32, high(uint32), 0, 0, high(uint32)])
      ime.request(popupSurface, 1, [12'u32, 0, 0])
      ime.request(popupSurface, 6)
      ime.request(imeSeat, 0, [pointerId])
      ime.exchange(display)
      discard ime.event(12, 0)
      check display.pixel(0, 0) == 0

      let app = connectClient(path)
      defer:
        app.close()
      app.mapWindow(display, 100, caps, 80, appColor, bindTextInput = true)
      display.installKeymap()
      app.receive(display)
      app.readKeymap()
      display.sendInput(point(pointerEnter, 2, 2))
      display.sendInput(InputEvent(kind: keyboardEnter))
      app.receive(display)
      discard app.takeTextEvent(0)
      app.request(16, 1)
      app.request(16, 6, [10'u32, 10, 2, 5])
      app.request(16, 7)
      app.exchange(display)
      ime.receive(display)
      discard ime.event(imeObject, 0)
      ime.expectPopupRectangle(popup, 0, -5, 2, 5)
      discard ime.event(imeObject, 3)
      discard ime.event(imeObject, 5)
      check display.pixel(10, 14) == appColor
      check display.pixel(10, 15) == popupColor
      display.sendInput(point(pointerMotion, 11, 16))
      display.click(1)
      display.click(0)
      ime.receive(display)
      let events = ime.seatEvents()
      check events.pointerEnter == popupSurface and events.buttons == 2
      check display.textInputUpdate().generation != 0

      app.request(16, 6, [96'u32, 70, 2, 5])
      app.exchange(display)
      check display.pixel(10, 15) == popupColor
      app.request(16, 7)
      app.exchange(display)
      ime.receive(display)
      ime.expectPopupRectangle(popup, 20, 12, 2, 5)
      discard ime.event(imeObject, 3)
      discard ime.event(imeObject, 5)
      discard ime.seatEvents()
      check display.pixel(10, 15) == appColor
      check display.pixel(76, 58) == popupColor
      check display.pixel(99, 69) == popupColor
      check display.pixel(96, 70) == appColor

      # A method may need the rectangle before it draws its first buffer.
      ime.request(6, 0, [14'u32])
      ime.request(imeObject, 4, [15'u32, 14])
      ime.exchange(display)
      ime.expectPopupRectangle(15, 0, -5, 2, 5)
      ime.request(14, 1, [12'u32, 0, 0])
      ime.request(14, 6)
      ime.exchange(display)
      discard ime.event(12, 0)
      check display.pixel(96, 75) == popupColor
      ime.request(15, 0)
      ime.request(14, 0)
      ime.exchange(display)
      discard ime.event(1, 1)
      discard ime.event(1, 1)
      check display.pixel(96, 75) == appColor
      check display.pixel(76, 58) == popupColor

      # Acknowledging a move changes the caret's output without a text-input commit.
      let secondary = display.addOutput(200, 160, x = -100, scale = 240)
      let window = display.managedWindows()[0]
      check display.placeWindow(window.id, Rect(x: -100, width: 100, height: 80))
      app.receive(display)
      var configure = 0'u32
      while app.peekHeader().isSome:
        let h = app.peekHeader().get()
        let bytes = app.event(h.objectId, h.opcode)
        if h.objectId == shell and h.opcode == 0:
          var pos = HeaderSize
          configure = bytes.readUint(pos)
      check configure != 0
      app.request(shell, 4, [configure])
      app.request(core, 6)
      app.exchange(display)
      check display.pixel(76, 58) == 0
      let frame = display.compose(secondary)
      check frame.pixels[116 * 200 + 152] == popupColor
      check frame.pixels[140 * 200 + 192] == appColor

      app.request(16, 2)
      app.request(16, 7)
      app.exchange(display)
      check display.compose(secondary).pixels[116 * 200 + 152] == appColor
      app.request(16, 1)
      app.request(16, 7)
      app.exchange(display)
      check display.compose(secondary).pixels[0] == popupColor
      ime.request(imeObject, 6)
      ime.exchange(display)
      check display.compose(secondary).pixels[0] == appColor
      # Destroying the method also destroys its popup role object.
      ime.request(popupSurface, 0)
      ime.exchange(display)
      check display.clientCount() == 2

  test "rejects assigning a second popup role or destroying its surface first":
    for duplicate in [true, false]:
      withSeat(display, path):
        let ime = display.connectInputMethod()
        defer:
          ime.close()
        let globals = ime.discover(display)
        ime.bindInputMethod(display, globals)
        discard ime.event(2, 0)
        ime.bindGlobal(globals.globalId("wl_compositor"), "wl_compositor", 6)
        ime.request(6, 0, [7'u32])
        ime.request(imeObject, 4, [8'u32, 7])
        if duplicate:
          ime.request(imeObject, 4, [9'u32, 7])
          ime.exchange(display)
          ime.expectDisplayError(imeObject, 0)
        else:
          ime.request(7, 0)
          ime.exchange(display)
          ime.expectDisplayError(7, 4)

  test "negotiates text state and applies atomic edits only to their focus generation":
    withSeatOutput(display, path, 240, 180, true):
      let caps = SeatPointer or SeatKeyboard
      display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
      let ime = display.connectInputMethod()
      defer:
        ime.close()
      ime.bindInputMethod(display, ime.discover(display))
      discard ime.event(2, 0)
      let lower = connectClient(path)
      defer:
        lower.close()
      let upper = connectClient(path)
      defer:
        upper.close()
      lower.mapWindow(display, 120, caps, 100, bindTextInput = true)
      upper.mapWindow(display, 120, caps, 100, bindTextInput = true)
      display.installKeymap()
      lower.receive(display)
      lower.readKeymap()
      upper.receive(display)
      upper.readKeymap()
      display.sendInput(point(pointerEnter, 10, 10))
      display.sendInput(InputEvent(kind: keyboardEnter))
      lower.receive(display)
      discard lower.takeTextEvent(0)
      lower.request(16, 1)
      lower.setSurrounding("éx", 2, 3)
      lower.request(16, 4, [1'u32])
      lower.request(16, 5, [3'u32, 1])
      lower.request(16, 7)
      lower.exchange(display)
      ime.receive(display)
      discard ime.event(imeObject, 0)
      let surrounding = ime.event(imeObject, 2)
      var pos = HeaderSize
      check surrounding.readString(pos) == "éx"
      check surrounding.readUint(pos) == 2
      check surrounding.readUint(pos) == 3
      pos = HeaderSize
      check ime.event(imeObject, 3).readUint(pos) == 1
      let content = ime.event(imeObject, 4)
      pos = HeaderSize
      check content.readUint(pos) == 3
      check content.readUint(pos) == 1
      discard ime.event(imeObject, 5) # done serial 1

      ime.request(imeObject, 2, [2'u32, 1])
      ime.methodString(0, "猫")
      ime.methodString(1, "é", [2'u32, 2])
      ime.exchange(display)
      lower.receive(display)
      check lower.peekHeader().isNone
      ime.request(imeObject, 3, [1'u32])
      ime.exchange(display)
      lower.receive(display)
      pos = HeaderSize
      let deleted = lower.takeTextEvent(4)
      check deleted.readUint(pos) == 2
      check deleted.readUint(pos) == 1
      pos = HeaderSize
      check lower.takeTextEvent(3).readNullableString(pos).get() == "猫"
      pos = HeaderSize
      let preedit = lower.takeTextEvent(2)
      check preedit.readNullableString(pos).get() == "é"
      check preedit.readUint(pos) == 2
      check preedit.readUint(pos) == 2
      pos = HeaderSize
      check lower.takeTextEvent(5).readUint(pos) == 1

      lower.setSurrounding("new", 3, 3)
      lower.request(16, 7)
      lower.exchange(display)
      ime.receive(display)
      discard ime.event(imeObject, 2)
      discard ime.event(imeObject, 3)
      discard ime.event(imeObject, 4)
      discard ime.event(imeObject, 5) # done serial 2
      ime.methodString(0, "same field")
      ime.request(imeObject, 3, [1'u32])
      ime.exchange(display)
      lower.receive(display)
      lower.readEdit("same field", 1)

      display.sendInput(point(pointerMotion, 145, 80))
      display.click(1)
      display.click(0)
      ime.receive(display)
      discard ime.event(imeObject, 1)
      discard ime.event(imeObject, 5) # done serial 3
      upper.receive(display)
      discard upper.takeTextEvent(0)
      upper.request(16, 1)
      upper.request(16, 7)
      upper.exchange(display)
      ime.receive(display)
      discard ime.event(imeObject, 0)
      discard ime.event(imeObject, 3)
      discard ime.event(imeObject, 5) # done serial 4, no surrounding text from lower
      discard upper.seatEvents()
      ime.methodString(0, "stale")
      ime.request(imeObject, 3, [2'u32])
      ime.exchange(display)
      upper.receive(display)
      check upper.peekHeader().isNone
      ime.methodString(0, "fresh")
      ime.request(imeObject, 3, [4'u32])
      ime.exchange(display)
      upper.receive(display)
      upper.readEdit("fresh", 1)
      check upper.peekHeader().isNone

      ime.close()
      upper.exchange(display)
      discard upper.takeTextEvent(1)
      check display.textInputUpdate().generation == 0

const
  imeGrab = 6'u32
  virtualManager = 7'u32
  virtualObject = 8'u32

proc expectKey(
    peer: Transport, objectId: uint32, opcode: uint16, time, key, state: uint32
) {.lameRaises.} =
  let bytes = peer.event(objectId, opcode)
  var pos = HeaderSize
  check bytes.readUint(pos) != 0
  check bytes.readUint(pos) == time
  check bytes.readUint(pos) == key
  check bytes.readUint(pos) == state

proc copyGrabKeymap(
    ime: Transport, display: DisplayServer, grab: uint32
) {.lameRaises.} =
  let repeat = ime.event(grab, 3)
  var pos = HeaderSize
  check repeat.readUint(pos) == 25
  check repeat.readUint(pos) == 600
  let keymap = ime.popMessage(1).get()
  defer:
    keymap.closeFds()
  let header = keymap.bytes.peekHeader().get()
  check header.objectId == grab and header.opcode == 0
  pos = HeaderSize
  check keymap.bytes.readUint(pos) == 1
  check keymap.bytes.readUint(pos) == 4
  discard ime.event(grab, 2)
  ime.request(virtualObject, 0, [1'u32, 4], [keymap.fds()[0]])
  ime.exchange(display)

template withMethodKeyboard(
    display, path, ime, app, body: untyped
) {.untypedTemplate.} =
  withSeatOutput(display, path, 240, 180, true):
    let caps = SeatPointer or SeatKeyboard
    display.sendInput(InputEvent(kind: seatCapabilities, capabilities: caps))
    let ime = display.connectInputMethod()
    defer:
      ime.close()
    let globals = ime.discover(display)
    ime.bindInputMethod(display, globals)
    discard ime.event(2, 0)
    let app = connectClient(path)
    defer:
      app.close()
    display.installKeymap()
    app.mapWindow(display, 120, caps, 100, bindTextInput = true)
    app.readKeymap()
    display.sendInput(point(pointerEnter, 10, 10))
    display.sendInput(InputEvent(kind: keyboardEnter))
    app.receive(display)
    discard app.takeTextEvent(0)
    app.request(16, 1)
    app.request(16, 7)
    app.exchange(display)
    ime.receive(display)
    discard ime.event(imeObject, 0)
    discard ime.event(imeObject, 3)
    discard ime.event(imeObject, 5)
    ime.request(imeObject, 5, [imeGrab])
    ime.bindGlobal(
      globals.globalId(virtualKeyboardName), virtualKeyboardName, virtualManager
    )
    ime.request(virtualManager, 0, [imeSeat, virtualObject])
    ime.exchange(display)
    ime.copyGrabKeymap(display, imeGrab)
    body

suite "Trusted Wayland input method keyboard":
  test "grabs hardware keys and sends virtual fallback only to the focused application":
    withMethodKeyboard(display, path, ime, app):
      display.sendInput(InputEvent(kind: keyboardKey, time: 23, code: 30, state: 1))
      ime.receive(display)
      ime.expectKey(imeGrab, 1, 23, 30, 1)
      app.receive(display)
      check app.peekHeader().isNone
      ime.request(virtualObject, 1, [23'u32, 30, 1])
      ime.exchange(display)
      app.receive(display)
      app.expectKey(keyboardId, 3, 23, 30, 1)
      check ime.peekHeader().isNone
      display.sendInput(InputEvent(kind: keyboardKey, time: 24, code: 30, state: 0))
      ime.receive(display)
      ime.expectKey(imeGrab, 1, 24, 30, 0)
      ime.request(virtualObject, 1, [24'u32, 30, 0])
      ime.exchange(display)
      app.receive(display)
      app.expectKey(keyboardId, 3, 24, 30, 0)
      check ime.peekHeader().isNone

      ime.request(virtualObject, 2, [1'u32, 0, 0, 0])
      ime.request(virtualObject, 1, [25'u32, 31, 1])
      ime.exchange(display)
      app.receive(display)
      discard app.event(keyboardId, 4)
      app.expectKey(keyboardId, 3, 25, 31, 1)
      app.request(16, 2)
      app.request(16, 7)
      app.exchange(display)
      ime.receive(display)
      discard ime.event(imeObject, 1)
      discard ime.event(imeObject, 5)
      app.expectKey(keyboardId, 3, 25, 31, 0)
      let modifiers = app.event(keyboardId, 4)
      var pos = HeaderSize + 4
      check modifiers.readUint(pos) == 0

      ime.request(virtualObject, 1, [26'u32, 32, 1])
      ime.exchange(display)
      app.receive(display)
      check app.peekHeader().isNone
      display.sendInput(InputEvent(kind: keyboardKey, time: 27, code: 33, state: 1))
      app.receive(display)
      app.expectKey(keyboardId, 3, 27, 33, 1)
      ime.receive(display)
      check ime.peekHeader().isNone

  test "releases held virtual keys and invalidates queued fallback when a grab is replaced":
    withMethodKeyboard(display, path, ime, app):
      ime.request(virtualObject, 1, [23'u32, 30, 1])
      ime.exchange(display)
      app.receive(display)
      app.expectKey(keyboardId, 3, 23, 30, 1)

      const newGrab = 9'u32
      ime.request(virtualObject, 1, [24'u32, 31, 1])
      ime.request(imeGrab, 0)
      ime.request(imeObject, 5, [newGrab])
      ime.exchange(display)
      check ime.expectWord(1, 1) == imeGrab
      ime.copyGrabKeymap(display, newGrab)
      app.receive(display)
      app.expectKey(keyboardId, 3, 23, 30, 0)
      check app.peekHeader().isNone
      ime.request(virtualObject, 1, [25'u32, 32, 1])
      ime.exchange(display)
      app.receive(display)
      app.expectKey(keyboardId, 3, 25, 32, 1)

  test "releases virtual keys when the helper supplies a mismatched keymap":
    withMethodKeyboard(display, path, ime, app):
      ime.request(virtualObject, 1, [23'u32, 30, 1])
      ime.exchange(display)
      app.receive(display)
      app.expectKey(keyboardId, 3, 23, 30, 1)

      let (file, keymapPath) = createTempFile("lame-virtual-keymap-", ".bin")
      defer:
        file.close()
      removeFile(keymapPath)
      let invalid = ['b', 'a', 'd', char(0)]
      require file.writeBuffer(addr invalid[0], invalid.len) == invalid.len
      file.flushFile()
      ime.request(virtualObject, 0, [1'u32, 4], [getFileHandle(file)])
      ime.request(virtualObject, 1, [24'u32, 31, 1])
      ime.exchange(display)
      app.receive(display)
      app.expectKey(keyboardId, 3, 23, 30, 0)
      check app.peekHeader().isNone

  test "retains physical window switching while an input method grabs the keyboard":
    withMethodKeyboard(display, path, ime, app):
      let other = connectClient(path)
      defer:
        other.close()
      other.mapWindow(
        display, 120, SeatPointer or SeatKeyboard, 100, bindKeyboard = true
      )
      other.readKeymap()
      app.receive(display)
      check app.seatEvents().keyboardLeave == 0
      display.sendInput(InputEvent(kind: keyboardKey, time: 23, code: 56, state: 1))
      ime.receive(display)
      ime.expectKey(imeGrab, 1, 23, 56, 1)
      display.sendInput(InputEvent(kind: keyboardKey, time: 24, code: 15, state: 1))
      app.receive(display)
      check app.seatEvents().keyboardLeave == core
      other.receive(display)
      check other.seatEvents().keyboardEnter == core
      ime.receive(display)
      discard ime.event(imeObject, 1)
      discard ime.event(imeObject, 5)
      check ime.peekHeader().isNone

  test "ends the grab and ignores commit and keyboard requests on session lock":
    withMethodKeyboard(display, path, ime, app):
      ime.request(virtualObject, 1, [23'u32, 30, 1])
      ime.exchange(display)
      app.receive(display)
      app.expectKey(keyboardId, 3, 23, 30, 1)

      var pair = default(array[2, cint])
      require socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
      display.attachSessionLocker(pair[0])
      let locker = newTransport(pair[1])
      defer:
        locker.close()
      const lockInterface = "ext_session_lock_manager_v1"
      let lockerGlobals = locker.discover(display)
      locker.bindGlobal(lockerGlobals.globalId(lockInterface), lockInterface, 3)
      locker.request(3, 1, [4'u32])
      locker.exchange(display)
      check display.sessionLocked()
      ime.receive(display)
      discard ime.event(imeObject, 1)
      discard ime.event(imeObject, 5)
      app.receive(display)
      let events = app.seatEvents()
      check events.keyboardLeave == core
      check events.keys == 0

      display.sendInput(InputEvent(kind: keyboardKey, time: 24, code: 31, state: 1))
      ime.request(virtualObject, 1, [24'u32, 30, 0])
      ime.request(virtualObject, 1, [24'u32, 31, 1])
      ime.methodString(0, "locked")
      ime.request(imeObject, 3, [1'u32])
      ime.exchange(display)
      check ime.peekHeader().isNone
      app.receive(display)
      check app.peekHeader().isNone

      display.confirmSessionLock(display.sessionLockFrame())
      locker.exchange(display)
      discard locker.event(4, 0)
      locker.request(4, 2)
      locker.exchange(display)
      check not display.sessionLocked()
      app.receive(display)
      discard app.takeTextEvent(0)
      app.request(16, 1)
      app.request(16, 7)
      app.exchange(display)
      ime.receive(display)
      discard ime.event(imeObject, 0)
      discard ime.event(imeObject, 3)
      discard ime.event(imeObject, 5)
      ime.request(virtualObject, 1, [25'u32, 32, 1])
      ime.exchange(display)
      app.receive(display)
      check app.peekHeader().isNone
      display.sendInput(InputEvent(kind: keyboardKey, time: 26, code: 33, state: 1))
      app.receive(display)
      app.expectKey(keyboardId, 3, 26, 33, 1)
      ime.receive(display)
      check ime.peekHeader().isNone
