## An optional virtual Wayland seat controlled by one local RFB viewer.

{.feature: "lenientnils".}
{.feature: "assumeSync".}

import std/[files, monotimes, paths, syncio, tempfiles, times]
from std/posix/posix import O_RDONLY
import lame/server
import lame/private/posixcompat as systemPosix
from lame/wire import WireFixed
import ./neatvnc
include ../../src/lame/private/errorpragmas

type
  XkbContext {.importc: "struct xkb_context", header: "<xkbcommon/xkbcommon.h>".} = object
  XkbKeymap {.importc: "struct xkb_keymap", header: "<xkbcommon/xkbcommon.h>".} = object
  XkbState {.importc: "struct xkb_state", header: "<xkbcommon/xkbcommon.h>".} = object
  HeldKey = tuple[symbol, code: uint32]
  VncControl* = object
    display: DisplayServer
    keymap: ptr XkbKeymap
    keyboard: ptr XkbState
    peer: ptr VncClient
    keys: seq[HeldKey]
    modifiers: array[4, uint32]
    buttons: uint32
    pointerInside, locked: bool
    start: MonoTime
    error: string

{.push header: "<xkbcommon/xkbcommon.h>", cdecl, raises: [].}
proc newContext(flags: cint): nil ptr XkbContext {.importc: "xkb_context_new".}
proc unrefContext(context: ptr XkbContext) {.importc: "xkb_context_unref".}
proc newKeymap(
  context: ptr XkbContext, names: pointer, flags: cint
): nil ptr XkbKeymap {.importc: "xkb_keymap_new_from_names".}

proc unrefKeymap(keymap: ptr XkbKeymap) {.importc: "xkb_keymap_unref".}
proc keymapText(
  keymap: ptr XkbKeymap, format: cint
): nil cstring {.importc: "xkb_keymap_get_as_string".}

proc minCode(keymap: ptr XkbKeymap): uint32 {.importc: "xkb_keymap_min_keycode".}
proc maxCode(keymap: ptr XkbKeymap): uint32 {.importc: "xkb_keymap_max_keycode".}
proc newState(keymap: ptr XkbKeymap): nil ptr XkbState {.importc: "xkb_state_new".}
proc unrefState(state: ptr XkbState) {.importc: "xkb_state_unref".}
proc updateKey(
  state: ptr XkbState, code: uint32, direction: cint
): cuint {.importc: "xkb_state_update_key".}

proc keySymbol(
  state: ptr XkbState, code: uint32
): uint32 {.importc: "xkb_state_key_get_one_sym".}

proc keySymsByLevel(
  keymap: ptr XkbKeymap, code, layout, level: uint32, symbols: pointer
): cint {.importc: "xkb_keymap_key_get_syms_by_level".}

proc effectiveLayout(
  state: ptr XkbState, code: uint32
): uint32 {.importc: "xkb_state_key_get_layout".}

proc serializeMods(
  state: ptr XkbState, components: cuint
): uint32 {.importc: "xkb_state_serialize_mods".}

proc serializeLayout(
  state: ptr XkbState, components: cuint
): uint32 {.importc: "xkb_state_serialize_layout".}

{.pop.}

proc freeMemory(
  address: pointer
) {.importc: "free", header: "<stdlib.h>", cdecl, raises: [].}

proc stringLength(
  text: cstring
): csize_t {.importc: "strlen", header: "<string.h>", cdecl, raises: [].}

const
  evdevOffset = 8'u32
  # Neat VNC button bits and Linux evdev codes expected by wl_pointer.
  pointerButtons = [
    (1'u32, 0x110'u32),
    (2'u32, 0x112'u32),
    (4'u32, 0x111'u32),
    (128'u32, 0x113'u32),
    (256'u32, 0x114'u32),
  ]

proc close*(control: var VncControl) =
  if control.keyboard != nil:
    unrefState(control.keyboard)
  if control.keymap != nil:
    unrefKeymap(control.keymap)
  control = VncControl()

proc resetKeyboard(control: var VncControl) {.lameRaises.} =
  let state = newState(control.keymap)
  if state == nil:
    failWire("could not initialize the VNC keyboard state")
  if control.keyboard != nil:
    unrefState(control.keyboard)
  control.keyboard = state
  control.modifiers = default(array[4, uint32])

proc sendKeymap(control: VncControl, directory: string) {.lameRaises.} =
  let text = keymapText(control.keymap, 1)
  if text == nil:
    failWire("could not serialize the VNC keyboard map")
  defer:
    freeMemory(cast[pointer](text))
  let bytes = int(stringLength(text)) + 1
  try:
    let (file, filename) = createTempFile("lame-vnc-keymap-", "", path(directory))
    defer:
      file.close()
      removeFile(filename)
    if file.writeBuffer(cast[pointer](text), bytes) != bytes:
      failWire("could not write the VNC keyboard map")
    file.flushFile()
    var filePath = $filename
    let fd = systemPosix.open(filePath.toCString, O_RDONLY or O_CLOEXEC)
    if fd < 0:
      failWire("could not reopen the VNC keyboard map read-only")
    defer:
      discard systemPosix.close(fd)
    control.display.sendInput(
      InputEvent(kind: keyboardKeymap, fd: fd, format: 1, size: uint32(bytes))
    )
  except ErrorCode as err:
    failWire("create the VNC keyboard map: " & $err)

proc eventTime(control: VncControl): uint32 =
  uint32((getMonoTime() - control.start).inMilliseconds and int64(high(uint32)))

proc emitKey(control: var VncControl, code: uint32, pressed: bool) {.lameRaises.} =
  discard updateKey(control.keyboard, code, cint(pressed))
  let display = control.display
  display.sendInput(
    InputEvent(
      kind: keyboardKey,
      time: control.eventTime(),
      code: code - evdevOffset,
      state: uint32(pressed),
    )
  )
  let modifiers = [
    serializeMods(control.keyboard, 1),
    serializeMods(control.keyboard, 2),
    serializeMods(control.keyboard, 4),
    serializeLayout(control.keyboard, 128),
  ]
  if modifiers != control.modifiers:
    control.modifiers = modifiers
    # wl_keyboard modifiers follow the key event that changes them.
    display.sendInput(
      InputEvent(
        kind: keyboardModifiers,
        depressed: modifiers[0],
        latched: modifiers[1],
        locked: modifiers[2],
        group: modifiers[3],
      )
    )

proc releasePeer(control: var VncControl) {.lameRaises.} =
  if not control.display.sessionLocked():
    for i in countdown(control.keys.high, 0):
      control.emitKey(control.keys[i].code, false)
    for (mask, code) in pointerButtons:
      if (control.buttons and mask) != 0:
        control.display.sendInput(
          InputEvent(
            kind: pointerButton, time: control.eventTime(), code: code, state: 0
          )
        )
    if control.pointerInside:
      control.display.sendInput(InputEvent(kind: pointerLeave))
    control.display.sendInput(InputEvent(kind: keyboardLeave))
  control.keys.setLen(0)
  control.buttons = 0
  control.pointerInside = false
  control.peer = nil
  control.resetKeyboard()

proc viewerClosed(data: pointer) {.cdecl, raises: [].} =
  let control = cast[ptr VncControl](data)
  try:
    control[].releasePeer()
  except LameError as err:
    control.error = err.msg

proc syncLock*(control: var VncControl) {.lameRaises.} =
  if control.error.len != 0:
    failWire(control.error)
  let locked = control.display.sessionLocked()
  if control.locked == locked:
    return
  control.locked = locked
  if locked:
    # The compositor has already cleared its pressed seat state on lock.
    control.keys.setLen(0)
    control.buttons = 0
    control.pointerInside = false
    control.resetKeyboard()

proc mayControl(
    control: var VncControl, peer: ptr VncClient, mayClaim: bool
): bool {.lameRaises.} =
  control.syncLock()
  if control.locked:
    return false
  if control.peer == nil and mayClaim:
    control.peer = peer
    peer.onDisconnect(addr control, viewerClosed)
    control.display.sendInput(InputEvent(kind: keyboardEnter))
  control.peer == peer

proc keyCode(control: VncControl, symbol: uint32): uint32 =
  if symbol == 0:
    return 0
  let minimum = max(evdevOffset, minCode(control.keymap))
  let maximum = maxCode(control.keymap)
  for code in minimum .. maximum:
    if keySymbol(control.keyboard, code) == symbol:
      return code
  # Some viewers send the unshifted symbol with a separate modifier event.
  for code in minimum .. maximum:
    var symbols = cast[ptr uint32](nil)
    if keySymsByLevel(
      control.keymap, code, effectiveLayout(control.keyboard, code), 0, addr symbols
    ) == 1 and symbols != nil and symbols[] == symbol:
      return code
  0

proc handleKey(
    control: var VncControl, peer: ptr VncClient, symbol: uint32, pressed: bool
) {.lameRaises.} =
  if not control.mayControl(peer, pressed):
    return
  let code = control.keyCode(symbol)
  for i in 0 ..< control.keys.len:
    let key = control.keys[i]
    if key.symbol == symbol or (code != 0 and key.code == code):
      if not pressed:
        control.emitKey(key.code, false)
        control.keys.delete(i)
      return
  if pressed and code != 0:
    control.emitKey(code, true)
    control.keys.add((symbol, code))

proc handlePointer(
    control: var VncControl, peer: ptr VncClient, x, y: uint16, buttons: uint32
) {.lameRaises.} =
  if not control.mayControl(peer, true):
    return
  let geometry = control.display.outputGeometry()
  let time = control.eventTime()
  let position = (
    WireFixed(min(int32(x), geometry.logicalWidth - 1) * 256),
    WireFixed(min(int32(y), geometry.logicalHeight - 1) * 256),
  )
  if not control.pointerInside:
    control.pointerInside = true
    control.display.sendInput(
      InputEvent(kind: pointerEnter, x: position[0], y: position[1])
    )
  control.display.sendInput(
    InputEvent(kind: pointerMotion, motionTime: time, x: position[0], y: position[1])
  )
  let changed = buttons xor control.buttons
  for (mask, code) in pointerButtons:
    if (changed and mask) != 0:
      control.display.sendInput(
        InputEvent(
          kind: pointerButton,
          time: time,
          code: code,
          state: uint32((buttons and mask) != 0),
        )
      )
  for (mask, axis, distance) in [
    (8'u32, 0'u32, -2560'i32),
    (16'u32, 0'u32, 2560'i32),
    (32'u32, 1'u32, -2560'i32),
    (64'u32, 1'u32, 2560'i32),
  ]:
    if (changed and buttons and mask) != 0:
      control.display.sendInput(
        InputEvent(
          kind: pointerAxis, axisTime: time, axis: axis, value: WireFixed(distance)
        )
      )
  control.buttons = buttons

proc keyEvent(
    peer: ptr VncClient, symbol: uint32, pressed: bool
) {.cdecl, raises: [].} =
  let control = cast[ptr VncControl](peer.inputContext())
  try:
    control[].handleKey(peer, symbol, pressed)
  except LameError as err:
    control.error = err.msg

proc pointerEvent(
    peer: ptr VncClient, x, y: uint16, buttons: VncButtonMask
) {.cdecl, raises: [].} =
  let control = cast[ptr VncControl](peer.inputContext())
  try:
    control[].handlePointer(peer, x, y, uint32(buttons))
  except LameError as err:
    control.error = err.msg

proc install*(
    control: var VncControl,
    output: VncOutput,
    display: DisplayServer,
    directory: string,
) {.lameRaises.} =
  let context = newContext(0)
  if context == nil:
    failWire("could not open an xkbcommon context")
  defer:
    unrefContext(context)
  control.keymap = newKeymap(context, nil, 0)
  if control.keymap == nil:
    failWire("could not compile the VNC keyboard map")
  control.display = display
  control.start = getMonoTime()
  control.resetKeyboard()
  display.sendInput(
    InputEvent(kind: seatCapabilities, capabilities: SeatPointer or SeatKeyboard)
  )
  control.sendKeymap(directory)
  output.setInputHandlers(addr control, keyEvent, pointerEvent)
