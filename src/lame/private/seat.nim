## State shared by client connections on the virtual seat.

when defined(nimony):
  {.feature: "lenientnils".}
  import ./posixcompat as systemPosix
else:
  import std/posix as systemPosix

import std/oserrors
import ../[input, transport, wire]
import ./[activation, oscompat, pointerconstraint, scene, xdgshell]
import ./textinput
include ./errorpragmas

type
  KeymapStorage = object
    fd: cint = -1
    format, size: uint32

  Keymap = ref KeymapStorage

  DataSourceKind* = enum
    clipboardDataSource
    primaryDataSource
    controlDataSource

  DataSource* = ref object
    kind*: DataSourceKind
    clientId*: uint64
    id*, version*, actions*: uint32
    transport*: Transport
    mimeTypes*: seq[string]
    mimeBytes*: int
    used*, actionsSet*: bool

  DragOfferState* = enum
    dragEntered
    dragDropped
    dragFinished
    dragInvalidated

  DragOffer* = ref object
    source*: DataSource
    id*, version*, serial*, action*: uint32
    state*: DragOfferState
    accepted*: bool
    inAsk*: bool
    actionAnnounced*: bool

  DragSession* = ref object
    origin*, target*: Layer
    icon*: SurfaceIdentity
    source*: DataSource
    button*, deviceId*: uint32
    offer*: DragOffer

  WindowGrab* = object
    target*: Layer
    edges*: uint32 ## Zero represents an interactive move.
    pointerX*, pointerY*: int64
    bounds*: Rect

  PopupGrab* = object
    clientId*: uint64
    id*: uint32
    layer*: Layer

  PointerGesture* = object
    target*: Layer
    kind*: GestureKind
    time*: uint32

  InputMethodEventKind* = enum
    inputMethodEdit
    inputMethodKeyboard

  InputMethodEvent* = object
    case kind*: InputMethodEventKind
    of inputMethodEdit:
      batch*: TextInputBatch
    of inputMethodKeyboard:
      grabSerial*, keymapRevision*: uint64
      reset*: bool
      keyEvent*: InputEvent

  Seat* = ref object
    sessionLocked*: bool
    hostGrab*: bool
    lockClient*: uint64
    capabilities*, supported*: uint32
    pointerInside*, keyboardInside*: bool
    pointerX*, pointerY*: WireFixed
    pointerFocus*, keyboardFocus*, selected*, lockSelected*: Layer
    constraint*: PointerConstraint
    gesture*: PointerGesture
    buttons*: seq[uint32]
    keys*, hardwareKeys*, hostKeys*: seq[byte]
    modifiers*: InputEvent
    serial, pointerSerial*, keyboardSerial*: uint32
    buttonSerial*, serialButton*: uint32
    buttonX*, buttonY*: WireFixed
    windowGrab*: WindowGrab
    managerOp*: bool ## A window manager's pointer operation holds the pointer.
    managerOpX*, managerOpY*: WireFixed ## Where the operation started.
    popupGrabs*: seq[PopupGrab]
    activationTokens*: ActivationTokens
    textInputActive*: TextInputObject
    textInputGeneration*: uint64
    inputMethodClient*: uint64
    inputMethodGrabGeneration*, inputMethodGrabSerial*: uint64
    inputMethodEvents*: seq[InputMethodEvent]
    virtualKeys*: seq[uint32]
    virtualKeyTime*: uint32
    virtualKeyboardGrabSerial*: uint64
    virtualModifiersChanged*: bool
    keymapRevision*: uint64
    switchingWindow*: bool
    selection*, primarySelection*: DataSource
    primarySelectionSerial*: uint32
    drag*: DragSession
    discardDragButtons*: bool ## Suppress releases for buttons consumed by the drag.
    keymap: Keymap

const
  DragCopy* = 1'u32
  DragMove* = 2'u32
  DragAsk* = 4'u32
  DragActions* = DragCopy or DragMove or DragAsk

func pointerLocation*(seat: Seat): PointerLocation =
  (seat.pointerX, seat.pointerY)

func activeTextInput*(seat: Seat, scene: Scene): TextInputObject =
  if seat == nil or scene.sessionLocked or not scene.textInputEnabled:
    return nil
  let input = seat.textInputActive
  let focus = seat.keyboardFocus
  if input != nil and focus.visible() and focus.identity.alive and
      focus.identity.clientId == input.clientId:
    return input
  nil

proc endConstraint*(seat: Seat, scene: Scene, useHint = false) =
  let constraint = seat.constraint
  if useHint and seat.pointerInside and seat.pointerFocus == constraint.layer:
    let position = constraint.hintLocation(scene, seat.pointerLocation())
    seat.pointerX = position.x
    seat.pointerY = position.y
  if not constraint.persistent:
    constraint.defunct = true
  constraint.layer = nil
  seat.constraint = nil

proc `=destroy`(map: KeymapStorage) =
  if map.fd >= 0:
    discard systemPosix.close(map.fd)

proc `=wasMoved`(map: var KeymapStorage) =
  map.fd = -1

proc `=copy`(dest: var KeymapStorage, src: KeymapStorage) {.error.}
proc `=dup`(src: KeymapStorage): KeymapStorage {.error.}

proc saveKeymap*(seat: Seat, event: InputEvent) {.lameRaises.} =
  let fd = duplicateFd(event.fd)
  if fd < 0:
    failOs(osLastError())
  seat.keymap = Keymap(fd: fd, format: event.format, size: event.size)
  inc seat.keymapRevision

proc nextSerial*(seat: Seat): uint32 =
  inc seat.serial
  if seat.serial == 0:
    inc seat.serial
  seat.serial

proc clearKeymap*(seat: Seat) =
  seat.keymap = nil
  inc seat.keymapRevision

func keymap*(seat: Seat): InputEvent =
  if seat.keymap == nil:
    InputEvent(kind: keyboardKeymap, fd: -1)
  else:
    InputEvent(
      kind: keyboardKeymap,
      format: seat.keymap.format,
      size: seat.keymap.size,
      fd: seat.keymap.fd,
    )

proc matchesKeymap*(seat: Seat, format, size: uint32, fd: cint): bool =
  let host = seat.keymap()
  if host.fd < 0 or format != 1 or format != host.format or size != host.size or
      size == 0 or size > 1_048_576:
    return false
  var info = default(Stat)
  if fstat(fd, info) != 0 or not S_ISREG(info.st_mode) or info.st_size < Off(size):
    return false
  var hostBytes = default(array[4096, char])
  var suppliedBytes = default(array[4096, char])
  var position = 0
  while position < int(size):
    let count = min(hostBytes.len, int(size) - position)
    if pread(host.fd, addr hostBytes[0], count, Off(position)) != count or
        pread(fd, addr suppliedBytes[0], count, Off(position)) != count:
      return false
    for i in 0 ..< count:
      if hostBytes[i] != suppliedBytes[i]:
        return false
    position += count
  true

func localCoordinate*(position: WireFixed, origin: int64): WireFixed =
  # Clamp before scaling the origin so even a long sequence of offsets is safe.
  let pixel = int64(int32(position)) shr 8
  if origin < pixel - 8_388_608:
    return WireFixed(high(int32))
  if origin > pixel + 8_388_608:
    return WireFixed(low(int32))
  WireFixed(
    int32(
      clamp(
        int64(int32(position)) - origin * 256, int64(low(int32)), int64(high(int32))
      )
    )
  )
