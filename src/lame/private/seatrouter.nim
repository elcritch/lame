## Routes host input to the topmost mapped surfaces on the virtual seat.

when defined(nimony):
  {.feature: "lenientnils".}

import ../[input, wire]
import ./[client, scene, seat]
include ./errorpragmas

proc deliver(
    clients: openArray[Client], target: Layer, event: InputEvent, serial = 0'u32
) =
  if target != nil:
    for i in 0 ..< clients.len:
      let c = clients[i]
      if c.owns(target):
        c.deliverInput(event, target, serial)
        break

proc refreshPointer(scene: Scene, seat: Seat, clients: openArray[Client]) =
  let previous = seat.pointerFocus
  if previous != nil and not previous.mapped:
    seat.buttons.setLen(0)
  let target =
    if seat.pointerInside:
      if seat.buttons.len > 0:
        previous
      else:
        scene.hitTest(seat.pointerX, seat.pointerY)
    else:
      nil
  if target == previous:
    return
  seat.pointerFocus = target
  let serial = seat.nextSerial()
  clients.deliver(previous, InputEvent(kind: pointerLeave), serial)
  if target != nil:
    seat.pointerSerial = serial
    clients.deliver(
      target, InputEvent(kind: pointerEnter, x: seat.pointerX, y: seat.pointerY), serial
    )

proc refreshKeyboard(scene: Scene, seat: Seat, clients: openArray[Client]) =
  let active = seat.keyboardInside and seat.keymap().fd >= 0
  if active and (seat.selected == nil or not seat.selected.mapped):
    seat.selected = seat.pointerFocus
    if seat.selected == nil or not seat.selected.mapped:
      seat.selected = scene.topLayer()
  let target = if active: seat.selected else: nil
  let previous = seat.keyboardFocus
  if target == previous:
    return
  seat.keyboardFocus = target
  let serial = seat.nextSerial()
  clients.deliver(previous, InputEvent(kind: keyboardLeave), serial)
  if target != nil:
    seat.keyboardSerial = serial
    clients.deliver(target, InputEvent(kind: keyboardEnter, keys: seat.keys), serial)
    clients.deliver(target, seat.modifiers, serial)

proc trackKey(seat: Seat, code, state: uint32): bool =
  for i in 0 ..< seat.keys.len div 4:
    var key = 0'u32
    copyMem(addr key, addr seat.keys[i * 4], 4)
    if key == code:
      if state != 0:
        return false
      let last = seat.keys.len - 4
      if i * 4 != last:
        copyMem(addr seat.keys[i * 4], addr seat.keys[last], 4)
      seat.keys.setLen(last)
      return true
  if state != 1 or seat.keys.len >= 4096:
    return false
  let first = seat.keys.len
  seat.keys.setLen(first + 4)
  copyMem(addr seat.keys[first], addr code, 4)
  true

proc routeInput*(
    scene: Scene, seat: Seat, clients: openArray[Client], event: InputEvent
) {.lameRaises.} =
  case event.kind
  of seatCapabilities:
    let capabilities = event.capabilities and (SeatPointer or SeatKeyboard)
    if capabilities == seat.capabilities:
      return
    seat.capabilities = capabilities
    seat.supported = seat.supported or capabilities
    if (capabilities and SeatPointer) == 0:
      seat.pointerInside = false
      seat.buttons.setLen(0)
      refreshPointer(scene, seat, clients)
    if (capabilities and SeatKeyboard) == 0:
      seat.keyboardInside = false
      seat.keys.setLen(0)
      seat.modifiers = InputEvent(kind: keyboardModifiers)
      seat.clearKeymap()
      refreshKeyboard(scene, seat, clients)
    for i in 0 ..< clients.len:
      clients[i].deliverInput(
        InputEvent(kind: seatCapabilities, capabilities: capabilities), nil, 0
      )
  of pointerEnter, pointerMotion:
    if (seat.capabilities and SeatPointer) == 0:
      return
    if event.kind == pointerEnter:
      seat.pointerInside = true
    let previous = seat.pointerFocus
    seat.pointerX = event.x
    seat.pointerY = event.y
    refreshPointer(scene, seat, clients)
    if event.kind == pointerMotion and seat.pointerFocus == previous:
      clients.deliver(previous, event)
    refreshKeyboard(scene, seat, clients)
  of pointerLeave:
    seat.pointerInside = false
    seat.buttons.setLen(0)
    refreshPointer(scene, seat, clients)
  of pointerButton:
    let target = seat.pointerFocus
    if target == nil or not target.mapped:
      return
    var index = -1
    for i in 0 ..< seat.buttons.len:
      if seat.buttons[i] == event.code:
        index = i
        break
    if event.state == 1 and index < 0:
      seat.buttons.add(event.code)
      seat.selected = target
      refreshKeyboard(scene, seat, clients)
    elif event.state == 0 and index >= 0:
      seat.buttons.delete(index)
    else:
      return
    clients.deliver(target, event, seat.nextSerial())
    refreshPointer(scene, seat, clients)
  of pointerAxis:
    clients.deliver(seat.pointerFocus, event)
  of keyboardKeymap:
    if (seat.capabilities and SeatKeyboard) != 0:
      seat.saveKeymap(event)
      let keymap = seat.keymap()
      for i in 0 ..< clients.len:
        clients[i].deliverInput(keymap, nil, 0)
      refreshKeyboard(scene, seat, clients)
  of keyboardEnter:
    if (seat.capabilities and SeatKeyboard) != 0:
      if event.keys.len mod 4 != 0 or event.keys.len > 4096:
        failWire("invalid array of pressed keys")
      seat.keys = event.keys
      seat.keyboardInside = true
      refreshKeyboard(scene, seat, clients)
  of keyboardLeave:
    seat.keyboardInside = false
    seat.keys.setLen(0)
    seat.modifiers = InputEvent(kind: keyboardModifiers)
    refreshKeyboard(scene, seat, clients)
  of keyboardKey:
    if seat.keyboardInside and seat.trackKey(event.code, event.state):
      clients.deliver(seat.keyboardFocus, event, seat.nextSerial())
  of keyboardModifiers:
    seat.modifiers = event
    clients.deliver(seat.keyboardFocus, event, seat.nextSerial())

proc refreshInput*(scene: Scene, seat: Seat, clients: openArray[Client]) =
  refreshPointer(scene, seat, clients)
  refreshKeyboard(scene, seat, clients)
