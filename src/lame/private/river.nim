## River window management: river-window-management-v1 (version 4) and
## river-xkb-bindings-v1 (version 1). Included by client.nim.
##
## One trusted client at a time, attached with `windowManagerCapability`,
## decides where windows go. The display keeps the state shared by all
## connections in `ToplevelRegistry.river`; `riverStep` starts manage and
## render sequences between client dispatches.
##
## Window management state (dimensions, focus, close, fullscreen, bindings)
## takes effect when the manager finishes a manage sequence. Rendering state
## (positions, stacking, visibility, borders) takes effect when it finishes a
## render sequence. Events about seats, bindings and windows wait for the next
## manage sequence, which they start.

func riverManagerOf(c: Client): RiverManager =
  let manager = c.toplevels.river
  if manager != nil and manager.client == c: manager else: nil

func windowLayer(window: RiverWindow): Layer =
  if window == nil or window.role == nil:
    return nil
  let layer = window.role.shellSurface.coreSurface.layer
  if layer != nil and layer.mapped: layer else: nil

func shellLayer(shell: RiverShell): Layer =
  if shell == nil or shell.core == nil:
    return nil
  let layer = shell.core.layer
  if layer != nil and layer.mapped: layer else: nil

func seatGlobalName(): uint32 =
  for i in 0 ..< globals.len:
    if globals[i] == inputSeat:
      return uint32(i + 1)
  0'u32

func activeModifiers(seat: Seat): uint32 =
  (seat.modifiers.depressed or seat.modifiers.latched or seat.modifiers.locked) and
    RiverModifierMask

proc queueEvent(manager: RiverManager, event: WireMessage) =
  manager.events.add(event)
  manager.dirty = true

# Windows -------------------------------------------------------------------

proc adoptRiverWindow(manager: RiverManager, role: Resource) =
  if role.riverManaged != nil:
    return
  let window = RiverWindow(role: role, owner: role.toplevelClient)
  role.riverManaged = window
  manager.windows.add(window)
  manager.dirty = true
  let layer = window.windowLayer()
  if layer != nil:
    layer.managerHidden = true
    manager.client.scene.markChanged()

proc holdRiverConfigure(c: Client, role: Resource): bool {.raises: [].} =
  ## At a toplevel's initial commit: true when a window manager will send its
  ## first configure instead of the display.
  let manager = c.toplevels.river
  if manager == nil:
    return false
  manager.adoptRiverWindow(role)
  true

proc removeBorders(scene: Scene, window: RiverWindow) =
  for i in 0 ..< window.borders.len:
    if window.borders[i] != nil:
      scene.remove(window.borders[i])

proc releaseRiverWindow(c: Client, role: Resource) {.raises: [].} =
  ## The toplevel was destroyed or unmapped by its client.
  let window = role.riverManaged
  if window == nil:
    return
  role.riverManaged = nil
  c.scene.removeBorders(window)
  let manager = c.toplevels.river
  window.role = nil
  window.owner = nil
  window.closed = true
  if manager != nil:
    if manager.pointerWindow == window:
      manager.pointerWindow = nil
    if window.announced:
      manager.dirty = true
    else:
      let index = manager.windows.find(window)
      if index >= 0:
        manager.windows.delete(index)

proc configureRiverWindow(manager: RiverManager, window: RiverWindow) =
  ## Sends the window management state to the window's own client.
  let role = window.role
  let owner = window.owner
  if role == nil or owner == nil or owner.closing:
    return
  let core = role.shellSurface.coreSurface
  if not core.mapping.canConfigure():
    return
  let layer = core.layer
  let generation = if layer != nil: layer.positionGeneration else: 0'u32
  if window.fullscreenOutput != nil:
    let area = window.fullscreenOutput.bounds()
    role.window = WindowConfigure(
      width: int32(area.width),
      height: int32(area.height),
      mode: fullscreen,
      place: true,
      x: area.x,
      y: area.y,
      outputId: window.fullscreenOutput.id,
      activated: role.window.activated,
      positionGeneration: generation,
    )
  else:
    role.window = WindowConfigure(
      width: window.proposedWidth,
      height: window.proposedHeight,
      mode: (if window.informedMaximized: maximized else: windowed),
      resizing: window.resizing,
      activated: role.window.activated,
      positionGeneration: generation,
    )
  window.awaitingCommit = true
  try:
    owner.sendToplevelConfigure(role)
    owner.transport.flush()
  except LameError:
    owner.dropClient()

proc riverCommitted(role: Resource) {.raises: [].} =
  ## The window committed state after acknowledging a configure.
  let window = role.riverManaged
  if window != nil:
    window.awaitingCommit = false

func riverStates(role: Resource): tuple[edges: uint32, serverSide: bool] =
  let window = role.riverManaged
  if window == nil:
    (0'u32, false)
  else:
    (window.tiledEdges, window.serverSide)

# Borders -------------------------------------------------------------------

proc updateBorders(c: Client, window: RiverWindow, layer: Layer) {.lameRaises.} =
  let scene = c.scene
  let edges = window.borderEdges
  let width = int64(window.borderWidth)
  let shown = edges != 0 and width > 0 and window.fullscreenOutput == nil
  let b = layer.bounds
  let left = (edges and RiverEdgeLeft) != 0
  let right = (edges and RiverEdgeRight) != 0
  let x0 = b.x - (if left: width else: 0)
  let x1 = b.x + b.width + (if right: width else: 0)
  let areas = [
    (
      (edges and RiverEdgeTop) != 0,
      Rect(x: x0, y: b.y - width, width: x1 - x0, height: width),
    ),
    (
      (edges and RiverEdgeBottom) != 0,
      Rect(x: x0, y: b.y + b.height, width: x1 - x0, height: width),
    ),
    (left, Rect(x: b.x - width, y: b.y, width: width, height: b.height)),
    (right, Rect(x: b.x + b.width, y: b.y, width: width, height: b.height)),
  ]
  let color = window.borderColor
  for i in 0 ..< areas.len:
    let (wanted, area) = areas[i]
    if not shown or not wanted or area.width <= 0 or area.height <= 0 or
        area.width > high(int32) or area.height > high(int32):
      if window.borders[i] != nil:
        scene.remove(window.borders[i])
      continue
    var border = window.borders[i]
    if border == nil or window.borderDrawn != color:
      if border != nil:
        scene.remove(border)
        border = nil
      if not scene.storeFrame(border, ShmFrame(width: 1, height: 1, pixels: @[color])):
        fail(1, 2, "display surface memory limit reached")
      border.inputRegion = InputRegion() # Borders never take input.
      scene.show(border, layer, nil)
      window.borders[i] = border
    border.viewport =
      BufferViewport(width: int32(area.width), height: int32(area.height))
    border.bounds = area
    border.x = area.x
    border.y = area.y
    border.originX = area.x
    border.originY = area.y
  window.borderDrawn = color
  scene.markChanged()

func premultipliedColor(r, g, b, a: uint32): uint32 =
  ((a shr 24) shl 24) or ((r shr 24) shl 16) or ((g shr 24) shl 8) or (b shr 24)

# Manager lifetime ------------------------------------------------------------

proc bindRiverManager(c: Client, bound: Resource) {.lameRaises.} =
  let registry = c.toplevels
  if registry.river != nil:
    c.send encodeRiverWindowManagerV1Unavailable(bound.id)
    return
  let manager = RiverManager(client: c, managerId: bound.id, dirty: true)
  registry.river = manager
  c.scene.externalManager = true
  let roles = registry.roles
  for _, role in roles:
    if not role.shellSurface.coreSurface.mapping.needsConfigure:
      manager.adoptRiverWindow(role)

proc releaseRiver(registry: ToplevelRegistry) {.raises: [].} =
  ## The manager left: the display places windows again.
  let manager = registry.river
  if manager == nil:
    return
  registry.river = nil
  let c = manager.client
  c.scene.externalManager = false
  if c.seat != nil:
    c.seat.managerOp = false
  for i in 0 ..< manager.windows.len:
    let window = manager.windows[i]
    c.scene.removeBorders(window)
    let role = window.role
    if role == nil:
      continue
    role.riverManaged = nil
    let core = role.shellSurface.coreSurface
    if core.layer != nil:
      core.layer.managerHidden = false
    let owner = window.owner
    if owner != nil and not owner.closing:
      try:
        if core.mapping.needsConfigure or window.tiledEdges != 0 or window.serverSide:
          role.window = WindowConfigure(activated: role.window.activated)
          owner.sendToplevelConfigure(role)
          owner.transport.flush()
      except LameError:
        owner.dropClient()
  for i in 0 ..< manager.shells.len:
    let layer = manager.shells[i].shellLayer()
    if layer != nil:
      layer.managerHidden = false
  c.scene.markChanged()

func riverExitRequested*(registry: ToplevelRegistry): bool =
  ## The window manager asked to end the session.
  registry.river != nil and registry.river.exitRequested

# Sequences -------------------------------------------------------------------

func sameLimits(a, b: SizeLimits): bool =
  a.minWidth == b.minWidth and a.minHeight == b.minHeight and a.maxWidth == b.maxWidth and
    a.maxHeight == b.maxHeight

func sameRect(a, b: Rect): bool =
  a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height

func windowChanged(manager: RiverManager, window: RiverWindow): bool =
  let role = window.role
  if role == nil:
    return window.announced
  if not window.announced:
    return true
  let parent =
    if role.transientParent != nil: role.transientParent.riverManaged else: nil
  role.title != window.sentTitle or role.appId != window.sentAppId or
    parent != window.sentParent or not sameLimits(role.limits, window.sentLimits)

func dimensionsChanged(window: RiverWindow): bool =
  let layer = window.windowLayer()
  window.announced and not window.closed and layer != nil and layer.bounds.width > 0 and
    layer.bounds.height > 0 and (
    int32(layer.bounds.width) != window.sentWidth or
    int32(layer.bounds.height) != window.sentHeight
  )

func outputsChanged(manager: RiverManager): bool =
  let scene = manager.client.scene
  var live = 0
  for i in 0 ..< manager.outputs.len:
    let bound = manager.outputs[i]
    if not bound.riverOutputRemoved:
      inc live
      if scene.findOutput(bound.riverOutputTarget.id) != bound.riverOutputTarget or
          not sameRect(bound.riverOutputTarget.bounds(), bound.riverOutputBounds):
        return true
  live != scene.outputs.len

func needsManage(manager: RiverManager): bool =
  if manager.dirty or manager.outputsChanged() or
      manager.client.scene.sessionLocked != manager.lockedSent or
      (manager.seatId == 0 and manager.client.seat != nil):
    return true
  for i in 0 ..< manager.windows.len:
    if manager.windowChanged(manager.windows[i]):
      return true
  false

proc sendOutputs(c: Client, manager: RiverManager) {.lameRaises.} =
  let scene = c.scene
  for i in 0 ..< manager.outputs.len:
    let bound = manager.outputs[i]
    if bound.riverOutputRemoved:
      continue
    if scene.findOutput(bound.riverOutputTarget.id) != bound.riverOutputTarget:
      bound.riverOutputRemoved = true
      c.send encodeRiverOutputV1Removed(bound.id)
  for i in 0 ..< scene.outputs.len:
    let output = scene.outputs[i]
    var bound: Resource = nil
    for j in 0 ..< manager.outputs.len:
      if not manager.outputs[j].riverOutputRemoved and
          manager.outputs[j].riverOutputTarget == output:
        bound = manager.outputs[j]
    if bound == nil:
      bound = c.registerServerResource(riverOutput, 4)
      bound.riverOutputTarget = output
      manager.outputs.add(bound)
      c.send encodeRiverWindowManagerV1Output(manager.managerId, bound.id)
      c.send encodeRiverOutputV1WlOutput(bound.id, output.id)
    let area = output.bounds()
    if not sameRect(area, bound.riverOutputBounds):
      if area.x != bound.riverOutputBounds.x or area.y != bound.riverOutputBounds.y or
          bound.riverOutputBounds.width == 0:
        c.send encodeRiverOutputV1Position(bound.id, int32(area.x), int32(area.y))
      c.send encodeRiverOutputV1Dimensions(
        bound.id, int32(area.width), int32(area.height)
      )
      bound.riverOutputBounds = area

func riverOutputId(manager: RiverManager, output: DisplayOutput): uint32 =
  for i in 0 ..< manager.outputs.len:
    let bound = manager.outputs[i]
    if not bound.riverOutputRemoved and bound.riverOutputTarget == output:
      return bound.id
  0'u32

proc sendWindowState(
    c: Client, manager: RiverManager, window: RiverWindow
) {.lameRaises.} =
  let role = window.role
  if not window.announced:
    let bound = c.registerServerResource(riverWindow, 4)
    bound.riverWindowState = window
    window.objectId = bound.id
    window.announced = true
    c.send encodeRiverWindowManagerV1Window(manager.managerId, bound.id)
  let id = window.objectId
  if id == 0:
    return
  if not window.titleSent or role.title != window.sentTitle:
    window.sentTitle = role.title
    window.titleSent = true
    c.send encodeRiverWindowV1Title(id, some(role.title))
  if not window.appIdSent or role.appId != window.sentAppId:
    window.sentAppId = role.appId
    window.appIdSent = true
    c.send encodeRiverWindowV1AppId(id, some(role.appId))
  if not window.pidSent:
    # the process that made the window (for a panel's global menu, say); the
    # protocol calls it unreliable, as a pid may be reused
    window.pidSent = true
    let pid = window.owner.transport.peerPid
    if pid > 0:
      c.send encodeRiverWindowV1UnreliablePid(id, pid)
  let parent =
    if role.transientParent != nil: role.transientParent.riverManaged else: nil
  if parent != window.sentParent and (parent == nil or parent.objectId != 0):
    window.sentParent = parent
    c.send encodeRiverWindowV1Parent(id, if parent == nil: 0'u32 else: parent.objectId)
  if not window.limitsSent or not sameLimits(role.limits, window.sentLimits):
    let limits = role.limits
    window.sentLimits = limits
    window.limitsSent = true
    c.send encodeRiverWindowV1DimensionsHint(
      id, limits.minWidth, limits.minHeight, limits.maxWidth, limits.maxHeight
    )
  let hint = if role.decorationId != 0: RiverNoPreference else: RiverOnlyClientSide
  if not window.decorationSent or hint != window.sentDecoration:
    window.sentDecoration = hint
    window.decorationSent = true
    c.send encodeRiverWindowV1DecorationHint(id, hint)

proc startManage(c: Client, manager: RiverManager) {.lameRaises.} =
  c.sendOutputs(manager)
  if manager.seatId == 0 and c.seat != nil:
    let bound = c.registerServerResource(riverSeat, 4)
    manager.seatId = bound.id
    c.send encodeRiverWindowManagerV1Seat(manager.managerId, bound.id)
    c.send encodeRiverSeatV1WlSeat(bound.id, seatGlobalName())
  for i in 0 ..< manager.windows.len:
    let window = manager.windows[i]
    if window.role != nil:
      c.sendWindowState(manager, window)
  for i in 0 ..< manager.events.len:
    c.send manager.events[i]
  manager.events.setLen(0)
  if c.seat != nil and manager.seatId != 0:
    let seat = c.seat
    if seat.managerOp and manager.opDeltaQueued:
      c.send encodeRiverSeatV1OpDelta(
        manager.seatId,
        (int32(seat.pointerX) - int32(seat.managerOpX)) div 256'i32,
        (int32(seat.pointerY) - int32(seat.managerOpY)) div 256'i32,
      )
    manager.opDeltaQueued = false
    let x = int32(seat.pointerX) div 256'i32
    let y = int32(seat.pointerY) div 256'i32
    if seat.pointerInside and (
      not manager.pointerSent or x != manager.sentPointerX or y != manager.sentPointerY
    ):
      manager.pointerSent = true
      manager.sentPointerX = x
      manager.sentPointerY = y
      c.send encodeRiverSeatV1PointerPosition(manager.seatId, x, y)
  for i in countdown(manager.windows.high, 0):
    let window = manager.windows[i]
    if window.closed and window.announced and window.objectId != 0:
      c.send encodeRiverWindowV1Closed(window.objectId)
      window.announced = false # Nothing more is sent for it.
  if c.scene.sessionLocked != manager.lockedSent:
    manager.lockedSent = c.scene.sessionLocked
    if manager.lockedSent:
      c.send encodeRiverWindowManagerV1SessionLocked(manager.managerId)
    else:
      c.send encodeRiverWindowManagerV1SessionUnlocked(manager.managerId)
  manager.dirty = false
  manager.phase = riverManaging
  c.send encodeRiverWindowManagerV1ManageStart(manager.managerId)

proc startRender(c: Client, manager: RiverManager) {.lameRaises.} =
  for i in 0 ..< manager.windows.len:
    let window = manager.windows[i]
    if window.objectId != 0 and window.dimensionsChanged():
      let layer = window.windowLayer()
      window.sentWidth = int32(layer.bounds.width)
      window.sentHeight = int32(layer.bounds.height)
      c.send encodeRiverWindowV1Dimensions(
        window.objectId, window.sentWidth, window.sentHeight
      )
  manager.renderDirty = false
  manager.phase = riverRendering
  c.send encodeRiverWindowManagerV1RenderStart(manager.managerId)

proc pollPointer(c: Client, manager: RiverManager) {.lameRaises.} =
  let seat = c.seat
  if seat == nil or manager.seatId == 0:
    return
  var hovered: RiverWindow = nil
  let root = seat.pointerFocus.rootLayer()
  if root != nil:
    for i in 0 ..< manager.windows.len:
      let window = manager.windows[i]
      if window.objectId != 0 and not window.closed and window.windowLayer() == root:
        hovered = window
  if hovered != manager.pointerWindow:
    if manager.pointerWindow != nil:
      manager.queueEvent(encodeRiverSeatV1PointerLeave(manager.seatId))
    if hovered != nil:
      manager.queueEvent(
        encodeRiverSeatV1PointerEnter(manager.seatId, hovered.objectId)
      )
    manager.pointerWindow = hovered

proc riverStep*(registry: ToplevelRegistry) =
  ## Starts the next manage or render sequence when one is due. The display
  ## calls this after servicing its clients.
  let manager = registry.river
  if manager == nil:
    return
  let c = manager.client
  if c.closing:
    registry.releaseRiver()
    return
  try:
    c.pollPointer(manager)
    case manager.phase
    of riverIdle:
      if manager.needsManage():
        c.startManage(manager)
      else:
        var render = manager.renderDirty
        for i in 0 ..< manager.windows.len:
          if manager.windows[i].dimensionsChanged():
            render = true
        if render:
          c.startRender(manager)
    of riverConfiguring:
      var waiting = false
      for i in 0 ..< manager.windows.len:
        let window = manager.windows[i]
        if window.awaitingCommit and window.role != nil:
          waiting = true
      if not waiting or getMonoTime() >= manager.deadline:
        c.startRender(manager)
    else:
      discard
    c.transport.flush()
  except LameError:
    c.dropClient()
    registry.releaseRiver()

func riverPollTimeout*(
    registry: ToplevelRegistry, now: MonoTime, timeout: int32
): int32 =
  ## Shortens a poll timeout so a slow window cannot stall a sequence.
  let manager = registry.river
  if manager == nil or manager.phase != riverConfiguring:
    return timeout
  let left = int32(max(0'i64, (manager.deadline - now).inMilliseconds + 1))
  if timeout < 0 or left < timeout: left else: timeout

proc finishManage(c: Client, manager: RiverManager) {.lameRaises.} =
  if manager.phase != riverManaging:
    fail(
      manager.managerId, RiverSequenceOrder, "manage_finish outside a manage sequence"
    )
  for i in 0 ..< manager.windows.len:
    let window = manager.windows[i]
    let role = window.role
    if role == nil or window.owner == nil:
      continue
    if window.closeRequested:
      window.closeRequested = false
      try:
        window.owner.send encodeXdgToplevelClose(role.id)
        window.owner.transport.flush()
      except LameError:
        window.owner.dropClient()
    if window.proposed or window.fullscreenChanged:
      window.proposed = false
      window.fullscreenChanged = false
      manager.configureRiverWindow(window)
  let seat = c.seat
  if seat != nil:
    if manager.focusChanged:
      manager.focusChanged = false
      seat.selected =
        if manager.focusWindow != nil:
          manager.focusWindow.windowLayer()
        elif manager.focusShell != nil:
          manager.focusShell.shellLayer()
        else:
          nil
    if manager.opEnd:
      seat.managerOp = false
    if manager.opStart and not seat.managerOp:
      seat.managerOp = true
      seat.managerOpX = seat.pointerX
      seat.managerOpY = seat.pointerY
      if seat.buttons.len == 0:
        manager.queueEvent(encodeRiverSeatV1OpRelease(manager.seatId))
  manager.opStart = false
  manager.opEnd = false
  manager.phase = riverConfiguring
  manager.deadline =
    getMonoTime() + initDuration(milliseconds = RiverConfigureTimeoutMs)

func nodeRoot(node: Resource): Layer =
  result = nil
  if node != nil:
    if node.nodeWindow != nil:
      result = node.nodeWindow.windowLayer()
    else:
      result = node.nodeShell.shellLayer()

proc applyStackOp(c: Client, op: RiverStackOp) =
  let root = op.node.nodeRoot()
  if root == nil:
    return
  if op.other == nil:
    c.scene.placeRoot(root, nil, op.above)
  else:
    let other = op.other.nodeRoot()
    if other != nil:
      c.scene.placeRoot(root, other, op.above)

proc finishRender(c: Client, manager: RiverManager) {.lameRaises.} =
  if manager.phase != riverRendering:
    fail(
      manager.managerId, RiverSequenceOrder, "render_finish outside a render sequence"
    )
  for i in 0 ..< manager.stackOps.len:
    c.applyStackOp(manager.stackOps[i])
  manager.stackOps.setLen(0)
  for i in 0 ..< manager.windows.len:
    let window = manager.windows[i]
    let layer = window.windowLayer()
    if layer == nil or window.closed:
      continue
    if window.positioned and window.fullscreenOutput == nil and
        layer.windowMode != fullscreen:
      c.scene.moveWindow(layer, window.x, window.y)
    if window.sentWidth > 0:
      window.displayed = true
    let hidden = window.hidden or not window.displayed
    if layer.managerHidden != hidden:
      layer.managerHidden = hidden
      c.scene.markChanged()
    c.updateBorders(window, layer)
  for i in 0 ..< manager.shells.len:
    let shell = manager.shells[i]
    let layer = shell.shellLayer()
    if layer == nil:
      continue
    if shell.positioned:
      c.scene.moveWindow(layer, shell.x, shell.y)
    shell.displayed = true
    if layer.managerHidden:
      layer.managerHidden = false
      c.scene.markChanged()
  manager.phase = riverIdle
  if c.seat != nil and manager.focusWindow != nil and c.seat.selected == nil:
    c.seat.selected = manager.focusWindow.windowLayer()

# Requests --------------------------------------------------------------------

proc requireManage(manager: RiverManager) {.lameRaises.} =
  if manager.phase != riverManaging:
    fail(
      manager.managerId, RiverSequenceOrder,
      "window management state changed outside a manage sequence",
    )

proc requireRender(manager: RiverManager) {.lameRaises.} =
  if manager.phase notin {riverManaging, riverRendering}:
    fail(
      manager.managerId, RiverSequenceOrder,
      "rendering state changed outside a manage or render sequence",
    )

proc handleRiverWindowManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let manager = c.riverManagerOf()
  let active = manager != nil and manager.managerId == resource.id
  case name
  of "stop":
    discard packet.decode(decodeRiverWindowManagerV1Stop)
    if active:
      c.toplevels.releaseRiver()
    c.send encodeRiverWindowManagerV1Finished(resource.id)
  of "destroy":
    discard packet.decode(decodeRiverWindowManagerV1Destroy)
    if active:
      c.toplevels.releaseRiver()
    c.retire(resource.id)
  of "manage_finish":
    discard packet.decode(decodeRiverWindowManagerV1ManageFinish)
    if active:
      c.finishManage(manager)
  of "manage_dirty":
    discard packet.decode(decodeRiverWindowManagerV1ManageDirty)
    if active:
      manager.dirty = true
  of "render_finish":
    discard packet.decode(decodeRiverWindowManagerV1RenderFinish)
    if active:
      c.finishRender(manager)
  of "get_shell_surface":
    let req = packet.decode(decodeRiverWindowManagerV1GetShellSurface)
    let core = c.nullable(req.surface, surface)
    if core == nil:
      fail(1, 1, "a shell surface requires a wl_surface")
    if core.role != noRole or core.xdgSurfaceId != 0 or core.hasBuffer or
        core.pendingBuffer != nil:
      fail(resource.id, RiverRoleError, "wl_surface already has a role or a buffer")
    let bound = c.register(req.id, riverShellSurface, resource.version)
    let shell = RiverShell(core: core, objectId: bound.id)
    bound.riverShellState = shell
    core.role = riverShellRole
    core.roleId = bound.id
    if active:
      manager.shells.add(shell)
  of "exit_session":
    discard packet.decode(decodeRiverWindowManagerV1ExitSession)
    if active:
      manager.exitRequested = true
  else:
    fail(1, 1, "unknown river_window_manager_v1 request")

proc handleRiverWindow(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let window = resource.riverWindowState
  let manager = c.riverManagerOf()
  if name == "destroy":
    discard packet.decode(decodeRiverWindowV1Destroy)
    window.objectId = 0
    if manager != nil and window.closed:
      let index = manager.windows.find(window)
      if index >= 0:
        manager.windows.delete(index)
    c.retire(resource.id)
    return
  if name == "get_node":
    let req = packet.decode(decodeRiverWindowV1GetNode)
    if window.nodeId != 0:
      fail(resource.id, RiverNodeExists, "the window already has a node")
    let node = c.register(req.id, riverNode, resource.version)
    node.nodeWindow = window
    window.nodeId = node.id
    return
  if name in ["get_decoration_above", "get_decoration_below"]:
    # Decoration surfaces are accepted but not drawn.
    let id =
      if name == "get_decoration_above":
        packet.decode(decodeRiverWindowV1GetDecorationAbove).id
      else:
        packet.decode(decodeRiverWindowV1GetDecorationBelow).id
    discard c.register(id, riverDecoration, resource.version)
    return
  # Requests after the window closed, or from a manager that stopped, are ignored.
  let live = manager != nil and window.role != nil and not window.closed
  case name
  of "close":
    discard packet.decode(decodeRiverWindowV1Close)
    if live:
      manager.requireManage()
      window.closeRequested = true
  of "propose_dimensions":
    let req = packet.decode(decodeRiverWindowV1ProposeDimensions)
    if req.width < 0 or req.height < 0:
      fail(
        resource.id, RiverInvalidDimensions, "proposed dimensions must not be negative"
      )
    if live:
      manager.requireManage()
      window.proposedWidth = req.width
      window.proposedHeight = req.height
      window.proposed = true
  of "hide", "show":
    if name == "hide":
      discard packet.decode(decodeRiverWindowV1Hide)
    else:
      discard packet.decode(decodeRiverWindowV1Show)
    if live:
      manager.requireRender()
      window.hidden = name == "hide"
  of "use_csd", "use_ssd":
    if name == "use_csd":
      discard packet.decode(decodeRiverWindowV1UseCsd)
    else:
      discard packet.decode(decodeRiverWindowV1UseSsd)
    if live:
      manager.requireManage()
      let serverSide = name == "use_ssd"
      if window.serverSide != serverSide:
        window.serverSide = serverSide
        window.proposed = true
  of "set_borders":
    let req = packet.decode(decodeRiverWindowV1SetBorders)
    if req.width < 0:
      fail(resource.id, RiverInvalidBorder, "border width must not be negative")
    if live:
      manager.requireRender()
      window.borderEdges = req.edges and 15
      window.borderWidth = req.width
      window.borderColor = premultipliedColor(req.r, req.g, req.b, req.a)
  of "set_tiled":
    let req = packet.decode(decodeRiverWindowV1SetTiled)
    if live:
      manager.requireManage()
      if window.tiledEdges != (req.edges and 15):
        window.tiledEdges = req.edges and 15
        window.proposed = true
  of "inform_resize_start", "inform_resize_end":
    if name == "inform_resize_start":
      discard packet.decode(decodeRiverWindowV1InformResizeStart)
    else:
      discard packet.decode(decodeRiverWindowV1InformResizeEnd)
    if live:
      manager.requireManage()
      window.resizing = name == "inform_resize_start"
      window.proposed = true
  of "set_capabilities":
    discard packet.decode(decodeRiverWindowV1SetCapabilities)
    if live:
      manager.requireManage()
  of "inform_maximized", "inform_unmaximized":
    if name == "inform_maximized":
      discard packet.decode(decodeRiverWindowV1InformMaximized)
    else:
      discard packet.decode(decodeRiverWindowV1InformUnmaximized)
    if live:
      manager.requireManage()
      window.informedMaximized = name == "inform_maximized"
      window.proposed = true
  of "inform_fullscreen", "inform_not_fullscreen":
    if name == "inform_fullscreen":
      discard packet.decode(decodeRiverWindowV1InformFullscreen)
    else:
      discard packet.decode(decodeRiverWindowV1InformNotFullscreen)
    if live:
      manager.requireManage()
      window.informedFullscreen = name == "inform_fullscreen"
  of "fullscreen":
    let req = packet.decode(decodeRiverWindowV1Fullscreen)
    let target = c.nullable(req.output, riverOutput)
    if target == nil:
      fail(1, 1, "fullscreen requires a river_output_v1")
    if live:
      manager.requireManage()
      var output: DisplayOutput = nil
      if not target.riverOutputRemoved:
        output = target.riverOutputTarget
      if output != nil and output != window.fullscreenOutput:
        window.fullscreenOutput = output
        window.fullscreenChanged = true
  of "exit_fullscreen":
    discard packet.decode(decodeRiverWindowV1ExitFullscreen)
    if live:
      manager.requireManage()
      if window.fullscreenOutput != nil:
        window.fullscreenOutput = nil
        window.fullscreenChanged = true
  of "set_clip_box":
    discard packet.decode(decodeRiverWindowV1SetClipBox)
    if live:
      manager.requireRender()
  of "set_content_clip_box":
    discard packet.decode(decodeRiverWindowV1SetContentClipBox)
    if live:
      manager.requireRender()
  of "set_dimension_bounds":
    discard packet.decode(decodeRiverWindowV1SetDimensionBounds)
    if live:
      manager.requireManage()
  else:
    fail(1, 1, "unknown river_window_v1 request")

proc handleRiverDecoration(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeRiverDecorationV1Destroy)
    c.retire(resource.id)
  of "set_offset":
    discard packet.decode(decodeRiverDecorationV1SetOffset)
  else:
    discard packet.decode(decodeRiverDecorationV1SyncNextCommit)

proc handleRiverShellSurface(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let shell = resource.riverShellState
  case name
  of "destroy":
    discard packet.decode(decodeRiverShellSurfaceV1Destroy)
    let core = shell.core
    if core != nil:
      c.hideSubsurfaces(core)
      c.hideSurface(core)
      core.roleId = 0
    shell.core = nil
    let manager = c.riverManagerOf()
    if manager != nil:
      let index = manager.shells.find(shell)
      if index >= 0:
        manager.shells.delete(index)
      if manager.focusShell == shell:
        manager.focusShell = nil
    c.retire(resource.id)
  of "get_node":
    let req = packet.decode(decodeRiverShellSurfaceV1GetNode)
    if shell.nodeId != 0:
      fail(resource.id, RiverShellNodeExists, "the shell surface already has a node")
    let node = c.register(req.id, riverNode, resource.version)
    node.nodeShell = shell
    shell.nodeId = node.id
  else:
    discard packet.decode(decodeRiverShellSurfaceV1SyncNextCommit)
    let manager = c.riverManagerOf()
    if manager != nil:
      manager.requireRender()

proc handleRiverNode(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeRiverNodeV1Destroy)
    if resource.nodeWindow != nil:
      resource.nodeWindow.nodeId = 0
    if resource.nodeShell != nil:
      resource.nodeShell.nodeId = 0
    c.retire(resource.id)
    return
  let manager = c.riverManagerOf()
  var op = RiverStackOp(node: resource)
  case name
  of "set_position":
    let req = packet.decode(decodeRiverNodeV1SetPosition)
    if manager != nil:
      manager.requireRender()
      if resource.nodeWindow != nil:
        resource.nodeWindow.x = req.x
        resource.nodeWindow.y = req.y
        resource.nodeWindow.positioned = true
      elif resource.nodeShell != nil:
        resource.nodeShell.x = req.x
        resource.nodeShell.y = req.y
        resource.nodeShell.positioned = true
    return
  of "place_top", "place_bottom":
    if name == "place_top":
      discard packet.decode(decodeRiverNodeV1PlaceTop)
    else:
      discard packet.decode(decodeRiverNodeV1PlaceBottom)
    op.above = name == "place_top"
  of "place_above":
    op.other = c.nullable(packet.decode(decodeRiverNodeV1PlaceAbove).other, riverNode)
    op.above = true
  of "place_below":
    op.other = c.nullable(packet.decode(decodeRiverNodeV1PlaceBelow).other, riverNode)
  else:
    fail(1, 1, "unknown river_node_v1 request")
  if manager != nil:
    manager.requireRender()
    if op.other != resource:
      manager.stackOps.add(op)

proc handleRiverOutput(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeRiverOutputV1Destroy)
    let manager = c.riverManagerOf()
    if manager != nil:
      let index = manager.outputs.find(resource)
      if index >= 0:
        manager.outputs.delete(index)
    c.retire(resource.id)
  else:
    discard packet.decode(decodeRiverOutputV1SetPresentationMode)

proc handleRiverSeat(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let manager = c.riverManagerOf()
  let live = manager != nil and manager.seatId == resource.id
  case name
  of "destroy":
    discard packet.decode(decodeRiverSeatV1Destroy)
    if live:
      manager.seatId = 0
    c.retire(resource.id)
  of "focus_window":
    let req = packet.decode(decodeRiverSeatV1FocusWindow)
    let target = c.nullable(req.window, riverWindow)
    if target == nil:
      fail(1, 1, "focus_window requires a river_window_v1")
    if live:
      manager.requireManage()
      # Focusing again what has the focus changes nothing: a layer surface
      # that took the keyboard meanwhile keeps it.
      if manager.focusWindow != target.riverWindowState or manager.focusShell != nil:
        manager.focusChanged = true
      manager.focusWindow = target.riverWindowState
      manager.focusShell = nil
  of "focus_shell_surface":
    let req = packet.decode(decodeRiverSeatV1FocusShellSurface)
    let target = c.nullable(req.shellSurface, riverShellSurface)
    if target == nil:
      fail(1, 1, "focus_shell_surface requires a river_shell_surface_v1")
    if live:
      manager.requireManage()
      if manager.focusShell != target.riverShellState or manager.focusWindow != nil:
        manager.focusChanged = true
      manager.focusShell = target.riverShellState
      manager.focusWindow = nil
  of "clear_focus":
    discard packet.decode(decodeRiverSeatV1ClearFocus)
    if live:
      manager.requireManage()
      if manager.focusWindow != nil or manager.focusShell != nil:
        manager.focusChanged = true
      manager.focusWindow = nil
      manager.focusShell = nil
  of "op_start_pointer":
    discard packet.decode(decodeRiverSeatV1OpStartPointer)
    if live:
      manager.requireManage()
      manager.opStart = true
  of "op_end":
    discard packet.decode(decodeRiverSeatV1OpEnd)
    if live:
      manager.requireManage()
      manager.opEnd = true
  of "get_pointer_binding":
    let req = packet.decode(decodeRiverSeatV1GetPointerBinding)
    let bound = c.register(req.id, riverPointerBinding, resource.version)
    let binding = RiverBinding(
      objectId: bound.id, pointer: true, trigger: req.button, modifiers: req.modifiers
    )
    bound.riverBinding = binding
    if live:
      manager.bindings.add(binding)
  of "set_xcursor_theme":
    discard packet.decode(decodeRiverSeatV1SetXcursorTheme)
  of "pointer_warp":
    discard packet.decode(decodeRiverSeatV1PointerWarp)
    if live:
      manager.requireManage()
  else:
    fail(1, 1, "unknown river_seat_v1 request")

proc handleRiverBinding(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let binding = resource.riverBinding
  let manager = c.riverManagerOf()
  case name
  of "destroy":
    if resource.kind == riverPointerBinding:
      discard packet.decode(decodeRiverPointerBindingV1Destroy)
    else:
      discard packet.decode(decodeRiverXkbBindingV1Destroy)
    if manager != nil:
      let index = manager.bindings.find(binding)
      if index >= 0:
        manager.bindings.delete(index)
    c.retire(resource.id)
  of "enable", "disable":
    if resource.kind == riverPointerBinding:
      if name == "enable":
        discard packet.decode(decodeRiverPointerBindingV1Enable)
      else:
        discard packet.decode(decodeRiverPointerBindingV1Disable)
    elif name == "enable":
      discard packet.decode(decodeRiverXkbBindingV1Enable)
    else:
      discard packet.decode(decodeRiverXkbBindingV1Disable)
    if manager != nil:
      manager.requireManage()
      binding.enabled = name == "enable"
  else:
    discard packet.decode(decodeRiverXkbBindingV1SetLayoutOverride)

proc handleRiverXkbBindings(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeRiverXkbBindingsV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeRiverXkbBindingsV1GetXkbBinding)
    if c.nullable(req.seat, riverSeat) == nil:
      fail(1, 1, "an xkb binding requires a river_seat_v1")
    let bound = c.register(req.id, riverXkbBinding, resource.version)
    let binding =
      RiverBinding(objectId: bound.id, trigger: req.keysym, modifiers: req.modifiers)
    bound.riverBinding = binding
    let manager = c.toplevels.river
    if manager != nil and manager.client == c:
      manager.bindings.add(binding)

# Toplevel requests a window manager decides on ---------------------------------

proc forwardRiverRequest(
    c: Client, role: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  ## Passes a toplevel's request to the window manager, which decides.
  let window = role.riverManaged
  let manager = c.toplevels.river
  var event = default(Option[WireMessage])
  let id = window.objectId
  case name
  of "set_maximized":
    discard packet.decode(decodeXdgToplevelSetMaximized)
    event = some(encodeRiverWindowV1MaximizeRequested(id))
  of "unset_maximized":
    discard packet.decode(decodeXdgToplevelUnsetMaximized)
    event = some(encodeRiverWindowV1UnmaximizeRequested(id))
  of "set_fullscreen":
    let req = packet.decode(decodeXdgToplevelSetFullscreen)
    let target = c.nullable(req.output, output)
    let output =
      if target == nil or manager == nil:
        0'u32
      else:
        manager.riverOutputId(target.attachedOutput)
    event = some(encodeRiverWindowV1FullscreenRequested(id, output))
  of "unset_fullscreen":
    discard packet.decode(decodeXdgToplevelUnsetFullscreen)
    event = some(encodeRiverWindowV1ExitFullscreenRequested(id))
  of "set_minimized":
    discard packet.decode(decodeXdgToplevelSetMinimized)
    event = some(encodeRiverWindowV1MinimizeRequested(id))
  of "move":
    let req = packet.decode(decodeXdgToplevelMove)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "move requires a wl_seat")
    if manager != nil and manager.seatId != 0:
      event = some(encodeRiverWindowV1PointerMoveRequested(id, manager.seatId))
  of "resize":
    let req = packet.decode(decodeXdgToplevelResize)
    if req.edges notin [0'u32, 1, 2, 4, 5, 6, 8, 9, 10]:
      fail(role.id, XdgInvalidResizeEdge, "invalid resize edge")
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "resize requires a wl_seat")
    if manager != nil and manager.seatId != 0 and req.edges != 0:
      event =
        some(encodeRiverWindowV1PointerResizeRequested(id, manager.seatId, req.edges))
  else:
    let req = packet.decode(decodeXdgToplevelShowWindowMenu)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "window menu requires a wl_seat")
    event = some(encodeRiverWindowV1ShowWindowMenuRequested(id, req.x, req.y))
  if manager != nil and id != 0 and event.isSome:
    manager.queueEvent(event.get)

# Input -----------------------------------------------------------------------

func riverOf(clients: openArray[Client]): RiverManager =
  for i in 0 ..< clients.len:
    let manager = clients[i].toplevels.river
    if manager != nil:
      return manager
  nil

proc takeRiverKey(
    manager: RiverManager, seat: Seat, event: InputEvent
): bool {.lameRaises.} =
  if event.state == 0:
    for i in 0 ..< manager.bindings.len:
      let binding = manager.bindings[i]
      if not binding.pointer and binding.down and binding.code == event.code:
        binding.down = false
        manager.queueEvent(encodeRiverXkbBindingV1Released(binding.objectId))
        return true
    return false
  let modifiers = seat.activeModifiers()
  for i in 0 ..< manager.bindings.len:
    let binding = manager.bindings[i]
    if not binding.pointer and binding.enabled and not binding.down and
        binding.modifiers == modifiers and binding.trigger != 0 and
        (binding.trigger == event.keysym or binding.trigger == event.baseKeysym):
      binding.down = true
      binding.code = event.code
      manager.queueEvent(encodeRiverXkbBindingV1Pressed(binding.objectId))
      return true
  false

proc takeRiverButton(
    manager: RiverManager, seat: Seat, event: InputEvent, target: Layer
): bool {.lameRaises.} =
  if event.state == 0:
    for i in 0 ..< manager.bindings.len:
      let binding = manager.bindings[i]
      if binding.pointer and binding.down and binding.code == event.code:
        binding.down = false
        manager.queueEvent(encodeRiverPointerBindingV1Released(binding.objectId))
        if seat.managerOp and seat.buttons.len == 0:
          manager.queueEvent(encodeRiverSeatV1OpRelease(manager.seatId))
        return true
    if seat.managerOp:
      let index = seat.buttons.find(event.code)
      if index >= 0:
        seat.buttons.delete(index)
      if seat.buttons.len == 0:
        manager.queueEvent(encodeRiverSeatV1OpRelease(manager.seatId))
      return true
    return false
  let modifiers = seat.activeModifiers()
  for i in 0 ..< manager.bindings.len:
    let binding = manager.bindings[i]
    if binding.pointer and binding.enabled and not binding.down and
        binding.trigger == event.code and binding.modifiers == modifiers:
      binding.down = true
      binding.code = event.code
      manager.queueEvent(encodeRiverPointerBindingV1Pressed(binding.objectId))
      return true
  if seat.managerOp:
    if seat.buttons.find(event.code) < 0:
      seat.buttons.add(event.code)
    return true
  let root = target.rootLayer()
  if root != nil:
    for i in 0 ..< manager.windows.len:
      let window = manager.windows[i]
      if window.objectId != 0 and not window.closed and window.windowLayer() == root:
        manager.queueEvent(
          encodeRiverSeatV1WindowInteraction(manager.seatId, window.objectId)
        )
        return false
    for i in 0 ..< manager.shells.len:
      let shell = manager.shells[i]
      if shell.shellLayer() == root:
        manager.queueEvent(
          encodeRiverSeatV1ShellSurfaceInteraction(manager.seatId, shell.objectId)
        )
        return false
  false

proc riverMotion*(clients: openArray[Client], seat: Seat) =
  ## Reports pointer motion during a window manager's pointer operation.
  let manager = clients.riverOf()
  if manager != nil and seat.managerOp:
    manager.opDeltaQueued = true
    manager.dirty = true

proc riverKey*(clients: openArray[Client], seat: Seat, event: InputEvent): bool =
  ## Takes a key that triggers or ends a window manager key binding.
  let manager = clients.riverOf()
  if manager == nil or manager.seatId == 0 or seat.sessionLocked:
    return false
  try:
    manager.takeRiverKey(seat, event)
  except LameError:
    manager.client.dropClient()
    false

proc riverFocusLayer*(clients: openArray[Client], seat: Seat): Layer =
  ## The layer a River manager last gave the keyboard focus to, or nil.
  result = nil
  let manager = clients.riverOf()
  if manager != nil and manager.focusWindow != nil:
    result = manager.focusWindow.windowLayer()
  elif manager != nil and manager.focusShell != nil:
    result = manager.focusShell.shellLayer()

proc riverButton*(
    clients: openArray[Client], seat: Seat, event: InputEvent, target: Layer
): bool =
  ## Takes a pointer button for a binding or an operation, and reports which
  ## window or shell surface the user interacted with.
  let manager = clients.riverOf()
  if manager == nil or manager.seatId == 0 or seat.sessionLocked:
    return false
  try:
    manager.takeRiverButton(seat, event, target)
  except LameError:
    manager.client.dropClient()
    false
