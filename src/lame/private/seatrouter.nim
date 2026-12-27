## Routes host input to the topmost mapped surfaces on the virtual seat.

when defined(nimony):
  {.feature: "lenientnils".}

import ../input
import ./[client, layershell, pointerconstraint, scene, seat]
when not defined(nimony):
  from ./errors import failWire
include ./errorpragmas

const KeyEscape = 1'u32

proc deliver(
    clients: openArray[Client], target: Layer, event: InputEvent, serial = 0'u32
) =
  if target != nil:
    for i in 0 ..< clients.len:
      let c = clients[i]
      if c.owns(target):
        c.deliverInput(event, target, serial)
        break

proc updateActivation(clients: openArray[Client], surface: Layer, active: bool) =
  let root = surface.rootLayer()
  if root != nil:
    for i in 0 ..< clients.len:
      if clients[i].owns(root):
        clients[i].updateActivation(root, active)
        break

proc updateGrab(clients: openArray[Client], seat: Seat, done: bool) =
  let grab = seat.windowGrab
  if grab.target != nil:
    for i in 0 ..< clients.len:
      if clients[i].owns(grab.target):
        clients[i].updateWindowGrab(grab, seat.pointerX, seat.pointerY, done)
        break
    if done:
      seat.windowGrab = WindowGrab()

proc dismissPopups(clients: openArray[Client], seat: Seat) =
  if seat.popupGrabs.len > 0:
    let grab = seat.popupGrabs[0]
    for i in 0 ..< clients.len:
      if clients[i].owns(grab):
        clients[i].dismissPopupGrab(grab)
        break
    seat.popupGrabs.setLen(0)

func findClient(clients: openArray[Client], id: uint64): Client =
  for i in 0 ..< clients.len:
    if clients[i].connected(id):
      return clients[i]
  nil

proc finishGesture(
    seat: Seat, clients: openArray[Client], time: uint32, cancelled: bool
) =
  let active = seat.gesture
  if active.target != nil:
    seat.gesture = PointerGesture()
    # An unmap or wl_surface destruction can remove focus before cancellation.
    let owner = clients.findClient(active.target.identity.clientId)
    if owner != nil:
      owner.deliverInput(
        InputEvent(
          kind: pointerGesture,
          gesture: GestureEvent(
            kind: active.kind, phase: gestureEnd, time: time, cancelled: cancelled
          ),
        ),
        active.target,
        seat.nextSerial(),
      )

proc routeGesture(seat: Seat, clients: openArray[Client], event: InputEvent) =
  let gesture = event.gesture
  if gesture.phase == gestureBegin:
    let target = seat.pointerFocus
    if target.visible() and gesture.fingers != 0:
      seat.finishGesture(clients, gesture.time, true)
      seat.gesture =
        PointerGesture(kind: gesture.kind, target: target, time: gesture.time)
      clients.deliver(target, event, seat.nextSerial())
  elif seat.gesture.target != nil and seat.gesture.kind == gesture.kind:
    if gesture.phase == gestureEnd:
      seat.finishGesture(clients, gesture.time, gesture.cancelled)
    elif gesture.kind != gestureHold:
      seat.gesture.time = gesture.time
      clients.deliver(seat.gesture.target, event)

proc finishDrag(seat: Seat, clients: openArray[Client], drop: bool) =
  let drag = seat.drag
  if drag == nil:
    return
  var dropped = false
  if drag.target != nil:
    let target = clients.findClient(drag.target.identity.clientId)
    if drop and target != nil:
      dropped = target.dropDragTarget(drag)
    target.leaveDragTarget(drag)
  if not dropped:
    drag.cancelDrag()
  let owner = clients.findClient(drag.origin.identity.clientId)
  if owner != nil:
    owner.hideDragIcon(drag.icon)
  seat.drag = nil

func pointerTarget(scene: Scene, seat: Seat): Layer =
  let hit = scene.hitTest(seat.pointerX, seat.pointerY)
  if scene.modalTarget(hit) == nil: hit else: nil

proc refreshDrag(scene: Scene, seat: Seat, clients: openArray[Client]) =
  let drag = seat.drag
  if drag == nil:
    return
  if not seat.pointerInside or not drag.origin.mapped or
      (drag.source != nil and drag.source.transport == nil):
    seat.finishDrag(clients, false)
    return
  let hit = scene.pointerTarget(seat)
  let target =
    if hit != nil and
        (drag.source != nil or hit.identity.clientId == drag.origin.identity.clientId):
      hit
    else:
      nil
  if target == drag.target:
    return
  if drag.target != nil:
    let previous = clients.findClient(drag.target.identity.clientId)
    previous.leaveDragTarget(drag)
  if target != nil:
    let next = clients.findClient(target.identity.clientId)
    if next != nil:
      next.enterDragTarget(drag, target)

func eligibleConstraint(
    scene: Scene, seat: Seat, clients: openArray[Client], target: Layer
): PointerConstraint =
  if not scene.sessionLocked and scene.pointerConstraintsEnabled and target != nil and (
    not scene.manageWindows or not seat.selected.visible() or
    seat.selected.rootLayer() == target.rootLayer()
  ):
    let owner = clients.findClient(target.identity.clientId)
    if owner != nil:
      let constraint = owner.constraintAt(target)
      if constraint != nil and
          constraint.acceptsPoint(scene, target, seat.pointerLocation()):
        return constraint
  nil

proc deactivateConstraint(scene: Scene, seat: Seat, clients: openArray[Client]) =
  let active = seat.constraint
  if active != nil:
    seat.endConstraint(scene)
    let owner = clients.findClient(active.clientId)
    if owner != nil:
      owner.notifyConstraint(active, active = false)

proc refreshPointer(scene: Scene, seat: Seat, clients: openArray[Client]) =
  let previous = seat.pointerFocus
  if seat.windowGrab.target != nil and (
    not seat.windowGrab.target.visible() or
    scene.modalTarget(seat.windowGrab.target) != nil
  ):
    seat.windowGrab = WindowGrab()
    seat.buttons.setLen(0)
    seat.buttonSerial = 0
  let previousActive =
    scene.visibleOnOutput(previous) and scene.modalTarget(previous) == nil
  if previous != nil and not previousActive and not seat.discardDragButtons:
    seat.buttons.setLen(0)
    seat.buttonSerial = 0
  var target =
    if not seat.hostGrab and seat.pointerInside and seat.windowGrab.target == nil and
        seat.drag == nil and not seat.managerOp:
      if seat.buttons.len > 0 and previousActive and not seat.discardDragButtons:
        previous
      else:
        scene.pointerTarget(seat)
    else:
      nil
  if seat.popupGrabs.len > 0 and target != nil and
      target.identity.clientId != seat.popupGrabs[0].clientId and
      target.rootLayer().band != inputPopupBand:
    target = nil
  let constraint = scene.eligibleConstraint(seat, clients, target)
  if seat.constraint != constraint or (constraint != nil and constraint.layer != target):
    scene.deactivateConstraint(seat, clients)
  if target != previous:
    seat.finishGesture(clients, seat.gesture.time, true)
    seat.pointerFocus = target
    scene.setCursorShape(1)
    let serial = seat.nextSerial()
    clients.deliver(previous, InputEvent(kind: pointerLeave), serial)
    if target != nil:
      seat.pointerSerial = serial
      clients.deliver(
        target,
        InputEvent(kind: pointerEnter, x: seat.pointerX, y: seat.pointerY),
        serial,
      )
  if constraint != nil and seat.constraint == nil and not constraint.defunct:
    let owner = clients.findClient(constraint.clientId)
    if owner != nil:
      constraint.layer = target
      seat.constraint = constraint
      owner.notifyConstraint(constraint, active = true)
  scene.moveCursor(
    int64(int32(seat.pointerX)) shr 8,
    int64(int32(seat.pointerY)) shr 8,
    seat.pointerInside and (seat.constraint == nil or not seat.constraint.locked),
  )

proc clearVirtualKeyboard*(scene: Scene, seat: Seat, clients: openArray[Client]) =
  if not scene.sessionLocked:
    let target = seat.keyboardFocus
    for i in 0 ..< seat.virtualKeys.len:
      clients.deliver(
        target,
        InputEvent(
          kind: keyboardKey, time: seat.virtualKeyTime, code: seat.virtualKeys[i]
        ),
        seat.nextSerial(),
      )
    if seat.virtualModifiersChanged:
      clients.deliver(target, seat.modifiers, seat.nextSerial())
  seat.virtualKeys.setLen(0)
  seat.virtualModifiersChanged = false
  seat.virtualKeyboardGrabSerial = 0

proc refreshKeyboard(scene: Scene, seat: Seat, clients: openArray[Client]) =
  let active = not seat.hostGrab and seat.keyboardInside and seat.keymap().fd >= 0
  if scene.externalManager and not seat.selected.canFocusKeyboard():
    # A layer surface that had the keyboard went away: back to the manager's focus.
    seat.selected = clients.riverFocusLayer(seat)
  if active and not scene.sessionLocked and not scene.externalManager and
      not seat.selected.canFocusKeyboard():
    let pointer = seat.pointerFocus.keyboardLayer()
    if pointer.canFocusKeyboard() and pointer.rootLayer().band == windowBand:
      seat.selected = pointer
    else:
      seat.selected = scene.topLayer().keyboardLayer()
  let exclusive =
    if active:
      scene.exclusiveKeyboardLayer()
    else:
      nil
  var target: Layer = nil
  if active and scene.sessionLocked:
    target =
      if scene.visibleOnOutput(seat.lockSelected): seat.lockSelected else: exclusive
  elif active:
    # An external window manager chooses the focus; nothing takes its place.
    target =
      if scene.externalManager and not seat.selected.canFocusKeyboard(): nil
      else: seat.selected
    if exclusive != nil:
      target = exclusive
    else:
      let modal = scene.modalTarget(target)
      if modal != nil:
        target = modal
    for i in countdown(seat.popupGrabs.high, 0):
      let layer = seat.popupGrabs[i].layer
      if layer.canFocusKeyboard() and scene.modalTarget(layer) == nil and
          (exclusive == nil or layer.rootLayer() == exclusive):
        target = layer
        break
  let previous = seat.keyboardFocus
  for i in 0 ..< clients.len:
    clients[i].syncSelections(target)
    clients[i].syncShortcutInhibitors(target)
  if target == previous:
    return
  scene.clearVirtualKeyboard(seat, clients)
  seat.keyboardFocus = target
  let serial = seat.nextSerial()
  clients.deliver(previous, InputEvent(kind: keyboardLeave), serial)
  if (scene.manageWindows or scene.externalManager) and
      previous.rootLayer() != target.rootLayer():
    clients.updateActivation(previous, false)
    clients.updateActivation(target, true)
  if target != nil:
    seat.keyboardSerial = serial
    clients.deliver(target, InputEvent(kind: keyboardEnter, keys: seat.keys), serial)
    clients.deliver(target, seat.modifiers, serial)
  for i in 0 ..< clients.len:
    if clients[i].owns(previous) and not clients[i].owns(target):
      clients[i].syncTextInputFocus(nil)
  let textTarget: Layer = if scene.sessionLocked: nil else: target
  for i in 0 ..< clients.len:
    clients[i].syncTextInputFocus(textTarget)

func keyIndex(keys: seq[byte], code: uint32): int =
  for i in 0 ..< keys.len div 4:
    var key = 0'u32
    copyMem(addr key, addr keys[i * 4], 4)
    if key == code:
      return i * 4
  -1

proc trackKey(keys: var seq[byte], code, state: uint32): bool =
  let index = keys.keyIndex(code)
  if index >= 0:
    if state != 0:
      return false
    let last = keys.len - 4
    if index != last:
      copyMem(addr keys[index], addr keys[last], 4)
    keys.setLen(last)
    return true
  if state != 1 or keys.len >= 4096:
    return false
  let first = keys.len
  keys.setLen(first + 4)
  copyMem(addr keys[first], addr code, 4)
  true

proc deliverVirtualKeyboard*(
    scene: Scene, seat: Seat, clients: openArray[Client], request: InputMethodEvent
) =
  let input = seat.activeTextInput(scene)
  if input == nil or seat.inputMethodGrabGeneration != input.update.generation or
      request.grabSerial != seat.inputMethodGrabSerial or
      request.keymapRevision != seat.keymapRevision:
    return
  if request.reset:
    scene.clearVirtualKeyboard(seat, clients)
    return
  let event = request.keyEvent
  if event.kind == keyboardKey:
    let tracked = seat.virtualKeys.find(event.code)
    if event.state == 0:
      if tracked < 0:
        return
      seat.virtualKeys.delete(tracked)
    else:
      if tracked >= 0 or seat.keys.keyIndex(event.code) >= 0:
        return
      seat.virtualKeys.add(event.code)
    seat.virtualKeyTime = event.time
  else:
    seat.virtualModifiersChanged = true
  seat.virtualKeyboardGrabSerial = request.grabSerial
  clients.deliver(seat.keyboardFocus, event, seat.nextSerial())

proc routeInputMethodKeyboard(
    seat: Seat, clients: openArray[Client], event: InputEvent
): bool =
  if seat.inputMethodGrabGeneration != 0:
    let ime = clients.findClient(seat.inputMethodClient)
    return ime != nil and ime.grabInputMethodKeyboard(event)
  false

func modifierHeld(seat: Seat, left, right: uint32): bool =
  seat.hardwareKeys.keyIndex(left) >= 0 or seat.hardwareKeys.keyIndex(right) >= 0

proc switchWindow(
    scene: Scene, seat: Seat, clients: openArray[Client], event: InputEvent
): bool =
  if scene.sessionLocked or not scene.manageWindows or scene.externalManager or
      event.code != 15: # KEY_TAB
    return false
  if scene.exclusiveKeyboardLayer() != nil:
    seat.switchingWindow = false
    return false
  if event.state == 0:
    let switching = seat.switchingWindow
    seat.switchingWindow = false
    return switching
  elif event.state == 1 and (seat.switchingWindow or seat.modifierHeld(56, 100)):
    if not seat.switchingWindow:
      # Alt+Shift+Tab stays available even when a client has requested Alt+Tab.
      if seat.keyboardFocus != nil and seat.keyboardFocus.shortcutsInhibited and
          not seat.modifierHeld(42, 54):
        return false
      seat.switchingWindow = true
      dismissPopups(clients, seat)
      let modal = scene.modalTarget(seat.selected)
      let next = scene.nextWindow(if modal == nil: seat.selected else: modal)
      if next != nil:
        scene.restore(next)
        for i in 0 ..< clients.len:
          clients[i].updateSuspension()
        seat.selected = next
        scene.raiseWindow(next)
      refreshPointer(scene, seat, clients)
      refreshKeyboard(scene, seat, clients)
    return true
  false

proc resetPointer(scene: Scene, seat: Seat, clients: openArray[Client]) =
  seat.pointerInside = false
  scene.moveCursor(0, 0, false)
  seat.buttons.setLen(0)
  seat.buttonSerial = 0
  seat.discardDragButtons = false
  seat.finishDrag(clients, false)
  clients.updateGrab(seat, true)
  refreshPointer(scene, seat, clients)

proc pointerButton(
    scene: Scene, seat: Seat, clients: openArray[Client], event: InputEvent
) =
  let target = seat.pointerFocus
  if scene.externalManager and seat.drag == nil and
      clients.riverButton(seat, event, target):
    refreshPointer(scene, seat, clients)
    return
  let changingWindow = seat.windowGrab.target != nil
  if seat.popupGrabs.len > 0 and target == nil and event.state == 1:
    dismissPopups(clients, seat)
    seat.buttons.setLen(0)
    seat.buttonSerial = 0
    refreshPointer(scene, seat, clients)
    refreshKeyboard(scene, seat, clients)
    return
  if not changingWindow and not seat.discardDragButtons and
      not scene.visibleOnOutput(target):
    if event.state == 1 and seat.pointerInside:
      let hit = scene.hitTest(seat.pointerX, seat.pointerY)
      if scene.modalTarget(hit) != nil:
        if scene.manageWindows:
          scene.raiseWindow(hit)
        seat.selected = hit.keyboardLayer()
        refreshKeyboard(scene, seat, clients)
      elif seat.selected != nil and seat.selected.rootLayer().band != windowBand:
        seat.selected = nil
        refreshKeyboard(scene, seat, clients)
    return
  var index = -1
  for i in 0 ..< seat.buttons.len:
    if seat.buttons[i] == event.code:
      index = i
      break
  if event.state == 1 and index < 0:
    seat.buttons.add(event.code)
    if not changingWindow and not seat.discardDragButtons and scene.externalManager and
        not scene.sessionLocked:
      # Under a River manager, clicks give the keyboard only to layer surfaces;
      # a click on a window gives it back to the manager's choice.
      let candidate = target.keyboardLayer()
      let root = if candidate != nil: candidate.rootLayer() else: nil
      if root != nil and root.band >= topBand and candidate.canFocusKeyboard():
        seat.selected = candidate
      elif root != nil and root.band == windowBand and
          seat.selected != nil and seat.selected.rootLayer().band != windowBand:
        seat.selected = clients.riverFocusLayer(seat)
      refreshKeyboard(scene, seat, clients)
    elif not changingWindow and not seat.discardDragButtons and not scene.externalManager:
      if scene.manageWindows:
        scene.raiseWindow(target)
      let candidate = target.keyboardLayer()
      if scene.sessionLocked:
        seat.lockSelected = candidate
      elif candidate.canFocusKeyboard():
        seat.selected = candidate
      elif candidate.rootLayer().band != inputPopupBand and seat.selected != nil and
          seat.selected.rootLayer().band != windowBand:
        seat.selected = nil
      refreshKeyboard(scene, seat, clients)
  elif event.state == 0 and index >= 0:
    seat.buttons.delete(index)
    if seat.serialButton == event.code:
      seat.buttonSerial = 0
  else:
    return
  if seat.discardDragButtons:
    if seat.drag != nil and event.state == 0 and event.code == seat.drag.button:
      refreshDrag(scene, seat, clients)
      seat.finishDrag(clients, true)
    if seat.buttons.len == 0:
      seat.discardDragButtons = false
  elif changingWindow:
    if seat.buttons.len == 0:
      clients.updateGrab(seat, true)
  else:
    let serial = seat.nextSerial()
    if event.state == 1:
      seat.buttonSerial = serial
      seat.serialButton = event.code
      seat.buttonX = seat.pointerX
      seat.buttonY = seat.pointerY
    clients.deliver(target, event, serial)
  refreshPointer(scene, seat, clients)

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
      seat.hostGrab = false
      resetPointer(scene, seat, clients)
    if (capabilities and SeatKeyboard) == 0:
      seat.keyboardInside = false
      seat.switchingWindow = false
      seat.keys.setLen(0)
      seat.hardwareKeys.setLen(0)
      seat.hostKeys.setLen(0)
      seat.modifiers = InputEvent(kind: keyboardModifiers)
      seat.clearKeymap()
      dismissPopups(clients, seat)
      refreshPointer(scene, seat, clients)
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
    let oldPosition = seat.pointerLocation()
    let constraint = seat.constraint
    let requested = (event.x, event.y)
    let position =
      if constraint == nil:
        requested
      else:
        constraint.constrainMotion(scene, oldPosition, requested)
    if seat.drag != nil:
      scene.moveDragIcon(
        (int64(int32(event.x)) shr 8) - (int64(int32(seat.pointerX)) shr 8),
        (int64(int32(event.y)) shr 8) - (int64(int32(seat.pointerY)) shr 8),
      )
    seat.pointerX = position[0]
    seat.pointerY = position[1]
    if seat.windowGrab.target != nil:
      clients.updateGrab(seat, false)
    if seat.managerOp:
      clients.riverMotion(seat)
    let previousDragTarget: Layer = if seat.drag == nil: nil else: seat.drag.target
    refreshDrag(scene, seat, clients)
    refreshPointer(scene, seat, clients)
    if event.kind == pointerMotion:
      if seat.drag == nil and seat.pointerFocus == previous:
        let locked =
          (seat.constraint != nil and seat.constraint.locked) or
          (constraint != nil and constraint.locked)
        let moved =
          int32(position[0]) != int32(oldPosition.x) or
          int32(position[1]) != int32(oldPosition.y)
        if not locked and (constraint == nil or moved):
          clients.deliver(
            previous,
            InputEvent(
              kind: pointerMotion,
              motionTime: event.motionTime,
              x: seat.pointerX,
              y: seat.pointerY,
            ),
          )
      elif seat.drag != nil and seat.drag.target != nil and
          seat.drag.target == previousDragTarget:
        let target = clients.findClient(previousDragTarget.identity.clientId)
        if target != nil:
          target.moveDragTarget(seat.drag, event.motionTime)
    refreshKeyboard(scene, seat, clients)
  of pointerLeave:
    seat.hostGrab = false
    resetPointer(scene, seat, clients)
  of pointerButton:
    if not seat.hostGrab:
      pointerButton(scene, seat, clients, event)
  of pointerAxis:
    clients.deliver(seat.pointerFocus, event)
  of pointerRelativeMotion:
    if scene.relativePointerEnabled and seat.drag == nil:
      clients.deliver(seat.pointerFocus, event)
  of pointerGesture:
    if scene.pointerGesturesVersion != 0:
      seat.routeGesture(clients, event)
  of keyboardKeymap:
    if (seat.capabilities and SeatKeyboard) != 0:
      scene.clearVirtualKeyboard(seat, clients)
      seat.saveKeymap(event)
      let keymap = seat.keymap()
      for i in 0 ..< clients.len:
        clients[i].deliverInput(keymap, nil, 0)
      refreshKeyboard(scene, seat, clients)
      discard seat.routeInputMethodKeyboard(clients, keymap)
  of keyboardEnter:
    if (seat.capabilities and SeatKeyboard) != 0:
      if event.keys.len mod 4 != 0 or event.keys.len > 4096:
        failWire("invalid array of pressed keys")
      seat.keys = event.keys
      seat.hardwareKeys = event.keys
      if seat.hostGrab:
        seat.keys = @[]
        seat.hostKeys = event.keys
      seat.keyboardInside = true
      refreshKeyboard(scene, seat, clients)
  of keyboardLeave:
    seat.keyboardInside = false
    seat.switchingWindow = false
    seat.lockSelected = nil
    seat.keys.setLen(0)
    seat.hardwareKeys.setLen(0)
    seat.hostKeys.setLen(0)
    seat.modifiers = InputEvent(kind: keyboardModifiers)
    dismissPopups(clients, seat)
    refreshPointer(scene, seat, clients)
    refreshKeyboard(scene, seat, clients)
  of keyboardKey:
    if seat.keyboardInside and seat.hardwareKeys.trackKey(event.code, event.state):
      if seat.hostGrab:
        discard seat.hostKeys.trackKey(event.code, event.state)
      elif event.state == 0 and seat.hostKeys.trackKey(event.code, 0):
        discard
      elif seat.drag != nil and event.code == KeyEscape and event.state == 1:
        seat.finishDrag(clients, false)
        refreshPointer(scene, seat, clients)
      elif seat.drag == nil and scene.externalManager and
          clients.riverKey(seat, event):
        discard
      elif seat.drag != nil or not switchWindow(scene, seat, clients, event):
        # A press already sent to the focused client needs its matching release.
        if event.state == 0 and seat.keys.trackKey(event.code, 0):
          clients.deliver(seat.keyboardFocus, event, seat.nextSerial())
        elif not seat.routeInputMethodKeyboard(clients, event) and event.state == 1 and
            seat.keys.trackKey(event.code, 1):
          clients.deliver(seat.keyboardFocus, event, seat.nextSerial())
  of keyboardModifiers:
    seat.modifiers = event
    if seat.routeInputMethodKeyboard(clients, event):
      seat.virtualKeyboardGrabSerial = seat.inputMethodGrabSerial
      seat.virtualModifiersChanged = true
    else:
      clients.deliver(seat.keyboardFocus, event, seat.nextSerial())

proc refreshInput*(scene: Scene, seat: Seat, clients: openArray[Client]) =
  if seat.sessionLocked != scene.sessionLocked or seat.lockClient != scene.lockClient:
    seat.sessionLocked = scene.sessionLocked
    seat.lockClient = scene.lockClient
    seat.hostGrab = false
    dismissPopups(clients, seat)
    seat.finishDrag(clients, false)
    clients.updateGrab(seat, true)
    scene.deactivateConstraint(seat, clients)
    seat.buttons.setLen(0)
    seat.buttonSerial = 0
    seat.discardDragButtons = false
    seat.switchingWindow = false
    seat.keys.setLen(0)
    seat.hardwareKeys.setLen(0)
    seat.hostKeys.setLen(0)
    seat.modifiers = InputEvent(kind: keyboardModifiers)
    scene.setCursorShape(1)
  if seat.popupGrabs.len > 0 and scene.modalTarget(seat.popupGrabs[0].layer) != nil:
    dismissPopups(clients, seat)
  refreshPointer(scene, seat, clients)
  if seat.drag != nil:
    refreshDrag(scene, seat, clients)
    if seat.drag == nil:
      refreshPointer(scene, seat, clients)
  refreshKeyboard(scene, seat, clients)
