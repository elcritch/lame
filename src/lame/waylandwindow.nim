## Shared-memory toplevel presentation for the Wayland examples.
## Adapted from the Weston simple-shm port.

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

{.feature: "lenientnils".}

import std/[envvars, files, options, oserrors, paths, syncio, tempfiles]
import ./[input, shm, transport, wire]
import ./private/[oscompat, posixcompat, shmpixels, textinput]
export TextInputHandler
include ./private/errorpragmas

const
  Display = 1'u32
  IdleInhibitInterface = "zwp_idle_inhibit_manager_v1"
  RelativePointerInterface = "zwp_relative_pointer_manager_v1"
  PointerGesturesInterface = "zwp_pointer_gestures_v1"
  CursorShapeInterface = "wp_cursor_shape_manager_v1"
  TextInputInterface = "zwp_text_input_manager_v3"

type
  Buffer = object
    id: uint32
    file: File
    width, height: int
    busy: bool

  WaylandWindow* = ref object
    peer: Transport
    runtime: string
    format: uint32
    nextId: uint32
    recycled: seq[uint32]
    registry, sync, compositor, shm, wmBase, surface, shell, toplevel, callback: uint32
    seat, seatName, seatVersion, pointerId, keyboardId, capabilities: uint32
    idleInhibitName, idleInhibitManager, idleInhibitor: uint32
    relativePointerName, relativePointerManager, relativePointerId: uint32
    gesturesName, gesturesManager, gesturesVersion: uint32
    gestureIds: array[GestureKind, uint32]
    hostGestureActive: bool
    hostGestureKind: GestureKind
    hostGestureTime: uint32
    cursorShapeManager, cursorShapeDevice, cursorShapeVersion: uint32
    cursorShape: uint32 = 1
    pointerSerial: uint32
    textInputName, textInputManager, textInputId, textInputBarrier: uint32
    textInputGeneration: uint64
    textInputFocus, textInputSent: bool
    textInputSerial: uint32
    textInputRectangle: Option[TextRectangle]
    textInputSerials: TextInputSerials
    textInputBatch: TextInputBatch
    retiredKeyboards: seq[uint32]
    cursorSurface: uint32
    cursorBuffer: Buffer
    pointerInside, keyboardInside: bool
    pointerX, pointerY: WireFixed
    pointerTime: uint32
    onInput: InputHandler
    onTextInput: TextInputHandler
    buffers: array[2, Buffer]
    scaled: seq[uint32]
    width, height, pendingWidth, pendingHeight: int
    hasFormat, configured, closed: bool
    time: uint32
    frames: int

proc ftruncate(fd: cint, size: Off): cint {.importc, header: "<unistd.h>".}
proc pwrite(
  fd: cint, data: pointer, size: int, offset: Off
): int {.importc, header: "<unistd.h>".}

proc connectDisplay(runtime: string): Transport {.lameRaises.} =
  let display = getEnv("WAYLAND_DISPLAY", "wayland-0")
  let socketPath =
    if display.len > 0 and display[0] == '/':
      display
    elif runtime.len > 0:
      runtime & "/" & display
    else:
      failWire("Set XDG_RUNTIME_DIR to connect to the Wayland display.")
  var address = default(Sockaddr_un)
  if socketPath.len >= address.sun_path.len or '\0' in socketPath:
    failWire("Invalid Wayland socket path")
  address = makeUnixAddr(socketPath)
  let sock = socket(AF_UNIX, SOCK_STREAM, 0)
  if cint(sock) < 0:
    failOs(osLastError())
  if connect(sock, cast[ptr SockAddr](addr address), SockLen(sizeof(address))) < 0:
    let error = osLastError()
    discard posixcompat.close(cint(sock))
    failOs(error, socketPath)
  newTransport(cint(sock))

proc allocateId(client: WaylandWindow): uint32 =
  if client.recycled.len > 0:
    result = client.recycled[client.recycled.high]
    client.recycled.setLen(client.recycled.high)
  else:
    result = client.nextId
    inc client.nextId

proc send(peer: Transport, request: var WireMessage) {.lameRaises.} =
  request.finishMessage()
  peer.enqueue(request.bytes, request.fds)

proc request(
    peer: Transport,
    sender: uint32,
    opcode: uint16,
    arguments: openArray[uint32] = [],
    descriptors: openArray[cint] = [],
) {.lameRaises.} =
  var msg = initWireMessage(sender, opcode)
  for argument in arguments:
    msg.addUint(argument)
  for fd in descriptors:
    msg.addFd(fd)
  peer.send(msg)

proc textRequest(
    client: WaylandWindow, sender: uint32, opcode: uint16, value: string
) {.lameRaises.} =
  var msg = initWireMessage(sender, opcode)
  msg.addString(value)
  client.peer.send(msg)

proc bindGlobal(
    client: WaylandWindow, global: uint32, interfaceName: string, version = 1'u32
): uint32 {.lameRaises.} =
  let id = client.allocateId()
  var msg = initWireMessage(client.registry, 0)
  msg.addUint(global)
  msg.addString(interfaceName)
  msg.addUint(version)
  msg.addObjectId(id)
  client.peer.send(msg)
  id

func supportsIdleInhibit*(client: WaylandWindow): bool =
  ## Whether the host currently offers idle inhibition.
  client.idleInhibitName != 0 and not client.closed

proc setIdleInhibited*(client: WaylandWindow, inhibited: bool) {.lameRaises.} =
  ## Requests upstream idle inhibition while this window is visible.
  if client.closed:
    return
  if inhibited:
    if client.idleInhibitName != 0 and client.idleInhibitor == 0:
      if client.idleInhibitManager == 0:
        client.idleInhibitManager =
          client.bindGlobal(client.idleInhibitName, IdleInhibitInterface)
      let id = client.allocateId()
      client.peer.request(client.idleInhibitManager, 1, [id, client.surface])
      client.idleInhibitor = id
  elif client.idleInhibitor != 0:
    client.peer.request(client.idleInhibitor, 0)
    client.idleInhibitor = 0

proc releaseIdleInhibit(client: WaylandWindow) {.lameRaises.} =
  if client.idleInhibitor != 0:
    client.peer.request(client.idleInhibitor, 0)
    client.idleInhibitor = 0
  if client.idleInhibitManager != 0:
    client.peer.request(client.idleInhibitManager, 0)
    client.idleInhibitManager = 0
  client.idleInhibitName = 0

proc showCursor(client: WaylandWindow, serial: uint32) {.lameRaises.}

func supportedCursorShapes*(client: WaylandWindow): uint32 =
  ## The cursor-shape protocol version available on the host. Zero uses the
  ## built-in arrow and still allows client-provided cursor images.
  client.cursorShapeVersion

proc setCursorShape*(client: WaylandWindow, shape: uint32) {.lameRaises.} =
  ## Selects the host cursor for this window. Zero hides it.
  if shape != client.cursorShape:
    client.cursorShape = shape
    if client.pointerInside:
      client.showCursor(client.pointerSerial)

proc updateCursorDevice(client: WaylandWindow) {.lameRaises.} =
  if client.pointerId != 0 and client.cursorShapeManager != 0:
    if client.cursorShapeDevice == 0:
      client.cursorShapeDevice = client.allocateId()
      client.peer.request(
        client.cursorShapeManager, 1, [client.cursorShapeDevice, client.pointerId]
      )
  elif client.cursorShapeDevice != 0:
    client.peer.request(client.cursorShapeDevice, 0)
    client.cursorShapeDevice = 0

func supportsRelativePointer*(client: WaylandWindow): bool =
  client.relativePointerName != 0 and not client.closed

proc updateRelativePointer(client: WaylandWindow) {.lameRaises.} =
  if client.relativePointerName != 0 and client.pointerId != 0:
    if client.relativePointerManager == 0:
      client.relativePointerManager =
        client.bindGlobal(client.relativePointerName, RelativePointerInterface)
    if client.relativePointerId == 0:
      client.relativePointerId = client.allocateId()
      client.peer.request(
        client.relativePointerManager, 1, [client.relativePointerId, client.pointerId]
      )
  elif client.relativePointerId != 0:
    client.peer.request(client.relativePointerId, 0)
    client.relativePointerId = 0

func supportsTextInput*(client: WaylandWindow): bool =
  ## The host has granted text-input focus to this window.
  client.textInputId != 0 and client.textInputFocus and not client.closed

proc retireTextInput(client: WaylandWindow) {.lameRaises.} =
  if client.textInputId != 0:
    if client.textInputSent and client.textInputFocus:
      client.peer.request(client.textInputId, 2)
      client.peer.request(client.textInputId, 7)
    client.peer.request(client.textInputId, 0)
    client.textInputId = 0
  client.textInputGeneration = 0
  client.textInputBarrier = 0
  client.textInputFocus = false
  client.textInputSent = false
  client.textInputBatch = TextInputBatch()
  client.textInputSerials = TextInputSerials()

proc updateTextInput(client: WaylandWindow) {.lameRaises.} =
  if client.textInputName != 0 and client.seat != 0 and client.keyboardId != 0:
    if client.textInputManager == 0:
      client.textInputManager =
        client.bindGlobal(client.textInputName, TextInputInterface)
    if client.textInputId == 0:
      client.textInputId = client.allocateId()
      client.peer.request(client.textInputManager, 1, [client.textInputId, client.seat])
  else:
    client.retireTextInput()

proc releaseTextInput(client: WaylandWindow) {.lameRaises.} =
  client.retireTextInput()
  if client.textInputManager != 0:
    client.peer.request(client.textInputManager, 0)
    client.textInputManager = 0
  client.textInputName = 0

proc setTextInput*(
    client: WaylandWindow, update: TextInputUpdate, width, height: Positive
) {.lameRaises.} =
  ## Applies the nested seat's field state to the host text-input object.
  if not client.supportsTextInput():
    return
  if client.textInputSent and client.textInputGeneration != update.generation:
    # Some hosts only send enter when their keyboard focus changes. Keep the
    # focused object and drain the disabled field before enabling its successor.
    client.peer.request(client.textInputId, 2)
    client.peer.request(client.textInputId, 7)
    client.textInputSerials.record(TextInputUpdate())
    client.textInputSerials.forgetPending()
    client.textInputBatch = TextInputBatch()
    client.textInputSent = false
    client.textInputBarrier = client.allocateId()
    client.peer.request(Display, 0, [client.textInputBarrier])
  client.textInputGeneration = update.generation
  if update.generation == 0 or client.textInputBarrier != 0:
    return
  let id = client.textInputId
  let fresh = not client.textInputSent
  let changed = fresh or update.serial != client.textInputSerial
  var rectangle = default(Option[TextRectangle])
  if update.fields.rectangle.isSome:
    rectangle = some(
      update.fields.rectangle.get().scaleRectangle(
        width, height, client.width, client.height
      )
    )
  let moved = rectangle != client.textInputRectangle
  if not changed and not moved:
    return
  if fresh:
    client.peer.request(id, 1)
  let fields = update.fields
  if changed:
    if fields.surrounding.isSome:
      let surrounding = fields.surrounding.get()
      var msg = initWireMessage(id, 3)
      msg.addString(surrounding.text)
      msg.addUint(cast[uint32](surrounding.cursor))
      msg.addUint(cast[uint32](surrounding.anchor))
      client.peer.send(msg)
    if fields.changeCause != 0:
      client.peer.request(id, 4, [fields.changeCause])
    if fields.content.isSome:
      let content = fields.content.get()
      client.peer.request(id, 5, [content.hint, content.purpose])
  if (changed or moved) and rectangle.isSome:
    let rect = rectangle.get()
    client.peer.request(
      id,
      6,
      [
        cast[uint32](rect.x),
        cast[uint32](rect.y),
        uint32(rect.width),
        uint32(rect.height),
      ],
    )
  client.peer.request(id, 7)
  client.textInputSerials.record(update)
  client.textInputSent = true
  client.textInputSerial = update.serial
  client.textInputRectangle = rectangle

proc handleTextInput(
    client: WaylandWindow, opcode: uint16, bytes: seq[byte]
) {.lameRaises.} =
  var pos = HeaderSize
  case opcode
  of 0, 1:
    let surface = bytes.readUint(pos)
    client.textInputFocus = opcode == 0 and surface == client.surface
    client.textInputSent = false
    client.textInputSerials.forgetPending()
    client.textInputBatch = TextInputBatch()
  of 2:
    let text = bytes.readNullableString(pos)
    let first = cast[int32](bytes.readUint(pos))
    let last = cast[int32](bytes.readUint(pos))
    client.textInputBatch.hasPreedit = true
    client.textInputBatch.preedit = text
    client.textInputBatch.cursorBegin = first
    client.textInputBatch.cursorEnd = last
  of 3:
    client.textInputBatch.hasCommit = true
    client.textInputBatch.committed = bytes.readNullableString(pos)
  of 4:
    client.textInputBatch.hasDelete = true
    client.textInputBatch.beforeLength = bytes.readUint(pos)
    client.textInputBatch.afterLength = bytes.readUint(pos)
  of 5:
    let serial = bytes.readUint(pos)
    var batch = move(client.textInputBatch)
    client.textInputBatch = TextInputBatch()
    if client.textInputFocus and client.textInputSent and client.textInputBarrier == 0 and
        client.textInputSerials.resolve(serial, batch) and
        batch.generation == client.textInputGeneration:
      client.onTextInput(batch)
  else:
    discard

proc emitInput(client: WaylandWindow, event: InputEvent) {.lameRaises.} =
  client.onInput(event, client.width, client.height)

func pointerGesturesVersion*(client: WaylandWindow): uint32 =
  ## The host's supported gesture protocol version, or zero when unavailable.
  if client.closed or client.seat == 0: 0'u32 else: client.gesturesVersion

proc releaseGestureDevices(client: WaylandWindow) {.lameRaises.} =
  for kind in low(GestureKind) .. high(GestureKind):
    let id = client.gestureIds[kind]
    if id != 0:
      client.peer.request(id, 0)
      client.gestureIds[kind] = 0

proc releaseGestureManager(client: WaylandWindow) {.lameRaises.} =
  client.releaseGestureDevices()
  if client.gesturesManager != 0 and client.gesturesVersion >= 2:
    client.peer.request(client.gesturesManager, 2)
  client.gesturesManager = 0
  client.gesturesName = 0
  client.gesturesVersion = 0

proc updateGestureDevices(client: WaylandWindow) {.lameRaises.} =
  if client.pointerId == 0:
    client.releaseGestureDevices()
  elif client.gesturesVersion != 0 and client.gestureIds[gestureSwipe] == 0:
    if client.gesturesManager == 0:
      client.gesturesManager = client.bindGlobal(
        client.gesturesName, PointerGesturesInterface, client.gesturesVersion
      )
    for kind in low(GestureKind) .. high(GestureKind):
      if kind != gestureHold or client.gesturesVersion >= 3:
        let opcode =
          case kind
          of gestureSwipe: 0'u16
          of gesturePinch: 1'u16
          of gestureHold: 3'u16
        let id = client.allocateId()
        client.peer.request(client.gesturesManager, opcode, [id, client.pointerId])
        client.gestureIds[kind] = id

proc cancelHostGesture(client: WaylandWindow) {.lameRaises.} =
  if client.hostGestureActive:
    client.hostGestureActive = false
    client.emitInput InputEvent(
      kind: pointerGesture,
      gesture: GestureEvent(
        kind: client.hostGestureKind,
        phase: gestureEnd,
        time: client.hostGestureTime,
        cancelled: true,
      ),
    )

proc handleGesture(
    client: WaylandWindow, kind: GestureKind, opcode: uint16, bytes: seq[byte]
) {.lameRaises.} =
  var pos = HeaderSize
  var event = GestureEvent(kind: kind)
  if opcode == 0:
    discard bytes.readUint(pos) # The nested seat issues its own serials.
    event.time = bytes.readUint(pos)
    if bytes.readUint(pos) != client.surface or not client.pointerInside:
      return
    event.fingers = bytes.readUint(pos)
    event.phase = gestureBegin
    client.hostGestureActive = true
    client.hostGestureKind = kind
  elif not client.hostGestureActive or client.hostGestureKind != kind:
    return
  elif opcode == 1 and kind != gestureHold:
    event.phase = gestureUpdate
    event.time = bytes.readUint(pos)
    event.dx = WireFixed(cast[int32](bytes.readUint(pos)))
    event.dy = WireFixed(cast[int32](bytes.readUint(pos)))
    if kind == gesturePinch:
      event.scale = WireFixed(cast[int32](bytes.readUint(pos)))
      event.rotation = WireFixed(cast[int32](bytes.readUint(pos)))
  elif (kind == gestureHold and opcode == 1) or (kind != gestureHold and opcode == 2):
    event.phase = gestureEnd
    discard bytes.readUint(pos)
    event.time = bytes.readUint(pos)
    event.cancelled = bytes.readUint(pos) != 0
    client.hostGestureActive = false
  else:
    return
  client.hostGestureTime = event.time
  client.emitInput InputEvent(kind: pointerGesture, gesture: event)

proc updateDevices(client: WaylandWindow, capabilities: uint32) {.lameRaises.} =
  let retained = capabilities and (SeatPointer or SeatKeyboard)
  if retained == client.capabilities:
    return
  if (retained and SeatPointer) != 0:
    if client.pointerId == 0:
      client.pointerId = client.allocateId()
      client.peer.request(client.seat, 0, [client.pointerId])
  else:
    if client.pointerId != 0 and client.seatVersion >= 3:
      client.peer.request(client.pointerId, 1)
    client.pointerId = 0
    client.pointerInside = false
    client.hostGestureActive = false
  client.updateRelativePointer()
  client.updateGestureDevices()
  client.updateCursorDevice()
  if (retained and SeatKeyboard) != 0:
    if client.keyboardId == 0:
      client.keyboardId = client.allocateId()
      client.peer.request(client.seat, 1, [client.keyboardId])
  else:
    if client.keyboardId != 0:
      client.retiredKeyboards.add(client.keyboardId)
      if client.seatVersion >= 3:
        client.peer.request(client.keyboardId, 0)
    client.keyboardId = 0
    client.keyboardInside = false
  client.capabilities = retained
  client.updateTextInput()
  client.emitInput(InputEvent(kind: seatCapabilities, capabilities: retained))

proc handlePointer(
    client: WaylandWindow, opcode: uint16, bytes: seq[byte]
) {.lameRaises.} =
  var pos = HeaderSize
  case opcode
  of 0:
    let serial = bytes.readUint(pos)
    if bytes.readUint(pos) == client.surface:
      client.pointerX = WireFixed(cast[int32](bytes.readUint(pos)))
      client.pointerY = WireFixed(cast[int32](bytes.readUint(pos)))
      client.pointerInside = true
      client.pointerSerial = serial
      client.showCursor(serial)
      client.emitInput(
        InputEvent(kind: pointerEnter, x: client.pointerX, y: client.pointerY)
      )
  of 1:
    discard bytes.readUint(pos)
    if bytes.readUint(pos) == client.surface and client.pointerInside:
      client.pointerInside = false
      client.hostGestureActive = false
      client.emitInput(InputEvent(kind: pointerLeave))
  of 2:
    if client.pointerInside:
      client.pointerTime = bytes.readUint(pos)
      client.pointerX = WireFixed(cast[int32](bytes.readUint(pos)))
      client.pointerY = WireFixed(cast[int32](bytes.readUint(pos)))
      client.emitInput(
        InputEvent(
          kind: pointerMotion,
          x: client.pointerX,
          y: client.pointerY,
          motionTime: client.pointerTime,
        )
      )
  of 3:
    if client.pointerInside:
      discard bytes.readUint(pos)
      client.emitInput(
        InputEvent(
          kind: pointerButton,
          time: bytes.readUint(pos),
          code: bytes.readUint(pos),
          state: bytes.readUint(pos),
        )
      )
  of 4:
    if client.pointerInside:
      client.emitInput(
        InputEvent(
          kind: pointerAxis,
          axisTime: bytes.readUint(pos),
          axis: bytes.readUint(pos),
          value: WireFixed(cast[int32](bytes.readUint(pos))),
        )
      )
  else:
    discard

proc handleKeyboard(
    client: WaylandWindow, opcode: uint16, bytes: seq[byte], packet: IncomingMessage
) {.lameRaises.} =
  var pos = HeaderSize
  case opcode
  of 0:
    client.emitInput(
      InputEvent(
        kind: keyboardKeymap,
        format: bytes.readUint(pos),
        size: bytes.readUint(pos),
        fd: packet.fds()[0],
      )
    )
  of 1:
    discard bytes.readUint(pos)
    if bytes.readUint(pos) == client.surface:
      client.keyboardInside = true
      client.emitInput(InputEvent(kind: keyboardEnter, keys: bytes.readArray(pos)))
  of 2:
    discard bytes.readUint(pos)
    if bytes.readUint(pos) == client.surface and client.keyboardInside:
      client.keyboardInside = false
      client.emitInput(InputEvent(kind: keyboardLeave))
  of 3:
    if client.keyboardInside:
      discard bytes.readUint(pos)
      client.emitInput(
        InputEvent(
          kind: keyboardKey,
          time: bytes.readUint(pos),
          code: bytes.readUint(pos),
          state: bytes.readUint(pos),
        )
      )
  of 4:
    discard bytes.readUint(pos)
    client.emitInput(
      InputEvent(
        kind: keyboardModifiers,
        depressed: bytes.readUint(pos),
        latched: bytes.readUint(pos),
        locked: bytes.readUint(pos),
        group: bytes.readUint(pos),
      )
    )
  else:
    discard

proc handleEvent(client: WaylandWindow, packet: IncomingMessage) {.lameRaises.} =
  let bytes = packet.bytes
  let header = peekHeader(bytes).get
  let sender = header.objectId
  let opcode = header.opcode
  var pos = HeaderSize
  if sender == Display:
    case opcode
    of 0:
      let objectId = bytes.readUint(pos)
      let code = bytes.readUint(pos)
      let message = bytes.readString(pos)
      failWire("Wayland error " & $code & " on object " & $objectId & ": " & message)
    of 1:
      let id = bytes.readUint(pos)
      for i in 0 ..< client.retiredKeyboards.len:
        if client.retiredKeyboards[i] == id:
          client.retiredKeyboards.delete(i)
          break
      client.recycled.add(id)
    else:
      discard
  elif sender == client.registry and opcode == 0:
    let global = bytes.readUint(pos)
    let name = bytes.readString(pos)
    let version = bytes.readUint(pos)
    if version >= 1:
      case name
      of "wl_compositor":
        if client.compositor == 0:
          client.compositor = client.bindGlobal(global, name)
      of "wl_shm":
        if client.shm == 0:
          client.shm = client.bindGlobal(global, name)
      of "xdg_wm_base":
        if client.wmBase == 0:
          client.wmBase = client.bindGlobal(global, name)
      of "wl_seat":
        if client.onInput != nil and client.seat == 0:
          client.seatName = global
          client.seatVersion = min(version, 5'u32)
          client.seat = client.bindGlobal(global, name, client.seatVersion)
      of IdleInhibitInterface:
        if client.idleInhibitName == 0:
          client.idleInhibitName = global
      of TextInputInterface:
        if client.onTextInput != nil and client.textInputName == 0:
          client.textInputName = global
          client.updateTextInput()
      of RelativePointerInterface:
        if client.onInput != nil and client.relativePointerName == 0:
          client.relativePointerName = global
          client.updateRelativePointer()
      of PointerGesturesInterface:
        if client.onInput != nil and client.gesturesName == 0:
          client.gesturesName = global
          client.gesturesVersion = min(version, 3'u32)
          client.updateGestureDevices()
      of CursorShapeInterface:
        if client.onInput != nil and client.cursorShapeManager == 0:
          client.cursorShapeVersion = min(version, 2'u32)
          client.cursorShapeManager =
            client.bindGlobal(global, name, client.cursorShapeVersion)
          client.updateCursorDevice()
      else:
        discard
  elif sender == client.registry and opcode == 1:
    let global = bytes.readUint(pos)
    if global == client.seatName:
      client.updateDevices(0)
      if client.seatVersion >= 5:
        client.peer.request(client.seat, 3)
      client.seat = 0
      client.seatName = 0
    elif global == client.idleInhibitName:
      client.releaseIdleInhibit()
    elif global == client.textInputName:
      client.releaseTextInput()
    elif global == client.relativePointerName:
      client.relativePointerName = 0
      client.updateRelativePointer()
      if client.relativePointerManager != 0:
        client.peer.request(client.relativePointerManager, 0)
        client.relativePointerManager = 0
    elif global == client.gesturesName:
      client.cancelHostGesture()
      client.releaseGestureManager()
  elif sender == client.seat and opcode == 0:
    client.updateDevices(bytes.readUint(pos))
  elif sender == client.pointerId:
    client.handlePointer(opcode, bytes)
  elif sender in client.gestureIds:
    for kind in low(GestureKind) .. high(GestureKind):
      if client.gestureIds[kind] == sender:
        client.handleGesture(kind, opcode, bytes)
        break
  elif sender == client.relativePointerId and opcode == 0 and client.pointerInside:
    let highTime = uint64(bytes.readUint(pos))
    let lowTime = uint64(bytes.readUint(pos))
    let dx = WireFixed(cast[int32](bytes.readUint(pos)))
    let dy = WireFixed(cast[int32](bytes.readUint(pos)))
    let dxUnaccel = WireFixed(cast[int32](bytes.readUint(pos)))
    let dyUnaccel = WireFixed(cast[int32](bytes.readUint(pos)))
    client.emitInput InputEvent(
      kind: pointerRelativeMotion,
      motionUsec: (highTime shl 32) or lowTime,
      dx: dx,
      dy: dy,
      dxUnaccel: dxUnaccel,
      dyUnaccel: dyUnaccel,
    )
  elif sender == client.textInputId:
    client.handleTextInput(opcode, bytes)
  elif sender == client.keyboardId:
    client.handleKeyboard(opcode, bytes, packet)
  elif sender == client.textInputBarrier and opcode == 0:
    client.textInputBarrier = 0
    client.textInputBatch = TextInputBatch()
  elif sender == client.sync and opcode == 0:
    client.sync = 0
  elif sender == client.shm and opcode == 0:
    if bytes.readUint(pos) == client.format:
      client.hasFormat = true
  elif sender == client.wmBase and opcode == 0:
    client.peer.request(client.wmBase, 3, [bytes.readUint(pos)])
  elif sender == client.toplevel:
    case opcode
    of 0:
      let width = int(cast[int32](bytes.readUint(pos)))
      let height = int(cast[int32](bytes.readUint(pos)))
      if width < 0 or height < 0 or width > MaxShmDimension or height > MaxShmDimension:
        failWire("Compositor requested an unsupported window size")
      let nextWidth = if width > 0: width else: client.pendingWidth
      let nextHeight = if height > 0: height else: client.pendingHeight
      if int64(nextWidth) * int64(nextHeight) > MaxShmFrameBytes div sizeof(uint32):
        failWire("Compositor requested a window that exceeds the frame size limit")
      client.pendingWidth = nextWidth
      client.pendingHeight = nextHeight
    of 1:
      client.closed = true
    else:
      discard
  elif sender == client.shell and opcode == 0:
    client.peer.request(client.shell, 4, [bytes.readUint(pos)])
    let resized =
      client.width != client.pendingWidth or client.height != client.pendingHeight
    client.width = client.pendingWidth
    client.height = client.pendingHeight
    client.configured = true
    if resized and client.pointerInside:
      client.emitInput(
        InputEvent(
          kind: pointerMotion,
          x: client.pointerX,
          y: client.pointerY,
          motionTime: client.pointerTime,
        )
      )
  elif sender == client.callback and opcode == 0:
    client.time = bytes.readUint(pos)
    client.callback = 0
    inc client.frames
  elif opcode == 0:
    for i in 0 ..< client.buffers.len:
      if sender == client.buffers[i].id:
        client.buffers[i].busy = false

proc dispatch*(client: WaylandWindow, timeoutMs = 0'i32) {.lameRaises.} =
  ## Flushes requests and receives events from the host compositor.
  if client.closed:
    return
  client.peer.flush()
  var watch = TPollfd(fd: client.peer.socketFd, events: POLLIN)
  if client.peer.wantsWrite:
    watch.events = watch.events or POLLOUT
  let ready = poll(addr watch, Tnfds(1), timeoutMs)
  if ready < 0:
    let error = osLastError()
    if error != OSErrorCode(EINTR):
      failOs(error)
  elif ready > 0:
    if (watch.revents and (POLLERR or POLLNVAL)) != 0:
      failWire("Wayland socket error")
    if (watch.revents and (POLLIN or POLLHUP)) != 0:
      let connected = client.peer.readAvailable()
      while true:
        let header = client.peer.peekHeader()
        if header.isNone:
          break
        let next = header.get
        let isKeymap =
          next.opcode == 0 and (
            next.objectId == client.keyboardId or
            next.objectId in client.retiredKeyboards
          )
        let message = client.peer.popMessage(if isKeymap: 1 else: 0)
        if message.isNone:
          break
        let packet = message.get
        try:
          client.handleEvent(packet)
        finally:
          packet.closeFds()
      if not connected and not client.closed:
        failWire("Wayland compositor disconnected")

proc roundTrip(client: WaylandWindow) {.lameRaises.} =
  client.sync = client.allocateId()
  client.peer.request(Display, 0, [client.sync])
  while client.sync != 0 and not client.closed:
    client.dispatch(100)

proc retire(peer: Transport, buffer: var Buffer) {.lameRaises.} =
  if buffer.id != 0:
    peer.request(buffer.id, 0)
    buffer.file.close()
    buffer = Buffer()

proc createBuffer(
    client: WaylandWindow, width, height: int, format: uint32
): Buffer {.lameRaises.} =
  let size = width * height * 4
  let temp =
    try:
      createTempFile("lame-window-", "", path(client.runtime))
    except ErrorCode as error:
      failWire("Unable to create the shared-memory file: " & $error)
  var complete = false
  defer:
    if not complete:
      temp.cfile.close()
  try:
    removeFile(temp.path)
  except ErrorCode as error:
    failWire("Unable to unlink the shared-memory file: " & $error)
  let fd = temp.cfile.getFileHandle()
  if ftruncate(fd, Off(size)) < 0:
    failOs(osLastError())
  let pool = client.allocateId()
  let buffer = client.allocateId()
  client.peer.request(client.shm, 0, [pool, uint32(size)], [fd])
  client.peer.request(
    pool, 0, [buffer, 0, uint32(width), uint32(height), uint32(width * 4), format]
  )
  client.peer.request(pool, 1)
  complete = true
  Buffer(id: buffer, file: temp.cfile, width: width, height: height)

proc writePixels(buffer: Buffer, pixels: seq[uint32]) {.lameRaises.} =
  let data = cast[ptr UncheckedArray[byte]](addr pixels[0])
  let size = pixels.len * 4
  let fd = buffer.file.getFileHandle()
  var written = 0
  while written < size:
    let count = pwrite(fd, addr data[written], size - written, Off(written))
    if count > 0:
      written += count
    elif count == 0:
      failIo("Shared-memory write made no progress")
    else:
      let error = osLastError()
      if error != OSErrorCode(EINTR):
        failOs(error)

proc showCursor(client: WaylandWindow, serial: uint32) {.lameRaises.} =
  if client.cursorShape == 0:
    client.peer.request(client.pointerId, 0, [serial, 0, 0, 0])
    return
  if client.cursorShapeDevice != 0:
    let maximum = if client.cursorShapeVersion >= 2: 36'u32 else: 34'u32
    let shape = if client.cursorShape <= maximum: client.cursorShape else: 1'u32
    client.peer.request(client.cursorShapeDevice, 1, [serial, shape])
    return
  let first = client.cursorSurface == 0
  if first:
    const
      width = 16
      height = 20
    client.cursorBuffer = client.createBuffer(width, height, ShmArgb8888)
    var pixels = newSeq[uint32](width * height)
    for y in 0 ..< 16:
      let right = min(y div 2 + 1, 16 - y)
      for x in 0 ..< right:
        pixels[y * width + x] =
          if x == 0 or x == right - 1: 0xff202020'u32 else: 0xffffffff'u32
    for y in 12 ..< 19:
      let left = 2 + (y - 12) div 2
      pixels[y * width + left] = 0xff202020'u32
      pixels[y * width + left + 1] = 0xffffffff'u32
      pixels[y * width + left + 2] = 0xff202020'u32
    when defined(bigEndian):
      let frame = ShmFrame(width: width, height: height, pixels: pixels)
      var encoded: seq[uint32]
      if not scaleShmPixels(frame, width, height, encoded):
        failWire("Unable to allocate the cursor image")
      client.cursorBuffer.writePixels(encoded)
    else:
      client.cursorBuffer.writePixels(pixels)
    client.cursorSurface = client.allocateId()
    client.peer.request(client.compositor, 0, [client.cursorSurface])
  client.peer.request(client.pointerId, 0, [serial, client.cursorSurface, 0, 0])
  if first:
    client.peer.request(client.cursorSurface, 1, [client.cursorBuffer.id, 0, 0])
    client.peer.request(client.cursorSurface, 2, [0'u32, 0, 16, 20])
    client.peer.request(client.cursorSurface, 6)

proc openWaylandWindow*(
    width, height: Positive,
    title, appId: string,
    format = ShmArgb8888,
    onInput: InputHandler = nil,
    onTextInput: TextInputHandler = nil,
): WaylandWindow {.lameRaises.} =
  ## Opens a toplevel on the Wayland display named in the environment.
  ## With `onInput`, forwards events from the first host seat for this window.
  if width > MaxShmDimension or height > MaxShmDimension or
      int64(width) * int64(height) > MaxShmFrameBytes div sizeof(uint32):
    failWire("Requested window exceeds the frame size limit")
  if format != ShmArgb8888 and format != ShmXrgb8888:
    failWire("Requested window format is unsupported")
  let runtime = getEnv("XDG_RUNTIME_DIR")
  let client = WaylandWindow(
    peer: connectDisplay(runtime),
    runtime: runtime,
    format: format,
    onInput: onInput,
    onTextInput: onTextInput,
    nextId: 2,
    width: int(width),
    height: int(height),
    pendingWidth: int(width),
    pendingHeight: int(height),
  )
  var opened = false
  defer:
    if not opened:
      client.peer.close()

  client.registry = client.allocateId()
  client.peer.request(Display, 1, [client.registry])
  client.roundTrip()
  if client.compositor == 0 or client.shm == 0 or client.wmBase == 0:
    failWire("Compositor must advertise wl_compositor, wl_shm, and xdg_wm_base")
  client.roundTrip()
  if not client.hasFormat:
    failWire("Compositor does not advertise the requested shared-memory format")

  client.surface = client.allocateId()
  client.shell = client.allocateId()
  client.toplevel = client.allocateId()
  client.peer.request(client.compositor, 0, [client.surface])
  client.peer.request(client.wmBase, 2, [client.shell, client.surface])
  client.peer.request(client.shell, 1, [client.toplevel])
  client.textRequest(client.toplevel, 2, title)
  client.textRequest(client.toplevel, 3, appId)
  client.peer.request(client.surface, 6)
  opened = true
  result = client

func width*(client: WaylandWindow): int =
  client.width
func height*(client: WaylandWindow): int =
  client.height
func closed*(client: WaylandWindow): bool =
  client.closed
func frames*(client: WaylandWindow): int =
  client.frames
func frameTime*(client: WaylandWindow): uint32 =
  client.time

func availableBuffer(client: WaylandWindow): int =
  if client.configured and not client.closed and client.callback == 0:
    for i in 0 ..< client.buffers.len:
      if not client.buffers[i].busy:
        return i
  -1

func canPresent*(client: WaylandWindow): bool =
  ## True when a frame can be submitted without waiting for a host callback.
  client.availableBuffer() >= 0

proc present*(client: WaylandWindow, frame: ShmFrame): bool {.lameRaises.} =
  ## Submits a premultiplied ARGB snapshot, scaled to the current host size.
  ## Returns false while the host is preparing the next frame.
  let index = client.availableBuffer()
  if index < 0:
    return false
  if frame.width <= 0 or frame.height <= 0 or frame.width > MaxShmDimension or
      frame.height > MaxShmDimension or frame.pixels.len != frame.width * frame.height:
    failWire("Invalid frame dimensions")

  if client.buffers[index].width != client.width or
      client.buffers[index].height != client.height:
    client.peer.retire(client.buffers[index])
    client.buffers[index] =
      client.createBuffer(client.width, client.height, client.format)
  let buffer = client.buffers[index]
  if frame.width == client.width and frame.height == client.height and
      not defined(bigEndian):
    buffer.writePixels(frame.pixels)
  else:
    if not scaleShmPixels(frame, client.width, client.height, client.scaled):
      failWire("Unable to allocate the scaled framebuffer")
    buffer.writePixels(client.scaled)

  client.peer.request(client.surface, 1, [buffer.id, 0, 0])
  client.peer.request(
    client.surface, 2, [0'u32, 0, uint32(client.width), uint32(client.height)]
  )
  client.callback = client.allocateId()
  client.peer.request(client.surface, 3, [client.callback])
  client.peer.request(client.surface, 6)
  client.buffers[index].busy = true
  client.peer.flush()
  true

proc close*(client: WaylandWindow) =
  ## Releases the window and its shared-memory resources.
  if client == nil:
    return
  defer:
    if client.cursorBuffer.id != 0:
      client.cursorBuffer.file.close()
      client.cursorBuffer = Buffer()
    for i in 0 ..< client.buffers.len:
      if client.buffers[i].id != 0:
        client.buffers[i].file.close()
        client.buffers[i] = Buffer()
    client.peer.close()
    client.closed = true
  if client.peer.socketFd >= 0:
    try:
      client.releaseIdleInhibit()
      client.releaseGestureManager()
      if client.cursorShapeDevice != 0:
        client.peer.request(client.cursorShapeDevice, 0)
      if client.cursorShapeManager != 0:
        client.peer.request(client.cursorShapeManager, 0)
      client.releaseTextInput()
      client.peer.request(client.toplevel, 0)
      client.peer.request(client.shell, 0)
      client.peer.request(client.surface, 0)
      let peer = client.peer
      if client.cursorSurface != 0:
        peer.request(client.cursorSurface, 0)
        peer.retire(client.cursorBuffer)
      for i in 0 ..< client.buffers.len:
        peer.retire(client.buffers[i])
      client.peer.request(client.wmBase, 0)
      client.peer.flush()
    except LameError:
      discard # The host can disconnect before processing window teardown.
