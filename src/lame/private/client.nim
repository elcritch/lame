## Protocol objects and request dispatch for one client connection.

when defined(nimony):
  {.feature: "lenientnils".}

import std/[options, tables]
import ../[input, protocol, shm, transport, wire]
import ./[scene, seat, xdgshell]
when not defined(nimony):
  import ./errors
include ./errorpragmas

type
  SurfaceCommit* = object
    ## A new attachment on a core surface. Object IDs are local to the client.
    ## An empty frame means that the client detached its buffer.
    clientId*: uint64
    surfaceId*: uint32
    x*, y*: int32
    frame*: Option[ShmFrame]

  CommitHandler* = proc(commit: SurfaceCommit) {.closure, raises: [].}

  Kind = enum
    display = "wl_display"
    registry = "wl_registry"
    callback = "wl_callback"
    output = "wl_output"
    compositor = "wl_compositor"
    surface = "wl_surface"
    region = "wl_region"
    shmGlobal = "wl_shm"
    shmPool = "wl_shm_pool"
    buffer = "wl_buffer"
    inputSeat = "wl_seat"
    inputPointer = "wl_pointer"
    inputKeyboard = "wl_keyboard"
    xdgWmBase = "xdg_wm_base"
    xdgSurface = "xdg_surface"
    xdgToplevel = "xdg_toplevel"
    xdgPositioner = "xdg_positioner"
    xdgPopup = "xdg_popup"

  SurfaceRole = enum
    noRole
    toplevelRole
    popupRole
    cursorRole

  Resource = ref object
    id, version: uint32
    case kind: Kind
    of shmPool:
      pool: ShmPool
    of buffer:
      storage: ShmBuffer
    of region:
      inputBounds: InputRegion
      inputBoundsShared: bool
    of surface:
      attaching, hasBuffer: bool
      role: SurfaceRole
      pendingBuffer: Resource
      x, y: int32
      pendingFrames, committedFrames: seq[uint32]
      xdgSurfaceId, roleId: uint32
      mapping: XdgMapping
      pendingGeometry, geometry: Option[Rect]
      content: Rect
      windowX, windowY: int64
      layer: Layer
      identity: SurfaceIdentity
      pendingInputRegion, activeInputRegion: InputRegion
      inputRegionChanged: bool
    of xdgWmBase:
      shellSurfaces: int
    of xdgSurface:
      wmBase, coreSurface: Resource
    of xdgToplevel, xdgPopup:
      shellSurface: Resource
      popupParent, popupRoot: Resource
      popupRules: XdgPositioner
      dismissed: bool
    of xdgPositioner:
      positioner: XdgPositioner
    else:
      discard

  Client* = ref object
    id: uint64
    nextObject, configureSerial: uint32
    transport*: Transport
    objects: Table[uint32, Resource]
    bufferedWork*, closing*: bool
    eof, experimentalXdgShell: bool
    mappedSurfaces, popupStack: seq[Resource]
    scene: Scene
    seat: Seat
    seats, pointers, keyboards: seq[uint32]

when defined(nimony):
  type ProtocolError = ref object of LameError
    objectId, code: uint32

else:
  type ProtocolError = object of CatchableError
    objectId, code: uint32

const
  globals = [compositor, shmGlobal, output, xdgWmBase, inputSeat]
  WlDefunctRole = 4'u32
  maxObjects = 4096
  requestsPerStep = 32

proc fail(objectId, code: uint32, message: string) {.lameRaises, noreturn.} =
  when defined(nimony):
    raise ProtocolError(msg: message, objectId: objectId, code: code)
  else:
    let error = newException(ProtocolError, message)
    error.objectId = objectId
    error.code = code
    raise error

proc register(
    c: Client, id: uint32, kind: Kind, version = 1'u32
): Resource {.lameRaises.} =
  if id == 0 or id > c.nextObject or id >= 0xff00_0000'u32 or id in c.objects:
    fail(1, 0, "invalid new object ID " & $id)
  if c.objects.len >= maxObjects:
    fail(1, 2, "client object limit reached")
  result = Resource(id: id, kind: kind, version: version)
  c.objects[id] = result
  if id == c.nextObject:
    inc c.nextObject

proc newClient*(
    id: uint64,
    transport: Transport,
    scene: Scene,
    experimentalXdgShell: bool,
    seat: Seat = nil,
): Client {.lameRaises.} =
  result = Client(
    id: id,
    nextObject: 1,
    transport: transport,
    scene: scene,
    experimentalXdgShell: experimentalXdgShell,
    seat: seat,
  )
  discard result.register(1, display)

proc lookup(c: Client, id: uint32): Resource {.lameRaises.} =
  result = c.objects.getOrDefault(id)
  if result == nil:
    fail(1, 0, "unknown object " & $id)

proc nullable(c: Client, id: uint32, kind: Kind): Resource {.lameRaises.} =
  result = nil
  if id != 0:
    result = c.objects.getOrDefault(id)
    if result == nil or result.kind != kind:
      fail(1, 1, "expected " & $kind & " for object " & $id)

proc send(c: Client, event: WireMessage) {.lameRaises, inline.} =
  c.transport.enqueue(event.bytes, event.fds)

when defined(nimony):
  {.pragma: untypedTemplate, untyped.}
else:
  {.pragma: untypedTemplate.}

template decode(
    packet: IncomingMessage, decoder: untyped
): untyped {.untypedTemplate.} =
  decoder(packet.bytes, packet.fds)

proc retire(c: Client, id: uint32) {.lameRaises.} =
  c.objects.del(id)
  c.send encodeWlDisplayDeleteId(1, id)

func advertises(c: Client, kind: Kind): bool =
  case kind
  of xdgWmBase:
    c.experimentalXdgShell
  of inputSeat:
    c.seat != nil
  else:
    true

proc bindGlobal(c: Client, packet: IncomingMessage, resource: Resource) {.lameRaises.} =
  let request = decodeWlRegistryBind(packet.bytes, packet.fds)
  if request.name == 0 or request.name > uint32(globals.len):
    fail(resource.id, 0, "unknown registry global " & $request.name)
  let kind = globals[int(request.name) - 1]
  if not c.advertises(kind):
    fail(resource.id, 0, "unknown registry global " & $request.name)
  if request.id.interfaceName != $kind or request.id.version != 1:
    fail(resource.id, 0, "invalid interface or version for " & $kind)
  let id = request.id.id
  discard c.register(id, kind, request.id.version)
  case kind
  of output:
    c.send encodeWlOutputGeometry(id, 0, 0, 0, 0, 0, "Lame", "Virtual output", 0)
    c.send encodeWlOutputMode(id, 3, c.scene.width, c.scene.height, 60_000)
  of shmGlobal:
    c.send encodeWlShmFormat(id, ShmArgb8888)
    c.send encodeWlShmFormat(id, ShmXrgb8888)
  of inputSeat:
    c.seats.add(id)
    c.send encodeWlSeatCapabilities(id, c.seat.capabilities)
  else:
    discard

func windowGeometry(core: Resource): Rect =
  core.geometry.get(core.content)

proc applyGeometry(core: Resource) {.lameRaises.} =
  if core.layer != nil:
    if core.pendingGeometry.isSome:
      let bounds = intersect(core.content, core.pendingGeometry.get)
      if bounds.width == 0 or bounds.height == 0:
        fail(
          core.xdgSurfaceId, XdgInvalidSize, "window geometry falls outside the buffer"
        )
      core.geometry = some(bounds)
      core.pendingGeometry = default(Option[Rect])
    let bounds = core.windowGeometry()
    core.layer.x = core.windowX + core.content.x - bounds.x
    core.layer.y = core.windowY + core.content.y - bounds.y
    core.layer.originX = core.windowX - bounds.x
    core.layer.originY = core.windowY - bounds.y
    core.layer.inputRegion = core.activeInputRegion

proc commitAttachment(
    c: Client, resource: Resource, parent: Layer, onCommit: CommitHandler
) {.lameRaises.} =
  if not resource.attaching:
    resource.applyGeometry()
    return
  let attached = resource.pendingBuffer
  var commit =
    SurfaceCommit(clientId: c.id, surfaceId: resource.id, x: resource.x, y: resource.y)
  if attached != nil:
    # A client may destroy a buffer after attach and reuse its numeric ID.
    let live = c.objects.getOrDefault(attached.id) == attached
    var frame = ShmFrame()
    try:
      frame = readFrame(attached.storage)
    except ShmError as err:
      if live:
        fail(attached.id, err.code, err.msg)
      fail(1, 3, "unable to read a destroyed buffer: " & err.msg)
    if onCommit != nil:
      commit.frame = some(frame)
    if resource.mapping.isMapped:
      resource.content = Rect(
        x: resource.content.x + int64(resource.x),
        y: resource.content.y + int64(resource.y),
        width: int64(frame.width),
        height: int64(frame.height),
      )
      if not c.scene.setFrame(resource.layer, parent, frame):
        fail(1, 2, "display surface memory limit reached")
      resource.layer.identity = resource.identity
      resource.applyGeometry()
    if live:
      c.send encodeWlBufferRelease(attached.id)
  resource.hasBuffer = attached != nil
  resource.attaching = false
  resource.pendingBuffer = nil
  if onCommit != nil:
    onCommit(commit)

proc unmap(c: Client, resource: Resource) =
  if resource.mapping.isMapped:
    for i in 0 ..< c.mappedSurfaces.len:
      if c.mappedSurfaces[i] == resource:
        c.mappedSurfaces.delete(i)
        break
  c.scene.remove(resource.layer)
  resource.content = Rect()
  resource.mapping.commitBuffer(false)

proc descendsFrom(c: Client, popup, ancestor: Resource): bool =
  var parent = popup.popupParent
  while parent != nil:
    if parent == ancestor:
      return true
    if parent.role != popupRole:
      break
    let role = c.objects.getOrDefault(parent.roleId)
    if role == nil:
      break
    parent = role.popupParent
  false

proc dismissPopup(c: Client, popup: Resource) {.lameRaises.} =
  if not popup.dismissed:
    let core = popup.shellSurface.coreSurface
    c.unmap(core)
    core.mapping = XdgMapping()
    core.hasBuffer = false
    core.attaching = false
    core.pendingBuffer = nil
    popup.dismissed = true
    c.send encodeXdgPopupPopupDone(popup.id)

proc dismissChildren(c: Client, core: Resource) {.lameRaises.} =
  for i in countdown(c.popupStack.high, 0):
    let popup = c.popupStack[i]
    if c.descendsFrom(popup, core):
      c.dismissPopup(popup)

proc requireTopmost(c: Client, popup: Resource, mappedOnly = false) {.lameRaises.} =
  for i in countdown(c.popupStack.high, 0):
    let candidate = c.popupStack[i]
    if candidate == popup:
      return
    if candidate.popupRoot == popup.popupRoot and
        (not mappedOnly or candidate.shellSurface.coreSurface.mapping.isMapped):
      fail(
        popup.shellSurface.wmBase.id, XdgNotTopmostPopup, "popup is below another popup"
      )

proc sendConfigure(c: Client, core, popup: Resource) {.lameRaises.} =
  if popup == nil:
    c.send encodeXdgToplevelConfigure(core.roleId, 0, 0, [])
  else:
    let parent = popup.popupParent
    let wmId = popup.shellSurface.wmBase.id
    if not parent.mapping.isMapped:
      fail(wmId, XdgInvalidPopupParent, "popup parent must be mapped")
    let geometry = parent.windowGeometry()
    if not popup.popupRules.anchorFits(geometry):
      fail(
        wmId, XdgInvalidPositioner, "popup anchor rectangle falls outside its parent"
      )

    let rect = popup.popupRules.placePopup(
      parent.windowX, parent.windowY, c.scene.width, c.scene.height
    )
    if not rect.adjacent(geometry) or rect.x < int64(low(int32)) or
        rect.x > int64(high(int32)) or rect.y < int64(low(int32)) or
        rect.y > int64(high(int32)):
      fail(wmId, XdgInvalidPositioner, "popup placement must touch its parent")
    core.windowX = parent.windowX + rect.x
    core.windowY = parent.windowY + rect.y
    c.send encodeXdgPopupConfigure(
      popup.id, int32(rect.x), int32(rect.y), int32(rect.width), int32(rect.height)
    )

  if c.seat == nil:
    inc c.configureSerial
    if c.configureSerial == 0:
      inc c.configureSerial
  else:
    c.configureSerial = c.seat.nextSerial()
  c.send encodeXdgSurfaceConfigure(core.xdgSurfaceId, c.configureSerial)
  core.mapping.sentConfigure(c.configureSerial)

proc commitSurface(
    c: Client, resource: Resource, onCommit: CommitHandler
) {.lameRaises.} =
  if resource.inputRegionChanged:
    resource.activeInputRegion = resource.pendingInputRegion
    resource.pendingInputRegion = nil
    resource.inputRegionChanged = false
  var parentLayer: Layer = nil
  if resource.xdgSurfaceId != 0:
    if resource.roleId == 0:
      fail(resource.xdgSurfaceId, XdgNotConstructed, "xdg_surface has no role object")
    let popup =
      if resource.role == popupRole:
        c.lookup(resource.roleId)
      else:
        nil
    if popup == nil or not popup.dismissed:
      if resource.mapping.needsConfigure:
        c.sendConfigure(resource, popup)
      elif resource.attaching:
        if resource.pendingBuffer == nil:
          if resource.mapping.isMapped:
            c.dismissChildren(resource)
            if popup != nil:
              # A popup role can be configured only once at version 1.
              c.dismissPopup(popup)
              resource.attaching = true
            else:
              c.unmap(resource)
        else:
          if popup != nil:
            if not popup.popupParent.mapping.isMapped:
              fail(
                popup.shellSurface.wmBase.id, XdgInvalidPopupParent,
                "popup parent is unmapped",
              )
            parentLayer = popup.popupParent.layer
          if not resource.mapping.isMapped:
            if popup != nil:
              c.requireTopmost(popup, mappedOnly = true)
            c.mappedSurfaces.add(resource)
          resource.mapping.commitBuffer(true)
  for i in 0 ..< resource.pendingFrames.len:
    resource.committedFrames.add(resource.pendingFrames[i])
  resource.pendingFrames.setLen(0)
  c.commitAttachment(resource, parentLayer, onCommit)

proc retireFrameCallbacks(c: Client, core: Resource) {.lameRaises.} =
  for i in 0 ..< core.committedFrames.len:
    c.retire(core.committedFrames[i])
  for i in 0 ..< core.pendingFrames.len:
    c.retire(core.pendingFrames[i])
  core.committedFrames.setLen(0)
  core.pendingFrames.setLen(0)

proc handleXdgWmBase(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeXdgWmBaseDestroy)
    if resource.shellSurfaces != 0:
      fail(
        resource.id, XdgDefunctSurfaces,
        "destroy xdg_surface objects before xdg_wm_base",
      )
    c.retire(resource.id)
  of "create_positioner":
    let req = packet.decode(decodeXdgWmBaseCreatePositioner)
    discard c.register(req.id, xdgPositioner, resource.version)
  of "get_xdg_surface":
    let req = packet.decode(decodeXdgWmBaseGetXdgSurface)
    let core = c.nullable(req.surface, surface)
    if core.xdgSurfaceId != 0 or core.role != noRole:
      fail(resource.id, XdgRole, "wl_surface already has a shell surface or role")
    if core.hasBuffer or core.pendingBuffer != nil:
      fail(resource.id, XdgInvalidSurfaceState, "wl_surface already has a buffer")
    let shell = c.register(req.id, xdgSurface, resource.version)
    shell.wmBase = resource
    shell.coreSurface = core
    core.xdgSurfaceId = shell.id
    inc resource.shellSurfaces
  of "pong":
    discard packet.decode(decodeXdgWmBasePong)
  else:
    fail(resource.id, 1, "unsupported xdg_wm_base request")

proc handlePositioner(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeXdgPositionerDestroy)
    c.retire(resource.id)
  of "set_size":
    let req = packet.decode(decodeXdgPositionerSetSize)
    if req.width <= 0 or req.height <= 0:
      fail(resource.id, 0, "popup size must be positive")
    resource.positioner.width = int64(req.width)
    resource.positioner.height = int64(req.height)
  of "set_anchor_rect":
    let req = packet.decode(decodeXdgPositionerSetAnchorRect)
    if req.width < 0 or req.height < 0:
      fail(resource.id, 0, "popup anchor rectangle cannot be negative")
    resource.positioner.anchorRect = Rect(
      x: int64(req.x),
      y: int64(req.y),
      width: int64(req.width),
      height: int64(req.height),
    )
  of "set_anchor":
    let req = packet.decode(decodeXdgPositionerSetAnchor)
    if req.anchor > 8:
      fail(resource.id, 0, "invalid popup anchor")
    resource.positioner.anchor = req.anchor
  of "set_gravity":
    let req = packet.decode(decodeXdgPositionerSetGravity)
    if req.gravity > 8:
      fail(resource.id, 0, "invalid popup gravity")
    resource.positioner.gravity = req.gravity
  of "set_constraint_adjustment":
    let req = packet.decode(decodeXdgPositionerSetConstraintAdjustment)
    if req.constraintAdjustment > 63:
      fail(resource.id, 0, "invalid popup adjustment flags")
    resource.positioner.adjustments = req.constraintAdjustment
  of "set_offset":
    let req = packet.decode(decodeXdgPositionerSetOffset)
    resource.positioner.offsetX = int64(req.x)
    resource.positioner.offsetY = int64(req.y)
  else:
    fail(1, 1, "unknown request at the bound positioner version")

proc createPopup(
    c: Client, shell: Resource, req: XdgSurfaceGetPopupRequest
) {.lameRaises.} =
  let core = shell.coreSurface
  if core.roleId != 0 or core.role == toplevelRole:
    fail(shell.id, XdgAlreadyConstructed, "xdg_surface already has a role")
  let parentShell = c.nullable(req.parent, xdgSurface)
  let wmId = shell.wmBase.id
  if parentShell == nil or parentShell == shell or parentShell.coreSurface.roleId == 0:
    fail(wmId, XdgInvalidPopupParent, "popup requires a parent with a role")
  let parent = parentShell.coreSurface
  let rules = c.nullable(req.positioner, xdgPositioner).positioner
  if not rules.complete:
    fail(
      wmId, XdgInvalidPositioner, "popup positioner needs a size and anchor rectangle"
    )

  let root =
    if parent.role == popupRole:
      c.lookup(parent.roleId).popupRoot
    else:
      parent
  let popup = c.register(req.id, xdgPopup, shell.version)
  popup.shellSurface = shell
  popup.popupParent = parent
  popup.popupRoot = root
  popup.popupRules = rules
  core.roleId = popup.id
  core.role = popupRole
  c.popupStack.add(popup)

proc handleXdgSurface(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let core = resource.coreSurface
  case name
  of "destroy":
    discard packet.decode(decodeXdgSurfaceDestroy)
    if core.roleId != 0:
      fail(resource.id, XdgDefunctRole, "destroy xdg_toplevel before xdg_surface")
    core.xdgSurfaceId = 0
    core.geometry = default(Option[Rect])
    core.pendingGeometry = default(Option[Rect])
    dec resource.wmBase.shellSurfaces
    c.retire(resource.id)
  of "get_toplevel":
    let req = packet.decode(decodeXdgSurfaceGetToplevel)
    if core.roleId != 0 or core.role == popupRole:
      fail(resource.id, XdgAlreadyConstructed, "xdg_surface already has a role")
    let toplevel = c.register(req.id, xdgToplevel, resource.version)
    toplevel.shellSurface = resource
    core.roleId = toplevel.id
    core.role = toplevelRole
  of "get_popup":
    c.createPopup(resource, packet.decode(decodeXdgSurfaceGetPopup))
  of "ack_configure", "set_window_geometry":
    if core.roleId == 0:
      fail(resource.id, XdgNotConstructed, "xdg_surface has no role object")
    if name == "ack_configure":
      let req = packet.decode(decodeXdgSurfaceAckConfigure)
      if not core.mapping.acknowledge(req.serial):
        fail(resource.id, XdgInvalidSerial, "unknown or consumed configure serial")
    else:
      let req = packet.decode(decodeXdgSurfaceSetWindowGeometry)
      if req.width <= 0 or req.height <= 0:
        fail(
          resource.id, XdgInvalidSize, "window geometry must have positive dimensions"
        )
      core.pendingGeometry = some(
        Rect(
          x: int64(req.x),
          y: int64(req.y),
          width: int64(req.width),
          height: int64(req.height),
        )
      )
  else:
    fail(1, 1, "unknown request at the bound xdg_surface version")

proc destroyRole(c: Client, resource: Resource) {.lameRaises.} =
  let core = resource.shellSurface.coreSurface
  c.dismissChildren(core)
  c.unmap(core)
  core.mapping = XdgMapping()
  core.roleId = 0
  core.attaching = false
  core.pendingBuffer = nil
  core.hasBuffer = false
  c.retireFrameCallbacks(core)
  c.retire(resource.id)

proc handleXdgToplevel(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeXdgToplevelDestroy)
    c.destroyRole(resource)
  of "set_title":
    discard packet.decode(decodeXdgToplevelSetTitle)
  of "set_app_id":
    discard packet.decode(decodeXdgToplevelSetAppId)
  else:
    fail(1, 1, "unsupported experimental xdg_toplevel request")

proc handlePopup(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeXdgPopupDestroy)
    c.requireTopmost(resource)
    c.destroyRole(resource)
    for i in 0 ..< c.popupStack.len:
      if c.popupStack[i] == resource:
        c.popupStack.delete(i)
        break
  of "grab":
    let req = packet.decode(decodeXdgPopupGrab)
    let boundSeat = c.lookup(req.seat)
    if boundSeat.kind != inputSeat:
      fail(1, 0, "popup grab does not reference a seat")
    fail(resource.id, 0, "popup grabs are unsupported")
  else:
    fail(1, 1, "unknown request at the bound popup version")

proc clearMapped(c: Client) =
  for i in 0 ..< c.mappedSurfaces.len:
    c.scene.remove(c.mappedSurfaces[i].layer)
  c.mappedSurfaces.setLen(0)
  c.popupStack.setLen(0)

proc close*(c: Client) =
  c.clearMapped()
  c.transport.close()

func owns*(c: Client, target: Layer): bool =
  target != nil and target.identity != nil and target.identity.alive and
    target.identity.clientId == c.id and not c.closing

proc sendDevice(
    c: Client, id: uint32, event: InputEvent, target: Layer, serial: uint32
) {.lameRaises.} =
  case event.kind
  of seatCapabilities:
    c.send encodeWlSeatCapabilities(id, event.capabilities)
  of pointerEnter:
    c.send encodeWlPointerEnter(
      id,
      serial,
      target.identity.surfaceId,
      localCoordinate(event.x, target.originX),
      localCoordinate(event.y, target.originY),
    )
  of pointerMotion:
    c.send encodeWlPointerMotion(
      id,
      event.motionTime,
      localCoordinate(event.x, target.originX),
      localCoordinate(event.y, target.originY),
    )
  of pointerLeave:
    c.send encodeWlPointerLeave(id, serial, target.identity.surfaceId)
  of pointerButton:
    c.send encodeWlPointerButton(id, serial, event.time, event.code, event.state)
  of pointerAxis:
    c.send encodeWlPointerAxis(id, event.axisTime, event.axis, event.value)
  of keyboardKeymap:
    c.send encodeWlKeyboardKeymap(id, event.format, event.fd, event.size)
  of keyboardEnter:
    c.send encodeWlKeyboardEnter(id, serial, target.identity.surfaceId, event.keys)
  of keyboardLeave:
    c.send encodeWlKeyboardLeave(id, serial, target.identity.surfaceId)
  of keyboardKey:
    c.send encodeWlKeyboardKey(id, serial, event.time, event.code, event.state)
  of keyboardModifiers:
    c.send encodeWlKeyboardModifiers(
      id, serial, event.depressed, event.latched, event.locked, event.group
    )

proc deliverInput*(c: Client, event: InputEvent, target: Layer, serial: uint32) =
  if c.closing:
    return
  try:
    case event.kind
    of seatCapabilities:
      for i in 0 ..< c.seats.len:
        c.sendDevice(c.seats[i], event, target, serial)
    of pointerEnter, pointerLeave, pointerMotion, pointerButton, pointerAxis:
      for i in 0 ..< c.pointers.len:
        c.sendDevice(c.pointers[i], event, target, serial)
    else:
      for i in 0 ..< c.keyboards.len:
        c.sendDevice(c.keyboards[i], event, target, serial)
  except LameError:
    c.closing = true
    c.clearMapped()

proc handleSeat(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "get_pointer":
    let id = packet.decode(decodeWlSeatGetPointer).id
    if (c.seat.supported and SeatPointer) == 0:
      fail(resource.id, 0, "seat has no pointer capability")
    discard c.register(id, inputPointer)
    c.pointers.add(id)
    let focus = c.seat.pointerFocus
    if c.owns(focus) and focus.mapped:
      c.sendDevice(
        id,
        InputEvent(kind: pointerEnter, x: c.seat.pointerX, y: c.seat.pointerY),
        focus,
        c.seat.pointerSerial,
      )
  of "get_keyboard":
    let id = packet.decode(decodeWlSeatGetKeyboard).id
    if (c.seat.supported and SeatKeyboard) == 0:
      fail(resource.id, 0, "seat has no keyboard capability")
    discard c.register(id, inputKeyboard)
    c.keyboards.add(id)
    let keymap = c.seat.keymap()
    if keymap.fd >= 0:
      c.sendDevice(id, keymap, nil, 0)
    let focus = c.seat.keyboardFocus
    if c.owns(focus) and focus.mapped:
      let serial = c.seat.keyboardSerial
      c.sendDevice(
        id, InputEvent(kind: keyboardEnter, keys: c.seat.keys), focus, serial
      )
      c.sendDevice(id, c.seat.modifiers, focus, serial)
  else:
    discard packet.decode(decodeWlSeatGetTouch)
    fail(resource.id, 0, "seat has no touch capability")

proc repaint*(c: Client, timeMs: uint32): bool =
  if c.closing:
    return true
  try:
    var queued = false
    for i in 0 ..< c.mappedSurfaces.len:
      let core = c.mappedSurfaces[i]
      for j in 0 ..< core.committedFrames.len:
        let id = core.committedFrames[j]
        c.send encodeWlCallbackDone(id, timeMs)
        c.retire(id)
        queued = true
      core.committedFrames.setLen(0)
    if queued:
      c.transport.flush()
    result = true
  except LameError:
    result = false

proc handleSurface(
    c: Client,
    resource: Resource,
    name: string,
    packet: IncomingMessage,
    onCommit: CommitHandler,
) {.lameRaises.} =
  case name
  of "attach":
    let req = packet.decode(decodeWlSurfaceAttach)
    let attached = c.nullable(req.buffer, buffer)
    if attached != nil and resource.xdgSurfaceId != 0:
      if resource.roleId == 0:
        fail(resource.xdgSurfaceId, XdgNotConstructed, "xdg_surface has no role object")
      if not resource.mapping.canAttach:
        fail(
          resource.xdgSurfaceId, XdgUnconfiguredBuffer, "ack configure before attaching"
        )
    resource.pendingBuffer = attached
    resource.x = req.x
    resource.y = req.y
    resource.attaching = true
  of "commit":
    discard packet.decode(decodeWlSurfaceCommit)
    c.commitSurface(resource, onCommit)
  of "damage":
    # The CPU reader copies the entire new attachment.
    discard packet.decode(decodeWlSurfaceDamage)
  of "set_input_region":
    let bounds = c.nullable(packet.decode(decodeWlSurfaceSetInputRegion).region, region)
    resource.pendingInputRegion = nil
    if bounds != nil and c.seat != nil:
      resource.pendingInputRegion = bounds.inputBounds
      bounds.inputBoundsShared = true
    resource.inputRegionChanged = true
  of "set_opaque_region":
    discard c.nullable(packet.decode(decodeWlSurfaceSetOpaqueRegion).region, region)
  of "frame":
    let id = packet.decode(decodeWlSurfaceFrame).callback
    discard c.register(id, callback)
    resource.pendingFrames.add(id)
  of "destroy":
    discard packet.decode(decodeWlSurfaceDestroy)
    if resource.xdgSurfaceId != 0:
      fail(resource.id, WlDefunctRole, "destroy shell objects before wl_surface")
    c.retireFrameCallbacks(resource)
    if resource.identity != nil:
      resource.identity.alive = false
    c.retire(resource.id)
  else:
    fail(resource.id, 1, "unsupported wl_surface request")

proc dispatch(
    c: Client,
    resource: Resource,
    name: string,
    packet: IncomingMessage,
    onCommit: CommitHandler,
) {.lameRaises.} =
  case resource.kind
  of display:
    if name == "sync":
      let id = packet.decode(decodeWlDisplaySync).callback
      discard c.register(id, callback)
      c.send encodeWlCallbackDone(id, 0)
      c.retire(id)
    else:
      let id = packet.decode(decodeWlDisplayGetRegistry).registry
      discard c.register(id, registry)
      for index in 0 ..< globals.len:
        if c.advertises(globals[index]):
          c.send encodeWlRegistryGlobal(id, uint32(index + 1), $globals[index], 1)
  of registry:
    c.bindGlobal(packet, resource)
  of compositor:
    if name == "create_surface":
      let id = packet.decode(decodeWlCompositorCreateSurface).id
      let core = c.register(id, surface)
      if c.seat != nil:
        core.identity = SurfaceIdentity(clientId: c.id, surfaceId: id, alive: true)
    else:
      let bounds = c.register(packet.decode(decodeWlCompositorCreateRegion).id, region)
      if c.seat != nil:
        bounds.inputBounds = InputRegion()
  of surface:
    c.handleSurface(resource, name, packet, onCommit)
  of region:
    var bounds = Rect()
    case name
    of "add":
      let req = packet.decode(decodeWlRegionAdd)
      bounds = Rect(x: req.x, y: req.y, width: req.width, height: req.height)
    of "subtract":
      let req = packet.decode(decodeWlRegionSubtract)
      bounds = Rect(x: req.x, y: req.y, width: req.width, height: req.height)
    else:
      discard packet.decode(decodeWlRegionDestroy)
      c.retire(resource.id)
    if c.seat != nil and bounds.width > 0 and bounds.height > 0:
      if resource.inputBounds.operations.len >= 128:
        fail(1, 2, "input region operation limit reached")
      if resource.inputBoundsShared:
        resource.inputBounds = InputRegion(operations: resource.inputBounds.operations)
        resource.inputBoundsShared = false
      resource.inputBounds.operations.add(
        InputRegionOp(bounds: bounds, add: name == "add")
      )
  of shmGlobal:
    let req = packet.decode(decodeWlShmCreatePool)
    c.register(req.id, shmPool).pool = initShmPool(req.fd, req.size)
  of shmPool:
    case name
    of "create_buffer":
      let req = packet.decode(decodeWlShmPoolCreateBuffer)
      c.register(req.id, buffer).storage = resource.pool.createBuffer(
        req.offset, req.width, req.height, req.stride, req.format
      )
    of "resize":
      resource.pool.resize(packet.decode(decodeWlShmPoolResize).size)
    else:
      discard packet.decode(decodeWlShmPoolDestroy)
      c.retire(resource.id)
  of buffer:
    discard packet.decode(decodeWlBufferDestroy)
    c.retire(resource.id)
  of xdgWmBase:
    c.handleXdgWmBase(resource, name, packet)
  of xdgSurface:
    c.handleXdgSurface(resource, name, packet)
  of xdgToplevel:
    c.handleXdgToplevel(resource, name, packet)
  of xdgPositioner:
    c.handlePositioner(resource, name, packet)
  of xdgPopup:
    c.handlePopup(resource, name, packet)
  of inputSeat:
    c.handleSeat(resource, name, packet)
  of inputPointer:
    let req = packet.decode(decodeWlPointerSetCursor)
    let core = c.nullable(req.surface, surface)
    if core != nil and c.owns(c.seat.pointerFocus) and req.serial == c.seat.pointerSerial:
      if core.role notin {noRole, cursorRole}:
        fail(resource.id, 0, "cursor surface already has a role")
      core.role = cursorRole
  of callback, output, inputKeyboard:
    fail(resource.id, 1, "no requests at the bound version of " & $resource.kind)

proc dispatchAvailable(c: Client, onCommit: CommitHandler) {.lameRaises.} =
  c.bufferedWork = false
  for i in 0 ..< requestsPerStep:
    let header = c.transport.peekHeader()
    if header.isNone:
      break
    let h = header.get
    let resource = c.lookup(h.objectId)
    let info = requestInfo($resource.kind, h.opcode)
    if info.isNone or info.get.since > resource.version:
      fail(1, 1, "unknown request at the bound version of " & $resource.kind)
    let message = c.transport.popMessage(info.get.fdCount)
    if message.isNone:
      break
    let packet = message.get
    try:
      c.dispatch(resource, info.get.name, packet, onCommit)
    except ShmError as err:
      fail(resource.id, err.code, err.msg)
    except WireError as err:
      fail(1, 1, err.msg)
    finally:
      packet.closeFds()
    if i == requestsPerStep - 1:
      c.bufferedWork = true
  if c.eof and not c.bufferedWork:
    c.closing = true

proc service*(c: Client, readable: bool, onCommit: CommitHandler): bool =
  ## A fatal client error is delivered on its own connection only.
  try:
    if not c.closing:
      try:
        if readable and not c.eof and not c.bufferedWork:
          c.eof = not c.transport.readAvailable()
        c.dispatchAvailable(onCommit)
      except ProtocolError as err:
        c.closing = true
        c.bufferedWork = false
        c.clearMapped()
        c.objects.clear()
        c.send encodeWlDisplayError(1, err.objectId, err.code, err.msg)
      except WireError as err:
        c.closing = true
        c.bufferedWork = false
        c.clearMapped()
        c.objects.clear()
        c.send encodeWlDisplayError(1, 1, 1, err.msg)
    c.transport.flush()
    result = not c.closing or c.transport.wantsWrite
  except LameError:
    result = false
