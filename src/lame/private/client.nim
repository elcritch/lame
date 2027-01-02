## Protocol objects and request dispatch for one client connection.

when defined(nimony):
  {.feature: "lenientnils".}
  import std/[assertions, sequtils]

import std/[monotimes, options, tables, times, unicode]
import ../[input, protocol, shm, transport, wire]
import
  ./[
    activation, dmabuf, layershell, opaquehandle, outputgeometry, pointerconstraint,
    presentation, rendering, scene, seat, xdgshell,
  ]
when not defined(nimony):
  import ./errors
import ./textinput
include ./errorpragmas

type
  ManagedWindow* = object
    ## A mapped xdg_toplevel. IDs belong to one display and survive title changes.
    id*, parentId*: uint64
    title*, appId*: string
    bounds*: Rect
    minWidth*, minHeight*, maxWidth*, maxHeight*: int32

  SurfaceCommit* = object
    ## A new attachment on a core surface. Object IDs are local to the client.
    ## An empty frame means that the client detached its buffer.
    clientId*: uint64
    surfaceId*: uint32
    x*, y*: int32
    frame*: Option[ShmFrame]

  CommitHandler* = proc(commit: SurfaceCommit) {.closure, raises: [].}

  CommitBatch = object
    observer: CommitHandler
    attachments: seq[SurfaceCommit]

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
    dataManager = "wl_data_device_manager"
    dataSource = "wl_data_source"
    dataDevice = "wl_data_device"
    dataOffer = "wl_data_offer"
    xdgWmBase = "xdg_wm_base"
    xdgSurface = "xdg_surface"
    xdgToplevel = "xdg_toplevel"
    xdgPositioner = "xdg_positioner"
    xdgPopup = "xdg_popup"
    xdgDecorationManager = "zxdg_decoration_manager_v1"
    xdgDecoration = "zxdg_toplevel_decoration_v1"
    xdgDialogManager = "xdg_wm_dialog_v1"
    xdgDialog = "xdg_dialog_v1"
    textInputManager = "zwp_text_input_manager_v3"
    textInput = "zwp_text_input_v3"
    relativePointerManager = "zwp_relative_pointer_manager_v1"
    relativePointer = "zwp_relative_pointer_v1"
    pointerGestures = "zwp_pointer_gestures_v1"
    swipeGesture = "zwp_pointer_gesture_swipe_v1"
    pinchGesture = "zwp_pointer_gesture_pinch_v1"
    holdGesture = "zwp_pointer_gesture_hold_v1"
    pointerConstraints = "zwp_pointer_constraints_v1"
    lockedPointer = "zwp_locked_pointer_v1"
    confinedPointer = "zwp_confined_pointer_v1"
    subcompositor = "wl_subcompositor"
    subsurface = "wl_subsurface"
    dmaBufGlobal = "zwp_linux_dmabuf_v1"
    dmaBufParams = "zwp_linux_buffer_params_v1"
    dmaBufFeedback = "zwp_linux_dmabuf_feedback_v1"
    activationGlobal = "xdg_activation_v1"
    activationToken = "xdg_activation_token_v1"
    singlePixelManager = "wp_single_pixel_buffer_manager_v1"
    primaryManager = "zwp_primary_selection_device_manager_v1"
    primaryDevice = "zwp_primary_selection_device_v1"
    primarySource = "zwp_primary_selection_source_v1"
    primaryOffer = "zwp_primary_selection_offer_v1"
    dataControlManager = "ext_data_control_manager_v1"
    dataControlDevice = "ext_data_control_device_v1"
    dataControlSource = "ext_data_control_source_v1"
    dataControlOffer = "ext_data_control_offer_v1"
    xdgOutputManager = "zxdg_output_manager_v1"
    xdgOutput = "zxdg_output_v1"
    viewporter = "wp_viewporter"
    viewport = "wp_viewport"
    fractionalScaleManager = "wp_fractional_scale_manager_v1"
    fractionalScale = "wp_fractional_scale_v1"
    shortcutManager = "zwp_keyboard_shortcuts_inhibit_manager_v1"
    shortcutInhibitor = "zwp_keyboard_shortcuts_inhibitor_v1"
    presentationManager = "wp_presentation"
    presentationFeedback = "wp_presentation_feedback"
    idleInhibitManager = "zwp_idle_inhibit_manager_v1"
    idleInhibitor = "zwp_idle_inhibitor_v1"
    alphaModifier = "wp_alpha_modifier_v1"
    alphaModifierSurface = "wp_alpha_modifier_surface_v1"
    cursorShapeManager = "wp_cursor_shape_manager_v1"
    cursorShapeDevice = "wp_cursor_shape_device_v1"
    idleNotifier = "ext_idle_notifier_v1"
    idleNotification = "ext_idle_notification_v1"
    xdgExporter = "zxdg_exporter_v2"
    xdgExported = "zxdg_exported_v2"
    xdgImporter = "zxdg_importer_v2"
    xdgImported = "zxdg_imported_v2"
    layerShell = "zwlr_layer_shell_v1"
    layerSurface = "zwlr_layer_surface_v1"
    sessionLockManager = "ext_session_lock_manager_v1"
    sessionLock = "ext_session_lock_v1"
    sessionLockSurface = "ext_session_lock_surface_v1"
    outputCaptureSourceManager = "ext_output_image_capture_source_manager_v1"
    imageCaptureSource = "ext_image_capture_source_v1"
    imageCopyCaptureManager = "ext_image_copy_capture_manager_v1"
    imageCopyCaptureSession = "ext_image_copy_capture_session_v1"
    imageCopyCaptureFrame = "ext_image_copy_capture_frame_v1"
    imageCopyCaptureCursorSession = "ext_image_copy_capture_cursor_session_v1"
    inputMethodManager = "zwp_input_method_manager_v2"
    inputMethod = "zwp_input_method_v2"
    inputMethodKeyboardGrab = "zwp_input_method_keyboard_grab_v2"
    inputMethodPopupSurface = "zwp_input_popup_surface_v2"
    virtualKeyboardManager = "zwp_virtual_keyboard_manager_v1"
    virtualKeyboard = "zwp_virtual_keyboard_v1"
    riverWindowManager = "river_window_manager_v1"
    riverWindow = "river_window_v1"
    riverDecoration = "river_decoration_v1"
    riverShellSurface = "river_shell_surface_v1"
    riverNode = "river_node_v1"
    riverOutput = "river_output_v1"
    riverSeat = "river_seat_v1"
    riverPointerBinding = "river_pointer_binding_v1"
    riverXkbBindings = "river_xkb_bindings_v1"
    riverXkbBinding = "river_xkb_binding_v1"

  SurfaceRole = enum
    noRole
    toplevelRole
    popupRole
    cursorRole
    dragIconRole
    subsurfaceRole
    layerShellRole
    sessionLockRole
    inputPopupRole
    riverShellRole

  SizeLimits = object
    minWidth, minHeight, maxWidth, maxHeight: int32

  SurfaceState = object
    attaching, resetOffset, inputRegionChanged: bool
    buffer: Resource
    inputRegion: InputRegion
    x, y, scale, transform: int32
    viewportState: BufferViewport
    damage: SurfaceDamage
    opacity: uint32
    constraint: PointerConstraint
    constraintState: ConstraintState
    dx, dy: int64
    frames, feedback: seq[uint32]

  Resource = ref object
    id, version: uint32
    case kind: Kind
    of shmPool:
      pool: ShmPool
    of buffer:
      storage: ShmBuffer
      dmaImage: RenderImage
      pendingReads: int
      dmaInverted: bool
      singlePixel: Option[uint32]
    of dmaBufParams:
      params: DmaBufParams
    of inputPointer, inputKeyboard:
      listening: bool
    of textInput:
      textInputObject: TextInputObject
    of inputMethod:
      inputMethodGeneration: uint64
      inputMethodSerial: uint32
      inputMethodSerials: TextInputSerials
      inputMethodPending: TextInputBatch
      popupIds: seq[uint32]
    of inputMethodPopupSurface:
      methodId: uint32
      candidateCore: Resource
      lastTextRectangle: Option[TextRectangle]
    of virtualKeyboard:
      virtualKeymapProvided: bool
      virtualKeymapRevision: uint64
    of relativePointer:
      relativePointerBase: Resource
    of swipeGesture, pinchGesture, holdGesture:
      gesturePointer: Resource
      gestureActive: bool
    of cursorShapeDevice:
      cursorPointer: Resource
    of lockedPointer, confinedPointer:
      constraint: PointerConstraint
      constraintSurfaceId: uint32
    of dataSource, dataOffer, primarySource, primaryOffer, dataControlSource,
        dataControlOffer:
      transferSource: DataSource
      dragOffer: DragOffer
    of dataDevice, primaryDevice, dataControlDevice:
      selectionOffer, primarySelectionOffer: Resource
    of output:
      attachedOutput: DisplayOutput
    of xdgOutput:
      outputBase: Resource
    of idleInhibitor:
      inhibition: IdleInhibition
    of idleInhibitManager:
      idleManagerActive: bool
    of idleNotification:
      idleDeadline: MonoTime
      idleTimeout: uint32
      inputIdleOnly, idled, idleInhibited: bool
    of xdgExported, xdgImported:
      foreignHandle: string
      exportedToplevel: Resource
      imports: seq[Resource]
      importTransport: Transport
    of region:
      inputBounds: InputRegion
      inputBoundsShared: bool
    of surface:
      attaching, hasBuffer: bool
      activateOnMap: bool
      role: SurfaceRole
      pendingBuffer: Resource
      x, y: int32
      pendingFrames, committedFrames, pendingFeedback: seq[uint32]
      xdgSurfaceId, roleId: uint32
      mapping: XdgMapping
      pendingGeometry, geometry: Option[Rect]
      content: Rect
      popupX, popupY: int64
      layer: Layer
      identity: SurfaceIdentity
      idleInhibition: IdleInhibition
      pendingInputRegion, activeInputRegion: InputRegion
      inputRegionChanged: bool
      pendingScale, pendingTransform: int32
      pendingDamage: SurfaceDamage
      preferredScale: uint32
      viewportId, fractionalScaleId, alphaModifierId, pendingOpacity: uint32
      pendingViewport: BufferViewport
      pointerConstraint: PointerConstraint
      subsurfaceId, parentId: uint32
      synchronized, cachedCommit: bool
      cachedState: SurfaceState
      pendingChildren, activeChildren: seq[uint32] # Zero marks the parent in the stack.
      enteredOutputs: seq[uint32]
      childX, childY, pendingChildX, pendingChildY: int32
    of subsurface:
      subsurfaceCore: Resource
    of layerSurface:
      desktopCore: Resource
      desktop: DesktopSurface
      desktopClosed: bool
      initialBand: LayerBand
      pendingLayerState: LayerShellState
      configureWidth, configureHeight: uint32
    of sessionLock:
      lockSurfaceIds: seq[uint32]
      lockCanCancel: bool
    of sessionLockSurface:
      lockCore, lockOwner: Resource
      lockOutput: DisplayOutput
      lockWidth, lockHeight: int32
    of imageCaptureSource:
      sourceOutput: DisplayOutput
    of imageCopyCaptureSession:
      captureOutput: DisplayOutput
      captureEpoch: uint64
      captureFrameId: uint32
      captureWithCursor, captureStopped: bool
    of imageCopyCaptureFrame:
      captureSession, captureBuffer: Resource
      captureRequested: bool
      captureSequence: uint64
    of imageCopyCaptureCursorSession:
      cursorCaptureRequested: bool
    of viewport, fractionalScale, alphaModifierSurface:
      extensionCore: Resource
    of xdgWmBase:
      shellSurfaces: int
    of xdgSurface:
      wmBase, coreSurface: Resource
    of xdgToplevel, xdgPopup:
      shellSurface: Resource
      window: WindowConfigure
      normalBounds: Rect
      wantsMaximized, wantsFullscreen, suspended: bool
      fullscreenOutput: DisplayOutput
      boundsWidth, boundsHeight: int32
      decorationId, dialogId: uint32
      modal: bool
      title, appId: string
      toplevelKey: uint64
      transientParent, parentImport: Resource
      transientChildren: seq[uint64]
      exportedHandles: seq[string]
      limits, pendingLimits: SizeLimits
      popupParent, popupRoot: Resource
      popupRules: XdgPositioner
      popupConfigured, popupParentBounds: Rect
      popupOutputBounds: Rect
      dismissed: bool
      grabSerial: uint32
      riverManaged: RiverWindow
      toplevelClient: Client
    of xdgDecoration:
      decoratedToplevel: Resource
      sentDecoration: bool
    of xdgDialog:
      dialogToplevel: Resource
    of xdgPositioner:
      positioner: XdgPositioner
    of activationToken:
      activationSerial: uint32
      activationOrigin: Resource
      activationCommitted: bool
    of shortcutInhibitor:
      inhibitedSurface: Resource
      shortcutsActive: bool
    of riverWindow:
      riverWindowState: RiverWindow
    of riverShellSurface:
      riverShellState: RiverShell
    of riverNode:
      nodeWindow: RiverWindow
      nodeShell: RiverShell
    of riverOutput:
      riverOutputTarget: DisplayOutput
      riverOutputBounds: Rect
      riverOutputRemoved: bool
    of riverPointerBinding, riverXkbBinding:
      riverBinding: RiverBinding
    else:
      discard

  ToplevelRegistry* = ref object
    ## Roles and export handles shared by all connections to one display.
    nextKey: uint64
    roles: Table[uint64, Resource]
    exports: Table[string, Resource]
    suspensionChanged*: bool
    river: RiverManager ## The River window manager, when one is bound.

  RiverPhase = enum
    riverIdle ## Waiting for state worth a manage sequence.
    riverManaging ## manage_start sent, waiting for manage_finish.
    riverConfiguring ## Windows were configured, waiting for their commits.
    riverRendering ## render_start sent, waiting for render_finish.

  RiverWindow = ref object
    ## An xdg_toplevel as the River window manager sees it.
    role: Resource
    owner: Client
    objectId, nodeId: uint32
    announced, closed, displayed: bool
    titleSent, appIdSent, limitsSent, decorationSent, pidSent: bool
    sentTitle, sentAppId: string
    sentParent: RiverWindow
    sentLimits: SizeLimits
    sentDecoration: uint32
    sentWidth, sentHeight: int32
    proposedWidth, proposedHeight: int32
    proposed, configurePending, awaitingCommit, closeRequested: bool
    serverSide, resizing, informedFullscreen, informedMaximized: bool
    tiledEdges: uint32
    fullscreenOutput: DisplayOutput
    fullscreenChanged: bool
    x, y: int64
    positioned, hidden: bool
    borderEdges: uint32
    borderWidth: int32
    borderColor, borderDrawn: uint32
    borders: array[4, Layer]


  RiverShell = ref object
    ## A surface of the window manager's own, such as its bar.
    core: Resource
    objectId, nodeId: uint32
    x, y: int64
    positioned, displayed: bool

  RiverBinding = ref object
    objectId: uint32
    pointer, enabled, down: bool
    trigger, modifiers: uint32 ## A keysym or a pointer button, and its modifiers.
    code: uint32 ## The key or button that pressed it.

  RiverStackOp = object
    node, other: Resource
    above: bool

  RiverManager = ref object
    ## River window management for one display: one manager client at a time.
    client: Client
    managerId, seatId: uint32
    phase: RiverPhase
    dirty, renderDirty, lockedSent: bool
    deadline: MonoTime
    windows: seq[RiverWindow]
    shells: seq[RiverShell]
    outputs: seq[Resource]
    bindings: seq[RiverBinding]
    events: seq[WireMessage]
    stackOps: seq[RiverStackOp]
    focusChanged: bool
    focusWindow: RiverWindow
    focusShell: RiverShell
    pointerWindow: RiverWindow
    pointerSent: bool
    sentPointerX, sentPointerY: int32
    opStart, opEnd, opDeltaQueued: bool
    exitRequested: bool

  ClientCapability* = enum
    sessionLockerCapability
    dataControlCapability
    outputCaptureCapability
    inputMethodCapability
    windowManagerCapability ## May bind river_window_manager_v1.

  BufferCopy = object
    source: Resource
    fence: pointer
    bytes: int

  Client* = ref object
    id: uint64
    nextObject, nextServerObject, configureSerial: uint32
    transport*: Transport
    objects: Table[uint32, Resource]
    registries: seq[uint32]
    freeServerIds: seq[uint32]
    submittedFeedback: Table[OutputId, seq[uint32]]
    bufferedWork*, closing*: bool
    capabilities: set[ClientCapability]
    activeLock: Resource
    activeInputMethod, inputMethodGrab, inputMethodVirtualKeyboard: Resource
    captureSyncEpoch: uint64
    eof, experimentalXdgShell, idleInhibitAdvertised: bool
    mappedSurfaces, popupStack, desktopRoles: seq[Resource]
    scene: Scene
    seat: Seat
    toplevels: ToplevelRegistry
    activationTriggers: array[16, ActivationTrigger]
    nextActivationTrigger: int
    outputs, seats, pointers, keyboards, dataDevices, primaryDevices: seq[Resource]
    dataControlDevices: seq[Resource]
    xdgOutputs: seq[Resource]
    selectionFocused: bool
    advertisedSelection, advertisedPrimarySelection: DataSource
    advertisedControlSelection, advertisedControlPrimarySelection: DataSource
    selectionSerials: array[64, uint32]
    shortcutInhibitors: seq[Resource]
    relativePointers: seq[Resource]
    gestures: seq[Resource]
    textInputs: seq[TextInputObject]
    textInputFocus: Layer
    textInputAdvertised: bool
    idleNotifications: seq[Resource]
    nextSelectionSerial, pendingDmaBufPlanes: int
    bufferCopies: seq[BufferCopy]

when defined(nimony):
  type ProtocolError = ref object of LameError
    objectId, code: uint32

else:
  type ProtocolError = object of CatchableError
    objectId, code: uint32

const
  globals = [
    compositor, shmGlobal, output, xdgWmBase, inputSeat, dataManager, subcompositor,
    dmaBufGlobal, activationGlobal, singlePixelManager, xdgDecorationManager,
    primaryManager, xdgOutputManager, viewporter, fractionalScaleManager,
    shortcutManager, presentationManager, idleInhibitManager, xdgDialogManager,
    relativePointerManager, alphaModifier, cursorShapeManager, idleNotifier,
    pointerConstraints, xdgExporter, xdgImporter, layerShell, pointerGestures,
    textInputManager, sessionLockManager, dataControlManager,
    outputCaptureSourceManager, imageCopyCaptureManager, inputMethodManager,
    virtualKeyboardManager, riverWindowManager, riverXkbBindings,
  ]
  LockInvalidDestroy = 0'u32
  LockInvalidUnlock = 1'u32
  LockRoleError = 2'u32
  LockDuplicateOutput = 3'u32
  LockAlreadyConstructed = 4'u32
  LockCommitBeforeAck = 0'u32
  LockNullBuffer = 1'u32
  LockDimensionsMismatch = 2'u32
  LockInvalidSerial = 3'u32
  FirstOutputId* = uint32(globals.len) + 1
  DecorationUnconfiguredBuffer = 0'u32
  DecorationAlreadyConstructed = 1'u32
  DecorationOrphaned = 2'u32
  DecorationInvalidMode = 3'u32
  DecorationClientSide = 1'u32
  DecorationServerSide = 2'u32
  XdgCapabilityMaximize = 2'u32
  XdgCapabilityFullscreen = 3'u32
  XdgCapabilityMinimize = 4'u32
  FirstServerId = 0xff00_0000'u32
  WlInvalidScale = 0'u32
  WlInvalidTransform = 1'u32
  WlInvalidSize = 2'u32
  WlInvalidOffset = 3'u32
  WlDefunctRole = 4'u32
  ViewportExists = 0'u32
  ViewportBadValue = 0'u32
  ViewportBadSize = 1'u32
  ViewportOutOfBuffer = 2'u32
  ViewportNoSurface = 3'u32
  FractionalScaleExists = 0'u32
  AlphaModifierExists = 0'u32
  AlphaModifierNoSurface = 0'u32
  DataControlUsedSource = 1'u32
  DataControlInvalidOffer = 1'u32
  CaptureInvalidOption = 1'u32
  CaptureDuplicateFrame = 1'u32
  CaptureNoBuffer = 1'u32
  CaptureInvalidBufferDamage = 2'u32
  CaptureAlreadyCaptured = 3'u32
  CaptureDuplicateSession = 1'u32
  CaptureFailedUnknown = 0'u32
  CaptureFailedConstraints = 1'u32
  CaptureFailedStopped = 2'u32
  DataDeviceRole = 0'u32
  DataDeviceUsedSource = 1'u32
  DataSourceInvalidMask = 0'u32
  DataSourceInvalid = 1'u32
  DataOfferInvalidFinish = 0'u32
  DataOfferInvalidMask = 1'u32
  DataOfferInvalidAction = 2'u32
  DataOfferInvalid = 3'u32
  MaxDataMimeTypes = 64
  MaxDataMimeBytes = 16 * 1024
  DmaBufAlreadyUsed = 0'u32
  DmaBufPlaneIndex = 1'u32
  DmaBufPlaneSet = 2'u32
  DmaBufIncomplete = 3'u32
  DmaBufInvalidFormat = 4'u32
  DmaBufInvalidDimensions = 5'u32
  DmaBufOutOfBounds = 6'u32
  DmaBufInvalidBuffer = 7'u32
  maxClientDmaBufPlanes = 32
  maxDisplayDmaBufPlanes = 256
  maxObjects = 4096
  requestsPerStep = 32
  RiverSequenceOrder = 0'u32
  RiverRoleError = 1'u32
  RiverNodeExists = 0'u32
  RiverInvalidDimensions = 1'u32
  RiverInvalidBorder = 2'u32
  RiverShellNodeExists = 0'u32
  RiverEdgeTop = 1'u32
  RiverEdgeBottom = 2'u32
  RiverEdgeLeft = 4'u32
  RiverEdgeRight = 8'u32
  RiverOnlyClientSide = 0'u32
  RiverNoPreference = 3'u32
  RiverModifierMask = 0xed'u32 ## Shift, Ctrl, Mod1, Mod3, Mod4 and Mod5.
  RiverConfigureTimeoutMs = 200
  XdgStateTiledLeft = 5'u32
  XdgStateTiledRight = 6'u32
  XdgStateTiledTop = 7'u32
  XdgStateTiledBottom = 8'u32

proc fail(objectId, code: uint32, message: string) {.lameRaises, noreturn.} =
  when defined(nimony):
    raise ProtocolError(msg: message, objectId: objectId, code: code)
  else:
    let error = newException(ProtocolError, message)
    error.objectId = objectId
    error.code = code
    raise error

proc addResource(
    c: Client, id: uint32, kind: Kind, version: uint32
): Resource {.lameRaises.} =
  if c.objects.len >= maxObjects:
    fail(1, 2, "client object limit reached")
  result = Resource(id: id, kind: kind, version: version)
  c.objects[id] = result

proc register(
    c: Client, id: uint32, kind: Kind, version = 1'u32
): Resource {.lameRaises.} =
  if id == 0 or id > c.nextObject or id >= FirstServerId or id in c.objects:
    fail(1, 0, "invalid new object ID " & $id)
  result = c.addResource(id, kind, version)
  if id == c.nextObject:
    inc c.nextObject

proc registerServerResource(
    c: Client, kind: Kind, version: uint32
): Resource {.lameRaises.} =
  if c.freeServerIds.len > 0:
    result = c.addResource(c.freeServerIds[^1], kind, version)
    c.freeServerIds.setLen(c.freeServerIds.len - 1)
  else:
    if c.nextServerObject == high(uint32):
      fail(1, 2, "client server object ID limit reached")
    result = c.addResource(c.nextServerObject, kind, version)
    inc c.nextServerObject

proc registerOffer(c: Client, version: uint32): Resource {.lameRaises.} =
  c.registerServerResource(dataOffer, version)

proc newClient*(
    id: uint64,
    transport: Transport,
    scene: Scene,
    toplevels: ToplevelRegistry,
    experimentalXdgShell: bool,
    seat: Seat = nil,
    capabilities: set[ClientCapability] = {},
): Client {.lameRaises.} =
  result = Client(
    id: id,
    nextObject: 1,
    nextServerObject: FirstServerId,
    transport: transport,
    scene: scene,
    toplevels: toplevels,
    experimentalXdgShell: experimentalXdgShell,
    seat: seat,
    capabilities: capabilities,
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

proc notifySource(source: DataSource, event: WireMessage) =
  if source.transport == nil:
    return
  # A stalled source or descriptor duplication failure must not disconnect the receiver.
  try:
    source.transport.enqueue(event.bytes, event.fds)
  except LameError:
    discard

proc cancelSelection(source: DataSource) {.lameRaises.} =
  case source.kind
  of clipboardDataSource:
    source.notifySource(encodeWlDataSourceCancelled(source.id))
  of primaryDataSource:
    source.notifySource(encodeZwpPrimarySelectionSourceV1Cancelled(source.id))
  of controlDataSource:
    source.notifySource(encodeExtDataControlSourceV1Cancelled(source.id))

proc replaceSelection(current: var DataSource, source: DataSource) {.lameRaises.} =
  let previous = current
  if source != nil:
    source.used = true
  current = source
  if previous != nil:
    previous.cancelSelection()

proc sendSelectionData(source: DataSource, mime: string, fd: cint) {.lameRaises.} =
  if mime in source.mimeTypes:
    # Enqueue duplicates the borrowed FD before dispatch closes the original.
    case source.kind
    of clipboardDataSource:
      source.notifySource(encodeWlDataSourceSend(source.id, mime, fd))
    of primaryDataSource:
      source.notifySource(encodeZwpPrimarySelectionSourceV1Send(source.id, mime, fd))
    of controlDataSource:
      source.notifySource(encodeExtDataControlSourceV1Send(source.id, mime, fd))

proc cancelDragSource(source: DataSource) =
  if source != nil and source.version >= 3:
    try:
      source.notifySource(encodeWlDataSourceCancelled(source.id))
    except LameError:
      discard

proc finishDragOffer(offer: DragOffer) {.lameRaises.} =
  offer.state = dragFinished
  let source = offer.source
  offer.source = nil
  if source.version >= 3 and source.transport != nil:
    if offer.inAsk:
      source.notifySource(encodeWlDataSourceAction(source.id, offer.action))
    source.notifySource(encodeWlDataSourceDndFinished(source.id))

proc invalidateDragOffer(offer: DragOffer) =
  if offer != nil and offer.state == dragEntered:
    offer.state = dragInvalidated
    let source = offer.source
    offer.source = nil
    try:
      if offer.accepted:
        source.notifySource(
          encodeWlDataSourceTarget(source.id, default(Option[string]))
        )
      if offer.action != 0 and source.version >= 3:
        source.notifySource(encodeWlDataSourceAction(source.id, 0))
    except LameError:
      discard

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
  if id >= FirstServerId:
    c.freeServerIds.add(id)
  else:
    c.send encodeWlDisplayDeleteId(1, id)

func advertises(c: Client, kind: Kind): bool =
  case kind
  of xdgWmBase, xdgDecorationManager, xdgDialogManager, xdgExporter, xdgImporter,
      layerShell:
    c.experimentalXdgShell
  of activationGlobal:
    c.experimentalXdgShell and c.seat != nil and c.scene.manageWindows
  of shortcutManager:
    c.seat != nil and c.scene.manageWindows
  of relativePointerManager:
    c.scene.relativePointerEnabled
  of pointerGestures:
    c.scene.pointerGesturesVersion != 0
  of textInputManager:
    c.scene.textInputEnabled
  of pointerConstraints:
    c.scene.pointerConstraintsEnabled
  of inputSeat, dataManager, primaryManager:
    c.seat != nil
  of dataControlManager:
    c.seat != nil and dataControlCapability in c.capabilities
  of outputCaptureSourceManager, imageCopyCaptureManager:
    outputCaptureCapability in c.capabilities
  of inputMethodManager, virtualKeyboardManager:
    c.seat != nil and inputMethodCapability in c.capabilities
  of dmaBufGlobal:
    c.scene.renderer.dmaBuf.formats.len > 0
  of presentationManager:
    c.scene.presentationEnabled
  of idleInhibitManager:
    c.scene.enableIdleInhibit
  of idleNotifier:
    c.scene.idleNotificationsEnabled
  of sessionLockManager:
    sessionLockerCapability in c.capabilities
  of riverWindowManager:
    windowManagerCapability in c.capabilities
  of riverXkbBindings:
    windowManagerCapability in c.capabilities and c.seat != nil
  of cursorShapeManager:
    c.seat != nil and c.scene.cursorShapeVersion != 0
  else:
    true

func globalVersion(c: Client, kind: Kind): uint32 =
  case kind
  of compositor:
    6'u32
  of xdgWmBase:
    6'u32
  of output:
    4'u32
  of shmGlobal, idleNotifier:
    2'u32
  of cursorShapeManager:
    c.scene.cursorShapeVersion
  of inputSeat, layerShell:
    5'u32
  of dataManager, xdgOutputManager:
    3'u32
  of pointerGestures:
    c.scene.pointerGesturesVersion
  of dmaBufGlobal:
    if c.scene.renderer.dmaBuf.tableFd >= 0: 5'u32 else: 3'u32
  of presentationManager:
    2'u32
  of riverWindowManager:
    4'u32
  else:
    1'u32

proc sendOutputMode(c: Client, bound: Resource) {.lameRaises.} =
  let geometry = bound.attachedOutput.geometry
  c.send encodeWlOutputMode(
    bound.id, 3, geometry.modeWidth, geometry.modeHeight, geometry.refreshMilliHz
  )

proc sendOutputGeometry(c: Client, bound: Resource) {.lameRaises.} =
  let output = bound.attachedOutput
  c.send encodeWlOutputGeometry(
    bound.id, output.x, output.y, 0, 0, 0, "Lame", "Virtual output", 0
  )

proc sendOutputDone(c: Client, bound: Resource) {.lameRaises.} =
  if bound.version >= 2:
    c.send encodeWlOutputDone(bound.id)

func usesWlOutputDone(c: Client, bound: Resource): bool =
  let base = bound.outputBase
  bound.version >= 3 and base.version >= 2 and c.objects.getOrDefault(base.id) == base

proc sendXdgOutputUpdate(
    c: Client, bound: Resource, position, size: bool
) {.lameRaises.} =
  let output = bound.outputBase.attachedOutput
  if position:
    c.send encodeZxdgOutputV1LogicalPosition(bound.id, output.x, output.y)
  if size:
    let geometry = output.geometry
    c.send encodeZxdgOutputV1LogicalSize(
      bound.id, geometry.logicalWidth, geometry.logicalHeight
    )
  # A version 1 wl_output has no done event.
  if not c.usesWlOutputDone(bound):
    c.send encodeZxdgOutputV1Done(bound.id)

proc handleXdgOutputManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "get_xdg_output":
    let req = packet.decode(decodeZxdgOutputManagerV1GetXdgOutput)
    let base = c.lookup(req.output)
    if base.kind != output:
      fail(1, 1, "xdg output requires a wl_output")
    let bound = c.register(req.id, xdgOutput, resource.version)
    bound.outputBase = base
    let output = base.attachedOutput
    if output == nil or not output.active:
      return
    c.xdgOutputs.add(bound)
    c.send encodeZxdgOutputV1LogicalPosition(bound.id, output.x, output.y)
    if bound.version >= 2:
      c.send encodeZxdgOutputV1Name(bound.id, output.name)
      c.send encodeZxdgOutputV1Description(bound.id, output.description)
    c.sendXdgOutputUpdate(bound, position = false, size = true)
    if c.usesWlOutputDone(bound):
      c.send encodeWlOutputDone(base.id)
  else:
    discard packet.decode(decodeZxdgOutputManagerV1Destroy)
    c.retire(resource.id)

proc advertiseDmaBufFormats(c: Client, resource: Resource) {.lameRaises.} =
  let renderer = c.scene.renderer.dmaBuf
  for i in 0 ..< renderer.formats.len:
    let format = renderer.formats[i]
    if resource.version >= 3:
      c.send encodeZwpLinuxDmabufV1Modifier(
        resource.id,
        format.fourcc,
        uint32(format.modifier shr 32),
        uint32(format.modifier),
      )
    elif format.modifier == implicitModifier:
      c.send encodeZwpLinuxDmabufV1Format(resource.id, format.fourcc)

proc syncSurfaceOutput(c: Client, core, bound: Resource) {.lameRaises.} =
  let entered = core.enteredOutputs.find(bound.id)
  if core.layer.intersectsOutput(bound.attachedOutput):
    if entered < 0:
      c.send encodeWlSurfaceEnter(core.id, bound.id)
      core.enteredOutputs.add(bound.id)
  elif entered >= 0:
    c.send encodeWlSurfaceLeave(core.id, bound.id)
    core.enteredOutputs.delete(entered)

# River window management, defined in river.nim.
proc holdRiverConfigure(c: Client, role: Resource): bool {.raises: [].}
proc releaseRiverWindow(c: Client, role: Resource) {.raises: [].}
proc riverCommitted(role: Resource) {.raises: [].}
proc bindRiverManager(c: Client, bound: Resource) {.lameRaises.}
proc releaseRiver(registry: ToplevelRegistry) {.raises: [].}
proc forwardRiverRequest(
  c: Client, role: Resource, name: string, packet: IncomingMessage
) {.lameRaises.}

proc bindGlobal(c: Client, packet: IncomingMessage, resource: Resource) {.lameRaises.} =
  let request = decodeWlRegistryBind(packet.bytes, packet.fds)
  let isOutput = request.name >= FirstOutputId and request.name <= c.scene.lastOutputId
  if not isOutput and (request.name == 0 or request.name > uint32(globals.len)):
    fail(resource.id, 0, "unknown registry global " & $request.name)
  let kind =
    if isOutput:
      output
    else:
      globals[int(request.name) - 1]
  if (kind == output and not isOutput) or (
    not c.advertises(kind) and
    not (kind == idleInhibitManager and c.idleInhibitAdvertised) and
    not (kind == textInputManager and c.textInputAdvertised)
  ):
    fail(resource.id, 0, "unknown registry global " & $request.name)
  if request.id.interfaceName != $kind or request.id.version == 0 or
      request.id.version > c.globalVersion(kind):
    fail(resource.id, 0, "invalid interface or version for " & $kind)
  let id = request.id.id
  let bound = c.register(id, kind, request.id.version)
  case kind
  of output:
    let attachedOutput = c.scene.findOutput(request.name)
    if attachedOutput == nil: # A bind racing global_remove receives an inert resource.
      # Lock roles can still use its identity until the client sees global_remove.
      bound.attachedOutput = DisplayOutput(
        id: request.name, geometry: initOutputGeometry(1, 1, 0, OutputScaleUnit)
      )
      return
    bound.attachedOutput = attachedOutput
    c.outputs.add(bound)
    c.sendOutputGeometry(bound)
    if bound.version >= 2:
      c.send encodeWlOutputScale(id, attachedOutput.geometry.integerScale())
    if bound.version >= 4:
      c.send encodeWlOutputName(id, attachedOutput.name)
      c.send encodeWlOutputDescription(id, attachedOutput.description)
    c.sendOutputMode(bound)
    c.sendOutputDone(bound)
    for i in 0 ..< c.mappedSurfaces.len:
      c.syncSurfaceOutput(c.mappedSurfaces[i], bound)
  of shmGlobal:
    c.send encodeWlShmFormat(id, ShmArgb8888)
    c.send encodeWlShmFormat(id, ShmXrgb8888)
  of presentationManager:
    c.send encodeWpPresentationClockId(id, c.scene.presentationClock)
  of dmaBufGlobal:
    if bound.version < 4:
      c.advertiseDmaBufFormats(bound)
  of inputSeat:
    c.seats.add(bound)
    c.send encodeWlSeatCapabilities(id, c.seat.capabilities)
    if bound.version >= 2:
      c.send encodeWlSeatName(id, "seat0")
  of idleInhibitManager:
    bound.idleManagerActive = c.scene.enableIdleInhibit
  of riverWindowManager:
    c.bindRiverManager(bound)
  else:
    discard

func surfaceBounds(c: Client, core: Resource): Rect =
  result = core.content
  for i in 0 ..< core.activeChildren.len:
    let id = core.activeChildren[i]
    if id != 0:
      let child = c.objects.getOrDefault(id)
      if child.hasBuffer:
        var bounds = c.surfaceBounds(child)
        bounds.x += child.childX
        bounds.y += child.childY
        let left = min(result.x, bounds.x)
        let top = min(result.y, bounds.y)
        let right = max(result.x + result.width, bounds.x + bounds.width)
        let bottom = max(result.y + result.height, bounds.y + bounds.height)
        result = Rect(x: left, y: top, width: right - left, height: bottom - top)

func windowGeometry(c: Client, core: Resource): Rect =
  if core.geometry.isSome:
    core.geometry.get
  else:
    c.surfaceBounds(core)

proc applyGeometry(c: Client, core: Resource, ownCommit: bool) {.lameRaises.} =
  if core.layer != nil and core.layer.mapped:
    if core.role in {layerShellRole, sessionLockRole, riverShellRole}:
      let layer = core.layer
      if layer.lockOutput != nil:
        layer.bounds.x = layer.lockOutput.x
        layer.bounds.y = layer.lockOutput.y
      let x = layer.bounds.x + core.content.x
      let y = layer.bounds.y + core.content.y
      if x != layer.x or y != layer.y:
        c.scene.markChanged()
      layer.x = x
      layer.y = y
      layer.originX = layer.bounds.x
      layer.originY = layer.bounds.y
      layer.inputRegion = core.activeInputRegion
      layer.bounds.width = core.content.width
      layer.bounds.height = core.content.height
      return
    if ownCommit and core.pendingGeometry.isSome:
      let bounds = intersect(c.surfaceBounds(core), core.pendingGeometry.get)
      if bounds.width == 0 or bounds.height == 0:
        fail(
          core.xdgSurfaceId, XdgInvalidSize, "window geometry falls outside the surface"
        )
      core.geometry = some(bounds)
      core.pendingGeometry = default(Option[Rect])
    let bounds = c.windowGeometry(core)
    let configured =
      if ownCommit:
        core.mapping.takeConfigure()
      else:
        WindowConfigure()
    let layer = core.layer
    if configured.acknowledged and core.role == toplevelRole:
      riverCommitted(c.objects.getOrDefault(core.roleId))
    if configured.acknowledged and
        configured.positionGeneration == layer.positionGeneration:
      let fixedOutput =
        if configured.mode == fullscreen: configured.outputId else: 0'u32
      if layer.windowMode != configured.mode or layer.fixedOutputId != fixedOutput:
        c.scene.markChanged()
      layer.windowMode = configured.mode
      layer.fixedOutputId = fixedOutput
      if configured.place:
        var x = configured.x
        var y = configured.y
        if configured.mode == fullscreen:
          x += (int64(configured.width) - bounds.width) div 2
          y += (int64(configured.height) - bounds.height) div 2
        c.scene.moveWindow(layer, x, y)
        if configured.mode != windowed:
          c.scene.raiseWindow(layer)
    if configured.positionGeneration == layer.positionGeneration and
        (configured.anchorRight or configured.anchorBottom):
      let x =
        if configured.anchorRight:
          configured.right - bounds.width
        else:
          layer.bounds.x
      let y =
        if configured.anchorBottom:
          configured.bottom - bounds.height
        else:
          layer.bounds.y
      c.scene.moveWindow(layer, x, y)
    layer.bounds.width = bounds.width
    layer.bounds.height = bounds.height
    let x = layer.bounds.x + core.content.x - bounds.x
    let y = layer.bounds.y + core.content.y - bounds.y
    if layer.x != x or layer.y != y:
      c.scene.markChanged()
      layer.x = x
      layer.y = y
    layer.originX = layer.bounds.x - bounds.x
    layer.originY = layer.bounds.y - bounds.y
    layer.inputRegion = core.activeInputRegion
    if configured.width > 0 and configured.mode == windowed and not configured.resizing and
        configured.positionGeneration == layer.positionGeneration:
      let role = c.objects.getOrDefault(core.roleId)
      # A window manager's proposal lasts until it proposes again.
      if role != nil and role.kind == xdgToplevel and not role.window.resizing and
          role.riverManaged == nil:
        role.window = WindowConfigure(activated: role.window.activated)

proc activateWindow(c: Client, core: Resource) =
  if c.scene.externalManager:
    core.activateOnMap = false
    return
  if core.layer != nil and core.layer.mapped:
    c.scene.restore(core.layer)
    c.scene.raiseWindow(core.layer)
    c.seat.selected = core.layer
    core.activateOnMap = false
  else:
    core.activateOnMap = true

proc showSurface(
    c: Client, core: Resource, parent, subsurfaceRoot: Layer
) {.lameRaises.} =
  if not core.layer.mapped:
    if core.role == sessionLockRole:
      core.layer.lockOutput = c.lookup(core.roleId).lockOutput
      inc c.scene.cursorRevision
    let band =
      if core.role == layerShellRole:
        c.objects.getOrDefault(core.roleId).desktop.state.band
      elif core.role == inputPopupRole:
        inputPopupBand
      else:
        windowBand
    c.scene.show(
      core.layer,
      parent,
      subsurfaceRoot,
      core.popupX,
      core.popupY,
      dragIcon = core.role == dragIconRole,
      band = band,
    )
    c.mappedSurfaces.add(core)
    if core.role == layerShellRole:
      let desktop = c.objects.getOrDefault(core.roleId).desktop
      if desktop.output != nil:
        core.layer.fixedOutputId = desktop.output.id
        let bounds = desktop.placement.bounds
        c.scene.moveWindow(core.layer, bounds.x, bounds.y)
      # A River manager does not know layer surfaces: one over the windows that
      # takes the keyboard gets it when it appears, as a click would give it.
      if c.scene.externalManager and c.seat != nil and band >= topBand and
          desktop.state.keyboard != keyboardNone:
        c.seat.selected = core.layer
    elif core.role == riverShellRole:
      let shell = c.objects.getOrDefault(core.roleId)
      core.layer.managerHidden = shell == nil or not shell.riverShellState.displayed
    elif core.role == toplevelRole and
        c.objects.getOrDefault(core.roleId).riverManaged != nil:
      let window = c.objects.getOrDefault(core.roleId).riverManaged
      core.layer.xdgToplevel = true
      core.layer.managerHidden = window.hidden or not window.displayed
    elif core.role == toplevelRole:
      core.layer.xdgToplevel = true
      let role = c.objects.getOrDefault(core.roleId)
      c.scene.setModal(core.layer, role.modal)
      if role.transientParent != nil:
        let parent = role.transientParent.shellSurface.coreSurface.layer
        c.scene.setTransient(core.layer, parent)
      if core.activateOnMap:
        c.activateWindow(core)
    if c.seat != nil and core.role == popupRole:
      for i in 0 ..< c.seat.popupGrabs.len:
        if c.seat.popupGrabs[i].clientId == c.id and
            c.seat.popupGrabs[i].id == core.roleId:
          c.seat.popupGrabs[i].layer = core.layer

proc discardFeedback(c: Client, feedback: var seq[uint32]) {.lameRaises.} =
  for i in 0 ..< feedback.len:
    let id = feedback[i]
    c.send encodeWpPresentationFeedbackDiscarded(id)
    c.retire(id)
  feedback.setLen(0)

proc discardLayerFeedback(c: Client, core: Resource) {.lameRaises.} =
  if core.layer != nil:
    c.discardFeedback(core.layer.presentationFeedback)

proc hideSurface(c: Client, core: Resource, notify = true) {.lameRaises.} =
  c.discardLayerFeedback(core)
  if core.layer != nil and core.layer.mapped:
    if notify:
      for i in 0 ..< core.enteredOutputs.len:
        c.send encodeWlSurfaceLeave(core.id, core.enteredOutputs[i])
    core.enteredOutputs.setLen(0)
    for i in 0 ..< c.mappedSurfaces.len:
      if c.mappedSurfaces[i] == core:
        c.mappedSurfaces.delete(i)
        break
    c.scene.hide(core.layer)

proc hideSubsurfaces(c: Client, core: Resource) {.lameRaises.} =
  for i in 0 ..< core.activeChildren.len:
    let id = core.activeChildren[i]
    if id != 0:
      let child = c.objects.getOrDefault(id)
      c.hideSurface(child)
      c.hideSubsurfaces(child)

proc releaseBuffer(c: Client, attached: Resource) {.lameRaises.} =
  if attached != nil and attached.pendingReads == 0 and
      c.objects.getOrDefault(attached.id) == attached:
    c.send encodeWlBufferRelease(attached.id)

func hasBufferCopies*(c: Client): bool =
  c.bufferCopies.len > 0

proc retireCopy(c: Client, index: int) =
  let copy = c.bufferCopies[index]
  c.scene.renderer.dmaBuf.destroyFence(c.scene.renderer.context, copy.fence)
  dec copy.source.pendingReads
  dec c.scene.pendingCopies
  c.scene.pendingCopyBytes -= copy.bytes
  c.bufferCopies.delete(index)

proc pollBufferCopies(c: Client) {.lameRaises.} =
  for i in countdown(c.bufferCopies.high, 0):
    let copy = c.bufferCopies[i]
    let ready = c.scene.renderer.dmaBuf.fenceReady(c.scene.renderer.context, copy.fence)
    if ready < 0:
      failWire("unable to verify DMA-BUF copy completion")
    if ready > 0:
      c.retireCopy(i)
      c.releaseBuffer(copy.source)

proc copyBuffer(c: Client, attached: Resource): RenderImage =
  let renderer = c.scene.renderer
  let (width, height) = attached.dmaImage.dimensions()
  let bytes = width * height * 4
  if renderer.dmaBuf.snapshotFenced == nil or renderer.dmaBuf.fenceReady == nil or
      renderer.dmaBuf.destroyFence == nil or c.scene.pendingCopies >= 64 or
      bytes > MaxShmFrameBytes - c.scene.pendingCopyBytes:
    return renderer.snapshotFrame(attached.dmaImage)
  var fence: pointer = nil
  result = renderer.snapshotFencedFrame(attached.dmaImage, fence)
  if fence != nil:
    c.bufferCopies.add(BufferCopy(source: attached, fence: fence, bytes: bytes))
    inc attached.pendingReads
    inc c.scene.pendingCopies
    c.scene.pendingCopyBytes += bytes

func attachmentDimensions(attached: Resource): tuple[width, height: int] =
  if attached == nil:
    (0, 0)
  elif attached.dmaImage != nil:
    attached.dmaImage.dimensions()
  elif attached.singlePixel.isSome:
    (1, 1)
  else:
    attached.storage.bufferDimensions()

func pendingBufferDimensions(core: Resource): tuple[width, height: int] =
  let attached = if core.attaching: core.pendingBuffer else: core.cachedState.buffer
  if attached != nil:
    attached.attachmentDimensions()
  elif core.attaching or core.cachedState.attaching:
    (0, 0)
  else:
    core.layer.bufferDimensions()

proc validateSurfaceSize(core: Resource) {.lameRaises.} =
  let (width, height) = core.pendingBufferDimensions()
  let scale = int(core.pendingScale)
  if width mod scale != 0 or height mod scale != 0:
    fail(core.id, WlInvalidSize, "buffer dimensions must be multiples of the scale")

  let viewport = core.pendingViewport
  let source = viewport.source
  if source.width > 0:
    if width > 0:
      let (transformedWidth, transformedHeight) =
        transformedDimensions(width, height, core.pendingTransform)
      if source.x + source.width > int64(transformedWidth div scale) * FixedUnit or
          source.y + source.height > int64(transformedHeight div scale) * FixedUnit:
        fail(
          core.viewportId, ViewportOutOfBuffer,
          "viewport source extends beyond the buffer",
        )
    if viewport.width == 0 and
        (source.width mod FixedUnit != 0 or source.height mod FixedUnit != 0):
      fail(
        core.viewportId, ViewportBadSize,
        "viewport source size must be an integer without a destination",
      )

proc takePending(core: Resource): SurfaceState =
  result = SurfaceState(
    attaching: core.attaching,
    buffer: core.pendingBuffer,
    x: core.x,
    y: core.y,
    dx: core.x,
    dy: core.y,
    scale: core.pendingScale,
    transform: core.pendingTransform,
    viewportState: core.pendingViewport,
    damage: core.pendingDamage,
    opacity: core.pendingOpacity,
    inputRegionChanged: core.inputRegionChanged,
    inputRegion: core.pendingInputRegion,
    frames: move(core.pendingFrames),
    feedback: move(core.pendingFeedback),
  )
  if result.attaching and result.buffer != nil and result.buffer.dmaInverted and
      result.damage.buffer.width > 0:
    # The snapshot normalizes inverted imports before the layer is drawn.
    result.damage.full = true
  if core.pointerConstraint != nil:
    result.constraint = core.pointerConstraint
    result.constraintState = core.pointerConstraint.pending
  core.attaching = false
  core.pendingBuffer = nil
  core.pendingDamage = SurfaceDamage()
  core.x = 0
  core.y = 0
  core.inputRegionChanged = false
  core.pendingInputRegion = nil

proc cacheSurface(c: Client, core: Resource) {.lameRaises.} =
  var pending = core.takePending()
  if core.cachedCommit and (
    core.cachedState.scale != pending.scale or
    core.cachedState.transform != pending.transform or
    core.cachedState.viewportState != pending.viewportState or pending.dx != 0 or
    pending.dy != 0 or (
      core.cachedState.attaching and pending.attaching and
      core.cachedState.buffer.attachmentDimensions() !=
      pending.buffer.attachmentDimensions()
    )
  ):
    core.cachedState.damage.full = true
  if pending.damage.full or (pending.attaching and not pending.damage.hasDamage()):
    core.cachedState.damage.full = true
  core.cachedState.damage.surface.addDamage(pending.damage.surface)
  core.cachedState.damage.buffer.addDamage(pending.damage.buffer)
  c.discardFeedback(core.cachedState.feedback)
  core.cachedState.feedback = move(pending.feedback)
  if pending.attaching:
    if core.cachedState.buffer != pending.buffer:
      c.releaseBuffer(core.cachedState.buffer)
    core.cachedState.attaching = true
    core.cachedState.buffer = pending.buffer
    core.cachedState.x = pending.x
    core.cachedState.y = pending.y
    if pending.buffer != nil:
      core.cachedState.dx += pending.dx
      core.cachedState.dy += pending.dy
    else:
      core.cachedState.dx = 0
      core.cachedState.dy = 0
      core.cachedState.resetOffset = true
  elif core.version >= 5 and
      (not core.cachedState.attaching or core.cachedState.buffer != nil):
    core.cachedState.dx += pending.dx
    core.cachedState.dy += pending.dy
  if pending.inputRegionChanged:
    core.cachedState.inputRegionChanged = true
    core.cachedState.inputRegion = pending.inputRegion
  core.cachedState.scale = pending.scale
  core.cachedState.transform = pending.transform
  core.cachedState.viewportState = pending.viewportState
  core.cachedState.opacity = pending.opacity
  core.cachedState.constraint = pending.constraint
  core.cachedState.constraintState = pending.constraintState
  for i in 0 ..< pending.frames.len:
    core.cachedState.frames.add(pending.frames[i])
  core.cachedCommit = true

proc applySurfaceState(
    c: Client,
    core: Resource,
    state: SurfaceState,
    parent: Layer,
    changes: var CommitBatch,
) {.lameRaises.} =
  c.discardLayerFeedback(core)
  if state.constraint != nil and state.constraint == core.pointerConstraint:
    state.constraint.committed = state.constraintState
  if state.inputRegionChanged:
    core.activeInputRegion = state.inputRegion
  for i in 0 ..< state.frames.len:
    core.committedFrames.add(state.frames[i])

  let attached = state.buffer
  let previousSize = core.layer.bufferDimensions()
  let geometryChanged =
    core.layer != nil and (
      core.layer.scale != state.scale or core.layer.transform != state.transform or
      core.layer.viewport != state.viewportState or core.layer.opacity != state.opacity or
      state.dx != 0 or state.dy != 0 or state.resetOffset
    )
  var commit = SurfaceCommit(clientId: c.id, surfaceId: core.id, x: state.x, y: state.y)
  if state.attaching and attached != nil:
    # A client may destroy a buffer after attach and reuse its numeric ID.
    if attached.dmaImage != nil:
      let renderer = c.scene.renderer
      let image = c.copyBuffer(attached)
      if image == nil or not c.scene.storeImage(core.layer, image):
        fail(1, 2, "unable to allocate the committed GPU surface")
      if changes.observer != nil:
        commit.frame = some(renderer.readFrame(image))
    else:
      let live = c.objects.getOrDefault(attached.id) == attached
      var stored = false
      try:
        if attached.singlePixel.isSome or changes.observer != nil:
          let frame =
            if attached.singlePixel.isSome:
              ShmFrame(width: 1, height: 1, pixels: @[attached.singlePixel.get])
            else:
              readFrame(attached.storage)
          if changes.observer != nil:
            commit.frame = some(frame)
          stored = c.scene.storeFrame(core.layer, frame)
        else:
          var damage = Rect()
          # Surface damage covers every texel at unit scale without a viewport.
          # Keep the complete buffer when later geometry-only commits could
          # reveal pixels outside the previously sampled area.
          if not geometryChanged and not state.damage.full and state.scale == 1 and
              state.transform == 0 and state.viewportState == BufferViewport():
            damage = state.damage.buffer
            var surface = state.damage.surface
            surface.x -= core.content.x
            surface.y -= core.content.y
            damage.addDamage(surface)
          stored = c.scene.storeShmBuffer(core.layer, attached.storage, damage)
      except ShmError as err:
        if live:
          fail(attached.id, err.code, err.msg)
        fail(1, 3, "unable to read a destroyed buffer: " & err.msg)
      if not stored:
        fail(1, 2, "display surface memory limit reached")
    core.layer.identity = core.identity
    core.layer.idleInhibition = core.idleInhibition
    if state.resetOffset:
      core.content = Rect()
    core.content.x += state.dx
    core.content.y += state.dy
    let lockRole =
      if core.role == sessionLockRole:
        c.objects.getOrDefault(core.roleId)
      else:
        nil
    if core.mapping.isMapped and (
      core.role != sessionLockRole or (
        lockRole != nil and lockRole.lockOwner == c.activeLock and
        lockRole.lockOutput.active
      )
    ):
      c.showSurface(core, parent, nil)
    c.releaseBuffer(attached)
  elif state.attaching:
    c.hideSubsurfaces(core)
    c.hideSurface(core)
    c.scene.remove(core.layer)
    core.content = Rect()
  elif core.version >= 5 and core.hasBuffer:
    core.content.x += state.dx
    core.content.y += state.dy
  if core.layer != nil:
    if core.layer.visible() and
        (core.layer.bufferDimensions() != previousSize or geometryChanged):
      c.scene.markChanged()
    core.layer.scale = state.scale
    core.layer.transform = state.transform
    core.layer.viewport = state.viewportState
    core.layer.opacity = state.opacity
    let (width, height) = core.layer.surfaceDimensions()
    core.content.width = width
    core.content.height = height
    core.layer.presentationFeedback = state.feedback
    if core.layer.visible() and (state.attaching or state.damage.hasDamage()):
      c.scene.markSurfaceChanged(core.layer, state.damage)
  else:
    var feedback = state.feedback
    c.discardFeedback(feedback)
  if core.role == cursorRole:
    c.scene.updateCursorSurface(
      core.identity, core.layer, core.content.x, core.content.y
    )
  if state.attaching:
    core.hasBuffer = attached != nil
  if state.attaching and changes.observer != nil:
    changes.attachments.add(move(commit))

proc setToplevelParent(c: Client, child, parent: Resource, imported: Resource = nil) =
  let previous = child.transientParent
  if previous != parent:
    if previous != nil:
      let index = previous.transientChildren.find(child.toplevelKey)
      assert index >= 0
      previous.transientChildren.delete(index)
    if parent != nil:
      parent.transientChildren.add(child.toplevelKey)
    child.transientParent = parent
    let parentLayer = if parent != nil: parent.shellSurface.coreSurface.layer else: nil
    c.scene.setTransient(child.shellSurface.coreSurface.layer, parentLayer)
    c.toplevels.suspensionChanged = true
  child.parentImport = imported

proc requestToplevelParent(
    c: Client, child, parent: Resource, imported: Resource = nil
) {.lameRaises.} =
  var ancestor = parent
  while ancestor != nil:
    if ancestor == child:
      fail(child.id, XdgInvalidToplevelParent, "a toplevel cannot be its own ancestor")
    ancestor = ancestor.transientParent
  if parent != nil and parent.shellSurface.coreSurface.mapping.isMapped:
    c.setToplevelParent(child, parent, imported)
  else:
    c.setToplevelParent(child, nil)

proc detachToplevel(c: Client, role: Resource) =
  while role.transientChildren.len != 0:
    let child = c.toplevels.roles.getOrDefault(role.transientChildren[^1])
    c.setToplevelParent(child, role.transientParent)
  c.setToplevelParent(role, nil)

proc detachImportedChildren(c: Client, exported, imported: Resource) =
  let parent = exported.exportedToplevel
  for i in countdown(parent.transientChildren.high, 0):
    let child = c.toplevels.roles.getOrDefault(parent.transientChildren[i])
    let link = child.parentImport
    if link != nil and (
      link == imported or
      (imported == nil and link.foreignHandle == exported.foreignHandle)
    ):
      c.setToplevelParent(child, nil)

proc releaseImport(c: Client, imported: Resource) =
  if imported.foreignHandle.len != 0:
    let exported = c.toplevels.exports.getOrDefault(imported.foreignHandle)
    c.detachImportedChildren(exported, imported)
    let index = exported.imports.find(imported)
    assert index >= 0
    exported.imports.delete(index)
    imported.foreignHandle = ""
    imported.importTransport = nil

proc revokeExport(c: Client, exported: Resource) =
  let handle = exported.foreignHandle
  if handle.len == 0:
    return
  c.detachImportedChildren(exported, nil)
  for i in 0 ..< exported.imports.len:
    let imported = exported.imports[i]
    try:
      let event = encodeZxdgImportedV2Destroyed(imported.id)
      imported.importTransport.enqueue(event.bytes)
    except LameError:
      discard # A stalled importer must not interrupt exporter teardown.
    imported.foreignHandle = ""
    imported.importTransport = nil
  exported.imports.setLen(0)
  c.toplevels.exports.del(handle)
  let role = exported.exportedToplevel
  let index = role.exportedHandles.find(handle)
  assert index >= 0
  role.exportedHandles.delete(index)
  exported.foreignHandle = ""
  exported.exportedToplevel = nil

proc forgetToplevel(c: Client, role: Resource) =
  c.releaseRiverWindow(role)
  if role.toplevelKey != 0:
    while role.exportedHandles.len != 0:
      c.revokeExport(c.toplevels.exports.getOrDefault(role.exportedHandles[^1]))
    c.detachToplevel(role)
    c.toplevels.roles.del(role.toplevelKey)
    role.toplevelKey = 0

proc unmap(c: Client, resource: Resource) {.lameRaises.} =
  if resource.role == toplevelRole and resource.roleId != 0:
    c.detachToplevel(c.objects.getOrDefault(resource.roleId))
  c.hideSubsurfaces(resource)
  c.hideSurface(resource)
  c.scene.remove(resource.layer)
  resource.content = Rect()
  resource.mapping.commitBuffer(false)

func mainSurface(c: Client, core: Resource): Resource =
  result = core
  while result.parentId != 0:
    result = c.objects.getOrDefault(result.parentId)

func isSynchronized(c: Client, core: Resource): bool =
  var current = core
  while current.parentId != 0:
    if current.synchronized:
      return true
    current = c.objects.getOrDefault(current.parentId)
  false

proc applyCachedState(
    c: Client, core: Resource, changes: var CommitBatch
): bool {.lameRaises.} =
  result = core.cachedCommit
  if result:
    c.applySurfaceState(core, core.cachedState, nil, changes)
    core.cachedState = SurfaceState()
    core.cachedCommit = false

proc applyChildCommits(
    c: Client, core: Resource, inheritedSync, ownCommit: bool, changes: var CommitBatch
) {.lameRaises.} =
  if ownCommit:
    core.activeChildren = core.pendingChildren
  for i in 0 ..< core.activeChildren.len:
    let id = core.activeChildren[i]
    if id != 0:
      let child = c.objects.getOrDefault(id)
      if ownCommit:
        child.childX = child.pendingChildX
        child.childY = child.pendingChildY
      if inheritedSync or child.synchronized:
        let cached = c.applyCachedState(child, changes)
        c.applyChildCommits(child, true, cached, changes)

proc gatherSubsurfaceLayers(
    c: Client, core: Resource, root: Layer, stack: var seq[Layer]
) {.lameRaises.} =
  if core.activeChildren.len == 0:
    stack.add(core.layer)
  for i in 0 ..< core.activeChildren.len:
    let id = core.activeChildren[i]
    if id == 0:
      stack.add(core.layer)
    else:
      let child = c.objects.getOrDefault(id)
      if child.hasBuffer:
        c.showSurface(child, core.layer, root)
        let layer = child.layer
        layer.originX = core.layer.originX + child.childX
        layer.originY = core.layer.originY + child.childY
        let x = layer.originX + child.content.x
        let y = layer.originY + child.content.y
        if layer.x != x or layer.y != y:
          c.scene.markChanged()
          layer.x = x
          layer.y = y
        layer.bounds = Rect(
          x: layer.x,
          y: layer.y,
          width: child.content.width,
          height: child.content.height,
        )
        layer.inputRegion = child.activeInputRegion
        c.gatherSubsurfaceLayers(child, root, stack)

proc positionDragIcon(core: Resource, x, y: WireFixed) =
  let layer = core.layer
  layer.originX = int64(int32(x)) shr 8
  layer.originY = int64(int32(y)) shr 8
  layer.x = layer.originX + core.content.x
  layer.y = layer.originY + core.content.y
  layer.bounds =
    Rect(x: layer.x, y: layer.y, width: core.content.width, height: core.content.height)

proc updateSurfaceTree(c: Client, core: Resource, ownCommit: bool) {.lameRaises.} =
  let main = c.mainSurface(core)
  if main.role == dragIconRole and main.hasBuffer and c.seat.drag != nil and
      c.seat.drag.icon == main.identity:
    c.showSurface(main, nil, nil)
  if main.layer != nil and main.layer.mapped:
    if main.role == dragIconRole:
      main.positionDragIcon(c.seat.pointerX, c.seat.pointerY)
    else:
      c.applyGeometry(main, ownCommit and main == core)
    if main.activeChildren.len != 0:
      var stack: seq[Layer] = @[]
      c.gatherSubsurfaceLayers(main, main.layer, stack)
      c.scene.restackSubsurfaces(main.layer, stack)

proc notifyAttachments(c: Client, changes: CommitBatch) =
  for i in 0 ..< changes.attachments.len:
    changes.observer(changes.attachments[i])
    if c.transport.socketFd < 0: # The observer may close the display.
      break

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

proc retirePopupGrab(c: Client, id: uint32) =
  if c.seat != nil:
    for i in countdown(c.seat.popupGrabs.high, 0):
      let grab = c.seat.popupGrabs[i]
      if grab.clientId == c.id and grab.id == id:
        c.seat.popupGrabs.delete(i)
        break

proc dismissPopup(c: Client, popup: Resource) {.lameRaises.} =
  if not popup.dismissed:
    c.retirePopupGrab(popup.id)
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
  if popup.popupRoot == nil:
    return
  for i in countdown(c.popupStack.high, 0):
    let candidate = c.popupStack[i]
    if candidate == popup:
      return
    if not candidate.dismissed and candidate.popupRoot == popup.popupRoot and
        (not mappedOnly or candidate.shellSurface.coreSurface.mapping.isMapped):
      fail(
        popup.shellSurface.wmBase.id, XdgNotTopmostPopup, "popup is below another popup"
      )

proc nextConfigureSerial(c: Client): uint32 =
  if c.seat == nil:
    inc c.configureSerial
    if c.configureSerial == 0:
      inc c.configureSerial
  else:
    c.configureSerial = c.seat.nextSerial()
  c.configureSerial

proc sendSurfaceConfigure(
    c: Client, core: Resource, window = WindowConfigure()
) {.lameRaises.} =
  if not core.mapping.canConfigure():
    fail(1, 2, "too many outstanding xdg_surface configures")
  let serial = c.nextConfigureSerial()
  c.send encodeXdgSurfaceConfigure(core.xdgSurfaceId, serial)
  core.mapping.sentConfigure(serial, window)

proc sendLayerConfigure(c: Client, role: Resource) {.lameRaises.} =
  let core = role.desktopCore
  let placement = role.desktop.placement
  if not core.mapping.needsConfigure and role.configureWidth == placement.configureWidth and
      role.configureHeight == placement.configureHeight:
    return
  if not core.mapping.canConfigure():
    fail(1, 2, "too many outstanding layer surface configures")
  let serial = c.nextConfigureSerial()
  role.configureWidth = placement.configureWidth
  role.configureHeight = placement.configureHeight
  c.send encodeZwlrLayerSurfaceV1Configure(
    role.id, serial, role.configureWidth, role.configureHeight
  )
  core.mapping.sentConfigure(serial)

proc sendLockConfigure(c: Client, role: Resource) {.lameRaises.} =
  let core = role.lockCore
  if not core.mapping.canConfigure():
    fail(1, 2, "too many outstanding session lock surface configures")
  let serial = c.nextConfigureSerial()
  let geometry = role.lockOutput.geometry
  let width = geometry.logicalWidth
  let height = geometry.logicalHeight
  c.send encodeExtSessionLockSurfaceV1Configure(
    role.id, serial, uint32(width), uint32(height)
  )
  core.mapping.sentConfigure(serial, WindowConfigure(width: width, height: height))

proc syncSurfaceScale(c: Client, core: Resource) {.lameRaises.}

func windowOutput(c: Client, role: Resource): DisplayOutput =
  let assigned = role.fullscreenOutput
  if role.wantsFullscreen and assigned != nil and assigned.active:
    return assigned
  let layer = role.shellSurface.coreSurface.layer
  if layer == nil:
    c.scene.primaryOutput()
  else:
    c.scene.outputFor(layer.bounds)

proc sendToplevelConfigure(
    c: Client, role: Resource, configureDecoration = false
) {.lameRaises.} =
  let core = role.shellSurface.coreSurface
  if not core.mapping.canConfigure():
    fail(1, 2, "too many outstanding xdg_surface configures")
  if core.mapping.needsConfigure and role.version >= 5:
    let capabilities =
      [XdgCapabilityMaximize, XdgCapabilityFullscreen, XdgCapabilityMinimize]
    let count =
      if c.scene.manageWindows:
        capabilities.len
      else:
        capabilities.len - 1
    var bytes = default(array[12, byte])
    copyMem(addr bytes[0], addr capabilities[0], count * sizeof(uint32))
    c.send encodeXdgToplevelWmCapabilities(role.id, bytes.toOpenArray(0, count * 4 - 1))
  let area = c.scene.workArea(c.windowOutput(role))
  if role.version >= 4 and
      (role.boundsWidth != int32(area.width) or role.boundsHeight != int32(area.height)):
    role.boundsWidth = int32(area.width)
    role.boundsHeight = int32(area.height)
    c.send encodeXdgToplevelConfigureBounds(
      role.id, role.boundsWidth, role.boundsHeight
    )
  if role.decorationId != 0:
    let decoration = c.objects.getOrDefault(role.decorationId)
    if configureDecoration or not decoration.sentDecoration or
        core.mapping.needsConfigure:
      let mode =
        if role.riverManaged != nil and role.riverManaged.serverSide:
          DecorationServerSide
        else:
          DecorationClientSide
      c.send encodeZxdgToplevelDecorationV1Configure(decoration.id, mode)
      decoration.sentDecoration = true
  let window = role.window
  var states = default(array[32, byte])
  var count = 0
  if window.mode != windowed:
    let state = if window.mode == maximized: XdgStateMaximized else: XdgStateFullscreen
    copyMem(addr states[count], addr state, sizeof(state))
    count += sizeof(state)
  if window.resizing:
    let state = XdgStateResizing
    copyMem(addr states[count], addr state, sizeof(state))
    count += sizeof(state)
  if window.activated:
    let state = XdgStateActivated
    copyMem(addr states[count], addr state, sizeof(state))
    count += sizeof(state)
  if role.version >= 6 and role.suspended:
    let state = XdgStateSuspended
    copyMem(addr states[count], addr state, sizeof(state))
    count += sizeof(state)
  if role.version >= 2 and role.riverManaged != nil:
    let edges = role.riverManaged.tiledEdges
    for (edge, state) in [
      (RiverEdgeLeft, XdgStateTiledLeft), (RiverEdgeRight, XdgStateTiledRight),
      (RiverEdgeTop, XdgStateTiledTop), (RiverEdgeBottom, XdgStateTiledBottom),
    ]:
      if (edges and edge) != 0:
        copyMem(addr states[count], addr state, sizeof(state))
        count += sizeof(state)
  c.send encodeXdgToplevelConfigure(
    role.id, window.width, window.height, states.toOpenArray(0, count - 1)
  )
  c.sendSurfaceConfigure(core, window)

proc updateWindowedBounds(c: Client, role: Resource) {.lameRaises.} =
  if role.version >= 4:
    let area = c.scene.workArea(c.windowOutput(role))
    if role.boundsWidth != int32(area.width) or role.boundsHeight != int32(area.height):
      c.sendToplevelConfigure(role)

proc syncSuspension(c: Client) {.lameRaises.} =
  for i in 0 ..< c.mappedSurfaces.len:
    let core = c.mappedSurfaces[i]
    if core.role == toplevelRole:
      let role = c.objects.getOrDefault(core.roleId)
      if role.version >= 6:
        let suspended = not core.layer.visible()
        if role.suspended != suspended:
          role.suspended = suspended
          c.sendToplevelConfigure(role)

proc configureWindowMode(
    c: Client, role: Resource, notifyUnchanged = true
) {.lameRaises.} =
  let core = role.shellSurface.coreSurface
  let layer = core.layer
  let mode =
    if role.wantsFullscreen:
      fullscreen
    elif role.wantsMaximized:
      maximized
    else:
      windowed
  let prior = role.window
  let modeChanged = mode != prior.mode
  if modeChanged and prior.mode == windowed and layer != nil and
      layer.windowMode == windowed:
    role.normalBounds = layer.bounds
  var window = WindowConfigure(mode: mode, activated: prior.activated)
  let target = c.windowOutput(role)
  let workArea = c.scene.workArea(target)
  if mode != windowed:
    let area =
      if mode == fullscreen:
        c.scene.outputBounds(target)
      else:
        workArea
    window.width = int32(area.width)
    window.height = int32(area.height)
    window.x = area.x
    window.y = area.y
    if target != nil:
      window.outputId = target.id
    window.place = true
  elif role.normalBounds.width > 0 and (modeChanged or prior.place):
    let normal = role.normalBounds
    window.width = int32(normal.width)
    window.height = int32(normal.height)
    window.x = normal.x
    window.y = normal.y
    window.place = true
  if layer != nil:
    let placementChanged =
      mode != windowed and (
        window.outputId != prior.outputId or window.x != prior.x or window.y != prior.y or
        window.width != prior.width or window.height != prior.height
      )
    if modeChanged or placementChanged:
      inc layer.positionGeneration
      if c.seat != nil and c.seat.windowGrab.target == layer:
        c.seat.windowGrab = WindowGrab()
        c.seat.buttons.setLen(0)
        c.seat.buttonSerial = 0
    window.positionGeneration = layer.positionGeneration
  role.window = window
  let boundsChanged =
    role.version >= 4 and (
      role.boundsWidth != int32(workArea.width) or
      role.boundsHeight != int32(workArea.height)
    )
  if not core.mapping.needsConfigure and
      (notifyUnchanged or window != prior or boundsChanged):
    c.sendToplevelConfigure(role)

func upcomingParentBounds(parent: Resource, rules: XdgPositioner): Rect =
  result = parent.layer.bounds
  let configured = parent.mapping.upcomingConfigure(rules.parentSerial)
  if configured.popupBounds.width > 0:
    result.x += configured.popupBounds.x - parent.popupX
    result.y += configured.popupBounds.y - parent.popupY
  if rules.parentWidth > 0:
    result.width = rules.parentWidth
    result.height = rules.parentHeight
  elif configured.popupBounds.width > 0:
    result.width = configured.popupBounds.width
    result.height = configured.popupBounds.height
  elif configured.width > 0 and configured.height > 0:
    result.width = int64(configured.width)
    result.height = int64(configured.height)
  if configured.positionGeneration == parent.layer.positionGeneration:
    if configured.place:
      result.x = configured.x
      result.y = configured.y
      if configured.mode == fullscreen:
        result.x += (int64(configured.width) - result.width) div 2
        result.y += (int64(configured.height) - result.height) div 2
    if configured.anchorRight:
      result.x = configured.right - result.width
    if configured.anchorBottom:
      result.y = configured.bottom - result.height

func popupOutputBounds(scene: Scene, parent: Resource, bounds: Rect): Rect =
  let assigned = scene.findOutput(parent.layer.rootLayer().fixedOutputId)
  scene.outputBounds(
    if assigned != nil:
      assigned
    else:
      scene.outputFor(bounds)
  )

proc sendPopupConfigure(
    c: Client, popup: Resource, token = default(Option[uint32]), reactive = false
) {.lameRaises.} =
  let core = popup.shellSurface.coreSurface
  let parent = popup.popupParent
  let wmId = popup.shellSurface.wmBase.id
  if reactive and not core.mapping.canConfigure():
    return
  if parent == nil or not parent.mapping.isMapped:
    fail(wmId, XdgInvalidPopupParent, "popup parent must be mapped")
  var rules = popup.popupRules
  var bounds = parent.layer.bounds
  if reactive:
    rules.clampAnchor(bounds)
  else:
    bounds = parent.upcomingParentBounds(rules)
    if not rules.anchorFits(bounds):
      fail(
        wmId, XdgInvalidPositioner, "popup anchor rectangle falls outside its parent"
      )
  let outputBounds = c.scene.popupOutputBounds(parent, bounds)
  var local = bounds
  local.x -= outputBounds.x
  local.y -= outputBounds.y
  let rect =
    rules.constrainPopup(local, int32(outputBounds.width), int32(outputBounds.height))
  popup.popupParentBounds = parent.layer.bounds
  popup.popupOutputBounds = outputBounds
  if not rect.adjacent(bounds) or rect.x < int64(low(int32)) or
      rect.x > int64(high(int32)) or rect.y < int64(low(int32)) or
      rect.y > int64(high(int32)):
    if reactive:
      return
    fail(wmId, XdgInvalidPositioner, "popup placement must touch its parent")
  if reactive and rect == popup.popupConfigured:
    return
  if not core.mapping.canConfigure():
    fail(1, 2, "too many outstanding xdg_surface configures")
  if token.isSome:
    c.send encodeXdgPopupRepositioned(popup.id, token.get)
  c.send encodeXdgPopupConfigure(
    popup.id, int32(rect.x), int32(rect.y), int32(rect.width), int32(rect.height)
  )
  c.sendSurfaceConfigure(core, WindowConfigure(popupBounds: rect))
  popup.popupConfigured = rect

proc updatePopups(c: Client) {.lameRaises.} =
  for i in 0 ..< c.popupStack.len:
    let popup = c.popupStack[i]
    let core = popup.shellSurface.coreSurface
    if core.mapping.isMapped and not popup.dismissed:
      let bounds = popup.popupParent.layer.bounds
      c.scene.moveWindow(core.layer, bounds.x + core.popupX, bounds.y + core.popupY)
      let outputBounds = c.scene.popupOutputBounds(popup.popupParent, bounds)
      if popup.popupRules.reactive and
          (bounds != popup.popupParentBounds or outputBounds != popup.popupOutputBounds):
        c.sendPopupConfigure(popup, reactive = true)

proc commitSizeLimits(role: Resource) {.lameRaises.} =
  let bounds = role.pendingLimits
  if (bounds.maxWidth > 0 and bounds.maxWidth < bounds.minWidth) or
      (bounds.maxHeight > 0 and bounds.maxHeight < bounds.minHeight):
    fail(role.id, XdgInvalidToplevelSize, "maximum size is smaller than minimum size")
  role.limits = bounds

proc commitLayerState(c: Client, core, role: Resource) {.lameRaises.} =
  let desktop = role.desktop
  if core.mapping.isMapped and core.attaching and core.pendingBuffer == nil:
    c.dismissChildren(core)
    c.unmap(core)
    role.pendingLayerState = LayerShellState(band: role.initialBand)
    desktop.state = role.pendingLayerState
    desktop.layer = nil
    desktop.initialized = false
  else:
    let state = role.pendingLayerState
    if not state.validSize():
      fail(role.id, LayerInvalidSize, "automatic dimensions require opposite anchors")
    if state.exclusiveEdge != 0 and (state.anchor and state.exclusiveEdge) == 0:
      fail(role.id, LayerInvalidEdge, "exclusive edge must be anchored")
    desktop.state = state
    desktop.initialized = true
    if core.attaching and core.pendingBuffer != nil:
      if not core.mapping.canAttach:
        fail(
          role.id, LayerInvalidSurface, "ack configure before attaching a layer buffer"
        )
      core.mapping.commitBuffer(true)
  c.scene.desktopDirty = true

proc commitLockState(c: Client, core, role: Resource) {.lameRaises.} =
  if not core.mapping.canAttach():
    fail(role.id, LockCommitBeforeAck, "ack configure before committing a lock surface")
  let (bufferWidth, bufferHeight) = core.pendingBufferDimensions()
  if bufferWidth == 0:
    fail(role.id, LockNullBuffer, "a lock surface requires a non-null buffer")
  let viewport = core.pendingViewport
  let (width, height) =
    if viewport.width > 0:
      (int(viewport.width), int(viewport.height))
    elif viewport.source.width > 0:
      (
        int(viewport.source.width div FixedUnit),
        int(viewport.source.height div FixedUnit),
      )
    else:
      let (width, height) =
        transformedDimensions(bufferWidth, bufferHeight, core.pendingTransform)
      (width div int(core.pendingScale), height div int(core.pendingScale))
  if width != int(role.lockWidth) or height != int(role.lockHeight):
    fail(role.id, LockDimensionsMismatch, "lock surface size must match its configure")
  if role.lockOwner == c.activeLock:
    core.mapping.commitBuffer(true)

proc retireFrameCallbacks(c: Client, core: Resource) {.lameRaises.}

proc commitSurface(
    c: Client, resource: Resource, onCommit: CommitHandler
) {.lameRaises.} =
  if resource.role == layerShellRole and resource.roleId != 0 and
      c.objects.getOrDefault(resource.roleId).desktopClosed:
    c.releaseBuffer(resource.pendingBuffer)
    resource.pendingBuffer = nil
    resource.attaching = false
    c.retireFrameCallbacks(resource)
    c.discardFeedback(resource.pendingFeedback)
    return
  resource.validateSurfaceSize()
  if c.isSynchronized(resource):
    c.cacheSurface(resource)
    return
  var changes = CommitBatch(observer: onCommit)
  var parentLayer: Layer = nil
  if resource.role == layerShellRole and resource.roleId != 0:
    c.commitLayerState(resource, c.lookup(resource.roleId))
  if resource.role == sessionLockRole and resource.roleId != 0:
    c.commitLockState(resource, c.lookup(resource.roleId))
  if resource.role == riverShellRole and resource.roleId != 0 and resource.attaching:
    resource.mapping.commitBuffer(resource.pendingBuffer != nil)
  if resource.xdgSurfaceId != 0:
    if resource.roleId == 0:
      fail(resource.xdgSurfaceId, XdgNotConstructed, "xdg_surface has no role object")
    let role = c.lookup(resource.roleId)
    let popup = if resource.role == popupRole: role else: nil
    if popup == nil or not popup.dismissed:
      if popup == nil:
        role.commitSizeLimits()
      if resource.mapping.needsConfigure:
        if popup == nil:
          if not c.holdRiverConfigure(role):
            c.sendToplevelConfigure(role)
        else:
          c.sendPopupConfigure(popup)
      elif resource.attaching:
        if resource.pendingBuffer == nil:
          if resource.mapping.isMapped:
            c.dismissChildren(resource)
            if popup != nil:
              c.dismissPopup(popup)
              resource.attaching = true
            else:
              c.releaseRiverWindow(role)
              c.unmap(resource)
              c.syncSuspension()
              role.title = ""
              role.appId = ""
              role.window = WindowConfigure()
              role.normalBounds = Rect()
              role.wantsMaximized = false
              role.wantsFullscreen = false
              role.fullscreenOutput = nil
              role.suspended = false
              role.boundsWidth = 0
              role.boundsHeight = 0
              role.limits = SizeLimits()
              role.pendingLimits = SizeLimits()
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
          resource.mapping.commitBuffer(true)
      if popup != nil and resource.mapping.canAttach:
        let configured = resource.mapping.takeConfigure().popupBounds
        if configured.width > 0:
          resource.popupX = configured.x
          resource.popupY = configured.y
  if resource.cachedCommit:
    c.cacheSurface(resource)
    discard c.applyCachedState(resource, changes)
  else:
    c.applySurfaceState(resource, resource.takePending(), parentLayer, changes)
  c.applyChildCommits(resource, false, true, changes)
  c.updateSurfaceTree(resource, true)
  if resource.role == layerShellRole and resource.roleId != 0:
    c.objects.getOrDefault(resource.roleId).desktop.layer = resource.layer
  c.updatePopups()
  c.notifyAttachments(changes)

proc retireFrameCallbacks(c: Client, core: Resource) {.lameRaises.} =
  for i in 0 ..< core.committedFrames.len:
    c.retire(core.committedFrames[i])
  for i in 0 ..< core.pendingFrames.len:
    c.retire(core.pendingFrames[i])
  for i in 0 ..< core.cachedState.frames.len:
    c.retire(core.cachedState.frames[i])
  core.committedFrames.setLen(0)
  core.pendingFrames.setLen(0)
  core.cachedState.frames.setLen(0)

proc closeLayerSurface(c: Client, role: Resource) {.lameRaises.} =
  role.desktopClosed = true
  let core = role.desktopCore
  c.dismissChildren(core)
  c.unmap(core)
  c.scene.removeDesktopSurface(role.desktop)
  role.desktop.layer = nil
  role.desktop.initialized = false
  core.mapping = XdgMapping()
  core.hasBuffer = false
  c.releaseBuffer(core.pendingBuffer)
  core.pendingBuffer = nil
  core.attaching = false
  c.retireFrameCallbacks(core)
  c.discardFeedback(core.pendingFeedback)
  c.send encodeZwlrLayerSurfaceV1Closed(role.id)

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

proc foreignToplevel(
    c: Client, surfaceId, errorObject: uint32
): Resource {.lameRaises.} =
  let core = c.lookup(surfaceId)
  if core.kind != surface or core.role != toplevelRole or core.roleId == 0:
    fail(errorObject, 0, "xdg-foreign requires a wl_surface with an xdg_toplevel role")
  c.objects.getOrDefault(core.roleId)

proc handleXdgExporter(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "export_toplevel":
    let req = packet.decode(decodeZxdgExporterV2ExportToplevel)
    let role = c.foreignToplevel(req.surface, resource.id)
    let handle = newOpaqueHandle()
    if handle.len == 0 or handle in c.toplevels.exports:
      fail(1, 2, "unable to allocate an xdg-foreign handle")
    let exported = c.register(req.id, xdgExported)
    exported.foreignHandle = handle
    exported.exportedToplevel = role
    c.toplevels.exports[handle] = exported
    role.exportedHandles.add(handle)
    c.send encodeZxdgExportedV2Handle(exported.id, handle)
  else:
    discard packet.decode(decodeZxdgExporterV2Destroy)
    c.retire(resource.id)

proc handleXdgImporter(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "import_toplevel":
    let req = packet.decode(decodeZxdgImporterV2ImportToplevel)
    let imported = c.register(req.id, xdgImported)
    let exported = c.toplevels.exports.getOrDefault(req.handle)
    if exported == nil:
      c.send encodeZxdgImportedV2Destroyed(imported.id)
    else:
      imported.foreignHandle = req.handle
      imported.importTransport = c.transport
      exported.imports.add(imported)
  else:
    discard packet.decode(decodeZxdgImporterV2Destroy)
    c.retire(resource.id)

proc handleXdgImported(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "set_parent_of":
    let req = packet.decode(decodeZxdgImportedV2SetParentOf)
    if resource.foreignHandle.len != 0:
      let child = c.foreignToplevel(req.surface, resource.id)
      let exported = c.toplevels.exports.getOrDefault(resource.foreignHandle)
      c.requestToplevelParent(child, exported.exportedToplevel, resource)
      c.syncSuspension()
  else:
    discard packet.decode(decodeZxdgImportedV2Destroy)
    c.releaseImport(resource)
    c.retire(resource.id)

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
  of "set_reactive":
    discard packet.decode(decodeXdgPositionerSetReactive)
    resource.positioner.reactive = true
  of "set_parent_size":
    let req = packet.decode(decodeXdgPositionerSetParentSize)
    if req.parentWidth <= 0 or req.parentHeight <= 0:
      fail(resource.id, 0, "popup parent size must be positive")
    resource.positioner.parentWidth = int64(req.parentWidth)
    resource.positioner.parentHeight = int64(req.parentHeight)
  of "set_parent_configure":
    let req = packet.decode(decodeXdgPositionerSetParentConfigure)
    resource.positioner.parentSerial = req.serial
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
  if parentShell != nil and (
    parentShell == shell or parentShell.coreSurface.roleId == 0
  ):
    fail(wmId, XdgInvalidPopupParent, "popup requires a parent with a role")
  let parent: Resource = if parentShell == nil: nil else: parentShell.coreSurface
  let rules = c.nullable(req.positioner, xdgPositioner).positioner
  if not rules.complete:
    fail(
      wmId, XdgInvalidPositioner, "popup positioner needs a size and anchor rectangle"
    )

  let root =
    if parent != nil and parent.role == popupRole:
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
    toplevel.toplevelClient = c
    inc c.toplevels.nextKey
    toplevel.toplevelKey = c.toplevels.nextKey
    c.toplevels.roles[toplevel.toplevelKey] = toplevel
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
  if resource.kind == xdgToplevel:
    c.forgetToplevel(resource)
  c.dismissChildren(core)
  c.unmap(core)
  if core.role == toplevelRole:
    c.syncSuspension()
  core.mapping = XdgMapping()
  core.roleId = 0
  core.attaching = false
  core.pendingBuffer = nil
  core.hasBuffer = false
  c.retireFrameCallbacks(core)
  c.retire(resource.id)

proc startWindowGrab(
    c: Client, role: Resource, seatId, serial, edges: uint32
) {.lameRaises.} =
  let bound = c.lookup(seatId)
  if bound.kind != inputSeat:
    fail(1, 1, "window grab requires a wl_seat")
  let seat = c.seat
  let target = role.shellSurface.coreSurface.layer
  if not c.scene.manageWindows or seat == nil or seat.drag != nil or target == nil or
      serial == 0 or serial != seat.buttonSerial or seat.buttons.len == 0 or
      seat.pointerFocus.rootLayer() != target or seat.windowGrab.target != nil or
      seat.popupGrabs.len != 0 or role.window.mode != windowed or
      target.windowMode != windowed:
    return
  seat.buttonSerial = 0
  inc target.positionGeneration
  seat.windowGrab = WindowGrab(
    target: target,
    edges: edges,
    bounds: target.bounds,
    pointerX: int64(int32(seat.buttonX)) shr 8,
    pointerY: int64(int32(seat.buttonY)) shr 8,
  )
  let active = role.window.activated
  role.window = WindowConfigure(activated: active)
  if edges != 0:
    role.window.resizing = true
    role.window.width = int32(target.bounds.width)
    role.window.height = int32(target.bounds.height)
    role.window.anchorRight = (edges and 4) != 0
    role.window.anchorBottom = (edges and 1) != 0
    role.window.right = target.bounds.x + target.bounds.width
    role.window.bottom = target.bounds.y + target.bounds.height
    role.window.positionGeneration = target.positionGeneration
    c.sendToplevelConfigure(role)

proc handleXdgToplevel(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if resource.riverManaged != nil and name in [
    "set_maximized", "unset_maximized", "set_fullscreen", "unset_fullscreen",
    "set_minimized", "move", "resize", "show_window_menu",
  ]:
    c.forwardRiverRequest(resource, name, packet)
    return
  case name
  of "destroy":
    discard packet.decode(decodeXdgToplevelDestroy)
    if resource.decorationId != 0:
      fail(
        resource.decorationId, DecorationOrphaned,
        "destroy the decoration before its toplevel",
      )
    if resource.dialogId != 0:
      c.objects.getOrDefault(resource.dialogId).dialogToplevel = nil
    c.destroyRole(resource)
  of "set_title":
    resource.title = packet.decode(decodeXdgToplevelSetTitle).title
  of "set_app_id":
    resource.appId = packet.decode(decodeXdgToplevelSetAppId).appId
  of "set_parent":
    let req = packet.decode(decodeXdgToplevelSetParent)
    c.requestToplevelParent(resource, c.nullable(req.parent, xdgToplevel))
    c.syncSuspension()
  of "show_window_menu":
    let req = packet.decode(decodeXdgToplevelShowWindowMenu)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "window menu requires a wl_seat")
  of "set_maximized":
    discard packet.decode(decodeXdgToplevelSetMaximized)
    resource.wantsMaximized = true
    c.configureWindowMode(resource)
  of "unset_maximized":
    discard packet.decode(decodeXdgToplevelUnsetMaximized)
    resource.wantsMaximized = false
    c.configureWindowMode(resource)
  of "set_fullscreen":
    let req = packet.decode(decodeXdgToplevelSetFullscreen)
    let target = c.nullable(req.output, output)
    resource.fullscreenOutput = if target == nil: nil else: target.attachedOutput
    resource.wantsFullscreen = true
    c.syncSurfaceScale(resource.shellSurface.coreSurface)
    c.configureWindowMode(resource)
  of "unset_fullscreen":
    discard packet.decode(decodeXdgToplevelUnsetFullscreen)
    resource.wantsFullscreen = false
    resource.fullscreenOutput = nil
    c.syncSurfaceScale(resource.shellSurface.coreSurface)
    c.configureWindowMode(resource)
  of "set_minimized":
    discard packet.decode(decodeXdgToplevelSetMinimized)
    let core = resource.shellSurface.coreSurface
    if c.scene.manageWindows and core.layer != nil and core.layer.mapped:
      c.dismissChildren(core)
      c.scene.minimize(core.layer)
      c.syncSuspension()
      if resource.transientChildren.len != 0:
        c.toplevels.suspensionChanged = true
  of "set_min_size":
    let req = packet.decode(decodeXdgToplevelSetMinSize)
    if req.width < 0 or req.height < 0:
      fail(resource.id, XdgInvalidToplevelSize, "minimum size must be nonnegative")
    resource.pendingLimits.minWidth = req.width
    resource.pendingLimits.minHeight = req.height
  of "set_max_size":
    let req = packet.decode(decodeXdgToplevelSetMaxSize)
    if req.width < 0 or req.height < 0:
      fail(resource.id, XdgInvalidToplevelSize, "maximum size must be nonnegative")
    resource.pendingLimits.maxWidth = req.width
    resource.pendingLimits.maxHeight = req.height
  of "move":
    let req = packet.decode(decodeXdgToplevelMove)
    c.startWindowGrab(resource, req.seat, req.serial, 0)
  of "resize":
    let req = packet.decode(decodeXdgToplevelResize)
    case req.edges
    of 0:
      discard
    of 1, 2, 4, 5, 6, 8, 9, 10:
      c.startWindowGrab(resource, req.seat, req.serial, req.edges)
    else:
      fail(resource.id, XdgInvalidResizeEdge, "invalid resize edge")
  else:
    fail(1, 1, "unsupported experimental xdg_toplevel request")

proc handleDecorationManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeZxdgDecorationManagerV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeZxdgDecorationManagerV1GetToplevelDecoration)
    let role = c.nullable(req.toplevel, xdgToplevel)
    let core = role.shellSurface.coreSurface
    if role.decorationId != 0:
      fail(
        role.decorationId, DecorationAlreadyConstructed,
        "toplevel already has a decoration",
      )
    let decoration = c.register(req.id, xdgDecoration, resource.version)
    if core.hasBuffer or core.pendingBuffer != nil:
      fail(decoration.id, DecorationUnconfiguredBuffer, "toplevel already has a buffer")
    decoration.decoratedToplevel = role
    role.decorationId = decoration.id
    if not core.mapping.needsConfigure:
      c.sendToplevelConfigure(role)

proc handleDecoration(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let role = resource.decoratedToplevel
  case name
  of "destroy":
    discard packet.decode(decodeZxdgToplevelDecorationV1Destroy)
    role.decorationId = 0
    c.retire(resource.id)
  of "set_mode", "unset_mode":
    if name == "set_mode":
      let req = packet.decode(decodeZxdgToplevelDecorationV1SetMode)
      if req.mode notin DecorationClientSide .. DecorationServerSide:
        fail(resource.id, DecorationInvalidMode, "invalid decoration mode")
    else:
      discard packet.decode(decodeZxdgToplevelDecorationV1UnsetMode)
    if not role.shellSurface.coreSurface.mapping.needsConfigure:
      c.sendToplevelConfigure(role, configureDecoration = true)
  else:
    fail(1, 1, "unknown toplevel decoration request")

proc handleDialogManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeXdgWmDialogV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeXdgWmDialogV1GetXdgDialog)
    let toplevel = c.nullable(req.toplevel, xdgToplevel)
    if toplevel.dialogId != 0:
      fail(resource.id, 0, "toplevel already has an xdg_dialog_v1")
    let dialog = c.register(req.id, xdgDialog, resource.version)
    dialog.dialogToplevel = toplevel
    toplevel.dialogId = dialog.id

proc setModal(c: Client, role: Resource, modal: bool) =
  if role != nil:
    role.modal = modal
    c.scene.setModal(role.shellSurface.coreSurface.layer, modal)

proc handleDialog(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let toplevel = resource.dialogToplevel
  case name
  of "destroy":
    discard packet.decode(decodeXdgDialogV1Destroy)
    if toplevel != nil:
      c.setModal(toplevel, false)
      toplevel.dialogId = 0
    c.retire(resource.id)
  of "set_modal":
    discard packet.decode(decodeXdgDialogV1SetModal)
    c.setModal(toplevel, true)
  else:
    discard packet.decode(decodeXdgDialogV1UnsetModal)
    c.setModal(toplevel, false)

func owns*(c: Client, target: Layer): bool =
  target != nil and target.identity != nil and target.identity.alive and
    target.identity.clientId == c.id and not c.closing

func ownsPopup*(c: Client, layer: Layer): bool =
  if not c.owns(layer):
    return false
  let core = c.objects.getOrDefault(layer.identity.surfaceId)
  core != nil and core.kind == surface and core.layer == layer and core.role == popupRole

func owns*(c: Client, grab: PopupGrab): bool =
  c.id == grab.clientId

proc handlePopup(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeXdgPopupDestroy)
    c.requireTopmost(resource)
    c.retirePopupGrab(resource.id)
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
    let core = resource.shellSurface.coreSurface
    if resource.grabSerial != 0 or core.mapping.isMapped:
      fail(resource.id, 0, "popup grab must precede mapping")
    let seat = c.seat
    let parent = resource.popupParent
    if parent == nil:
      fail(
        resource.shellSurface.wmBase.id, XdgInvalidPopupParent, "popup has no parent"
      )
    let parentRole = c.objects.getOrDefault(parent.roleId)
    var nestedSerial = false
    if parentRole != nil and parentRole.kind == xdgPopup:
      if parentRole.grabSerial == 0:
        fail(
          resource.shellSurface.wmBase.id, XdgInvalidPopupParent,
          "popup parent has no grab",
        )
      if parentRole.dismissed:
        c.dismissPopup(resource)
        return
      if seat.popupGrabs.len == 0 or seat.popupGrabs[^1].id != parentRole.id or
          seat.popupGrabs[^1].clientId != c.id:
        fail(
          resource.shellSurface.wmBase.id, XdgNotTopmostPopup,
          "popup parent is not topmost",
        )
      nestedSerial = req.serial == parentRole.grabSerial
    elif seat.popupGrabs.len != 0:
      c.dismissPopup(resource)
      return
    let pointerSerial = req.serial == seat.buttonSerial and c.owns(seat.pointerFocus)
    let keyboardSerial = req.serial in c.selectionSerials and c.owns(seat.keyboardFocus)
    if req.serial == 0 or not (pointerSerial or keyboardSerial or nestedSerial) or
        seat.windowGrab.target != nil or seat.drag != nil:
      c.dismissPopup(resource)
      return
    resource.grabSerial = req.serial
    seat.popupGrabs.add PopupGrab(clientId: c.id, id: resource.id)
  of "reposition":
    let req = packet.decode(decodeXdgPopupReposition)
    let rules = c.nullable(req.positioner, xdgPositioner).positioner
    if resource.shellSurface.coreSurface.mapping.isMapped and not resource.dismissed:
      if not rules.complete:
        fail(
          resource.shellSurface.wmBase.id, XdgInvalidPositioner,
          "incomplete popup positioner",
        )
      resource.popupRules = rules
      c.sendPopupConfigure(resource, some(req.token))
  else:
    fail(1, 1, "unknown request at the bound popup version")

proc clearDmaBufPlanes(c: Client, params: DmaBufParams) =
  let closed = params.closePlanes()
  c.pendingDmaBufPlanes -= closed
  c.scene.pendingDmaBufPlanes -= closed

proc clearOwnedResources(c: Client) =
  if c.toplevels.river != nil and c.toplevels.river.client == c:
    c.toplevels.releaseRiver()
  if c.activeLock != nil:
    c.activeLock = nil
    c.scene.lockClient = 0
    c.scene.lockConfirmed = false
    c.scene.sessionLockChanged()

  for i in countdown(c.bufferCopies.high, 0):
    c.retireCopy(i)
  let cursor = c.scene.cursorSurface
  if cursor != nil and cursor.clientId == c.id:
    c.scene.setCursorShape(1)
  if c.seat != nil:
    if c.seat.inputMethodClient == c.id:
      c.seat.inputMethodClient = 0
      c.seat.inputMethodGrabGeneration = 0
      c.seat.inputMethodEvents.setLen(0)
    if c.seat.textInputActive != nil and c.seat.textInputActive.clientId == c.id:
      c.seat.textInputActive = nil
    if c.seat.constraint != nil and c.seat.constraint.clientId == c.id:
      c.seat.endConstraint(c.scene)
    for i in countdown(c.seat.popupGrabs.high, 0):
      if c.seat.popupGrabs[i].clientId == c.id:
        c.seat.popupGrabs.delete(i)
  let objects = c.objects
  for _, resource in objects:
    if resource.kind == xdgImported:
      c.releaseImport(resource)
  for _, resource in objects:
    if resource.kind == xdgToplevel:
      c.forgetToplevel(resource)
  for _, resource in objects:
    case resource.kind
    of layerSurface:
      c.scene.removeDesktopSurface(resource.desktop)
      resource.desktop.layer = nil
    of surface:
      c.scene.remove(resource.layer)
      # An attachment can retain an import after its wl_buffer ID was destroyed.
      if resource.pendingBuffer != nil:
        resource.pendingBuffer.dmaImage.close()
      if resource.cachedState.buffer != nil:
        resource.cachedState.buffer.dmaImage.close()
      if resource.identity != nil:
        resource.identity.alive = false
    of dataSource, primarySource, dataControlSource:
      resource.transferSource.transport = nil
    of buffer:
      resource.dmaImage.close()
    of dmaBufParams:
      c.clearDmaBufPlanes(resource.params)
    of imageCopyCaptureFrame:
      if resource.captureBuffer != nil:
        resource.captureBuffer.dmaImage.close()
    of dataOffer:
      let offer = resource.dragOffer
      if offer != nil and offer.state == dragDropped:
        offer.state = dragInvalidated
        if offer.source.clientId != c.id:
          offer.source.cancelDragSource()
        offer.source = nil
    else:
      discard
  c.mappedSurfaces.setLen(0)
  c.popupStack.setLen(0)
  c.desktopRoles.setLen(0)

proc clearOwnedSelections(c: Client) =
  if c.seat != nil:
    if c.seat.selection != nil and c.seat.selection.clientId == c.id:
      c.seat.selection = nil
    if c.seat.primarySelection != nil and c.seat.primarySelection.clientId == c.id:
      c.seat.primarySelection = nil

proc close*(c: Client) =
  c.closing = true
  c.clearOwnedSelections()
  c.clearOwnedResources()
  c.objects.clear()
  c.transport.close()

func connected*(c: Client, id: uint64): bool =
  c.id == id and not c.closing

func toplevelAt(c: Client, layer: Layer): Resource =
  if not c.owns(layer) or not layer.mapped:
    return nil
  let core = c.objects.getOrDefault(layer.identity.surfaceId)
  if core != nil and core.kind == surface and core.layer == layer and
      core.role == toplevelRole:
    return c.objects.getOrDefault(core.roleId)
  nil

proc dropClient(c: Client) =
  c.closing = true
  c.clearOwnedSelections()
  c.clearOwnedResources()

func constraintAt*(c: Client, target: Layer): PointerConstraint =
  if c.owns(target):
    let core = c.objects.getOrDefault(target.identity.surfaceId)
    let constraint = core.pointerConstraint
    if constraint != nil and not constraint.defunct:
      for i in 0 ..< c.pointers.len:
        if c.pointers[i].listening:
          return constraint
  nil

proc sendConstraintState(
    c: Client, constraint: PointerConstraint, active: bool
) {.lameRaises.} =
  if constraint.locked:
    if active:
      c.send encodeZwpLockedPointerV1Locked(constraint.id)
    else:
      c.send encodeZwpLockedPointerV1Unlocked(constraint.id)
  elif active:
    c.send encodeZwpConfinedPointerV1Confined(constraint.id)
  else:
    c.send encodeZwpConfinedPointerV1Unconfined(constraint.id)

proc notifyConstraint*(c: Client, constraint: PointerConstraint, active: bool) =
  if not c.closing:
    try:
      c.sendConstraintState(constraint, active)
    except LameError:
      c.dropClient()

proc announceGlobal(c: Client, registryId: uint32, index: int) {.lameRaises.} =
  let kind = globals[index]
  c.send encodeWlRegistryGlobal(
    registryId, uint32(index + 1), $kind, c.globalVersion(kind)
  )
  if kind == idleInhibitManager:
    c.idleInhibitAdvertised = true
  elif kind == textInputManager:
    c.textInputAdvertised = true

proc announceOutput(c: Client, registryId: uint32, outputId: OutputId) {.lameRaises.} =
  c.send encodeWlRegistryGlobal(registryId, outputId, $output, c.globalVersion(output))

proc outputAdded*(c: Client, added: DisplayOutput) =
  if not c.closing:
    try:
      for i in 0 ..< c.registries.len:
        c.announceOutput(c.registries[i], added.id)
    except LameError:
      c.dropClient()

proc outputRemoved*(c: Client, removed: DisplayOutput) =
  if not c.closing:
    try:
      if c.activeLock != nil:
        let lock = c.activeLock
        for i in 0 ..< lock.lockSurfaceIds.len:
          let role = c.lookup(lock.lockSurfaceIds[i])
          if role.lockOutput == removed:
            c.hideSubsurfaces(role.lockCore)
            c.hideSurface(role.lockCore)
      for i in countdown(c.outputs.high, 0):
        let bound = c.outputs[i]
        if bound.attachedOutput == removed:
          for j in 0 ..< c.mappedSurfaces.len:
            c.syncSurfaceOutput(c.mappedSurfaces[j], bound)
          c.outputs.delete(i)
      for i in countdown(c.xdgOutputs.high, 0):
        if c.xdgOutputs[i].outputBase.attachedOutput == removed:
          c.xdgOutputs.delete(i)
      for i in 0 ..< c.desktopRoles.len:
        let role = c.desktopRoles[i]
        if not role.desktopClosed and role.desktop.output == removed:
          c.closeLayerSurface(role)
      for i in 0 ..< c.registries.len:
        c.send encodeWlRegistryGlobalRemove(c.registries[i], removed.id)
    except LameError:
      c.dropClient()

func surfaceOutputScale(c: Client, core: Resource): uint32 =
  if core.role == sessionLockRole:
    let role = c.objects.getOrDefault(core.roleId)
    if role != nil and role.lockOutput.active:
      return role.lockOutput.geometry.scale
  var preferred = 0'u32
  for i in 0 ..< c.scene.outputs.len:
    let output = c.scene.outputs[i]
    if core.layer.intersectsOutput(output):
      preferred = max(preferred, output.geometry.scale)
  if preferred != 0:
    return preferred
  if core.roleId != 0:
    let role = c.objects.getOrDefault(core.roleId)
    let assigned =
      if core.role == layerShellRole and not role.desktopClosed:
        role.desktop.output
      elif core.role == toplevelRole and role.wantsFullscreen:
        c.windowOutput(role)
      else:
        nil
    if assigned != nil and assigned.active:
      return assigned.geometry.scale
  c.scene.output.scale

proc syncSurfaceScale(c: Client, core: Resource) {.lameRaises.} =
  let scale = c.surfaceOutputScale(core)
  let old = core.preferredScale
  if scale == old:
    return
  core.preferredScale = scale
  if core.version >= 6 and integerScale(scale) != integerScale(old):
    c.send encodeWlSurfacePreferredBufferScale(core.id, integerScale(scale))
  if core.fractionalScaleId != 0:
    c.send encodeWpFractionalScaleV1PreferredScale(core.fractionalScaleId, scale)

proc syncMappedSurfaceOutputs(c: Client) {.lameRaises.} =
  for i in 0 ..< c.mappedSurfaces.len:
    let core = c.mappedSurfaces[i]
    for j in 0 ..< c.outputs.len:
      c.syncSurfaceOutput(core, c.outputs[j])
    c.syncSurfaceScale(core)

proc syncSurfaceOutputs*(c: Client, allSurfaces = false) =
  if not c.closing:
    try:
      c.syncMappedSurfaceOutputs()
      if allSurfaces:
        let objects = c.objects
        for _, resource in objects:
          if resource.kind == surface and
              (resource.layer == nil or not resource.layer.mapped):
            c.syncSurfaceScale(resource)
      if c.transport.wantsWrite:
        c.transport.flush()
    except LameError:
      c.dropClient()

proc updateTextInputFocus(c: Client, target: Layer) {.lameRaises.} =
  let focus =
    if c.scene.textInputEnabled and c.owns(target) and target.visible(): target else: nil
  let previous = c.textInputFocus
  if focus == previous:
    return
  c.textInputFocus = focus
  if c.seat.textInputActive != nil and c.seat.textInputActive.clientId == c.id:
    c.seat.textInputActive = nil
  for i in 0 ..< c.textInputs.len:
    let input = c.textInputs[i]
    input.pending = TextInputFields()
    input.action = textInputUnchanged
    input.update.generation = 0
    input.update.fields = TextInputFields()
    if previous != nil and previous.identity.alive:
      c.send encodeZwpTextInputV3Leave(input.id, previous.identity.surfaceId)
    if focus != nil:
      c.send encodeZwpTextInputV3Enter(input.id, focus.identity.surfaceId)

proc syncTextInputFocus*(c: Client, target: Layer) =
  if not c.closing and c.scene.textInputEnabled:
    try:
      c.updateTextInputFocus(target)
    except LameError:
      c.dropClient()

proc textInputAvailabilityChanged*(c: Client) =
  if c.closing:
    return
  let index = globals.find(textInputManager)
  let available = c.scene.textInputEnabled
  let objects = c.objects
  try:
    for _, resource in objects:
      if resource.kind == registry:
        if available:
          c.announceGlobal(resource.id, index)
        else:
          c.send encodeWlRegistryGlobalRemove(resource.id, uint32(index + 1))
    let target: Layer = if c.scene.sessionLocked: nil else: c.seat.keyboardFocus
    c.updateTextInputFocus(target)
  except LameError:
    c.dropClient()

proc deliverTextInput*(c: Client, batch: TextInputBatch) =
  let input = c.seat.textInputActive
  if c.closing or input == nil or input.clientId != c.id or
      input.update.generation != batch.generation or
      not input.containsSerial(batch.serial) or c.textInputFocus == nil:
    return
  try:
    if batch.hasDelete:
      c.send encodeZwpTextInputV3DeleteSurroundingText(
        input.id, batch.beforeLength, batch.afterLength
      )
    if batch.hasCommit:
      c.send encodeZwpTextInputV3CommitString(input.id, batch.committed)
    if batch.hasPreedit:
      c.send encodeZwpTextInputV3PreeditString(
        input.id, batch.preedit, batch.cursorBegin, batch.cursorEnd
      )
    c.send encodeZwpTextInputV3Done(input.id, batch.serial)
  except LameError:
    c.dropClient()

proc endInputMethodGrab(c: Client) =
  c.inputMethodGrab = nil
  c.inputMethodVirtualKeyboard = nil
  c.seat.inputMethodGrabGeneration = 0

proc sendInputMethodKeyboard(c: Client, event: InputEvent) {.lameRaises.} =
  let grab = c.inputMethodGrab.id
  case event.kind
  of keyboardKeymap:
    c.send encodeZwpInputMethodKeyboardGrabV2Keymap(
      grab, event.format, event.fd, event.size
    )
  of keyboardKey:
    c.send encodeZwpInputMethodKeyboardGrabV2Key(
      grab, c.seat.nextSerial(), event.time, event.code, event.state
    )
  of keyboardModifiers:
    c.send encodeZwpInputMethodKeyboardGrabV2Modifiers(
      grab,
      c.seat.nextSerial(),
      event.depressed,
      event.latched,
      event.locked,
      event.group,
    )
  else:
    discard

proc grabInputMethodKeyboard*(c: Client, event: InputEvent): bool =
  if c.closing or c.inputMethodGrab == nil:
    return false
  let input = c.seat.activeTextInput(c.scene)
  if input == nil or input.update.generation != c.seat.inputMethodGrabGeneration:
    return false
  try:
    c.sendInputMethodKeyboard(event)
    true
  except LameError:
    c.dropClient()
    false

proc syncInputPopup(
    c: Client, popup: Resource, input: TextInputObject, activated: bool
) {.lameRaises.} =
  let core = popup.candidateCore
  if input == nil or c.scene.outputs.len == 0:
    if core.layer != nil and core.layer.mapped:
      c.hideSubsurfaces(core)
      c.hideSurface(core)
    popup.lastTextRectangle = default(Option[TextRectangle])
    return

  let focus = c.seat.keyboardFocus
  let rectangle = input.update.fields.rectangle.get(TextRectangle())
  let caret = Rect(
    x: focus.originX + rectangle.x,
    y: focus.originY + rectangle.y,
    width: rectangle.width,
    height: rectangle.height,
  )
  let fixed = c.scene.findOutput(focus.rootLayer().fixedOutputId)
  let output =
    if fixed != nil:
      fixed
    else:
      c.scene.outputFor(caret)
  let area = output.bounds()
  # Include attached subsurfaces and surface offsets in the popup's logical size.
  let bounds = c.surfaceBounds(core)
  let x = clamp(caret.x, area.x, max(area.x, area.x + area.width - bounds.width))
  let below = caret.y + caret.height
  let roomBelow = area.y + area.height - below
  let top =
    if roomBelow < bounds.height and caret.y - area.y > roomBelow:
      caret.y - bounds.height
    else:
      below
  let y = clamp(top, area.y, max(area.y, area.y + area.height - bounds.height))
  if core.hasBuffer:
    if not core.layer.mapped:
      c.showSurface(core, nil, nil)
      c.updateSurfaceTree(core, ownCommit = false)
    if core.layer.fixedOutputId != output.id:
      core.layer.fixedOutputId = output.id
      c.scene.markChanged()
    c.scene.moveWindow(core.layer, x, y)

  if input.update.fields.rectangle.isSome:
    let relative = TextRectangle(
      x: int32(clamp(caret.x - x + bounds.x, int64(low(int32)), int64(high(int32)))),
      y: int32(clamp(caret.y - y + bounds.y, int64(low(int32)), int64(high(int32)))),
      width: rectangle.width,
      height: rectangle.height,
    )
    if activated or popup.lastTextRectangle != some(relative):
      c.send encodeZwpInputPopupSurfaceV2TextInputRectangle(
        popup.id, relative.x, relative.y, relative.width, relative.height
      )
      popup.lastTextRectangle = some(relative)
  else:
    popup.lastTextRectangle = default(Option[TextRectangle])

proc syncInputMethod*(c: Client, input: TextInputObject) =
  let ime = c.activeInputMethod
  if c.closing or ime == nil:
    return
  try:
    let update =
      if input == nil:
        TextInputUpdate()
      else:
        input.update
    if ime.inputMethodGeneration != 0 and ime.inputMethodGeneration != update.generation:
      c.endInputMethodGrab()
      ime.inputMethodGeneration = 0
      ime.inputMethodSerials.forgetPending()
      ime.inputMethodPending = TextInputBatch()
      c.send encodeZwpInputMethodV2Deactivate(ime.id)
      c.send encodeZwpInputMethodV2Done(ime.id)
      ime.inputMethodSerials.record(TextInputUpdate())
    let activated =
      update.generation != 0 and ime.inputMethodGeneration != update.generation
    if activated:
      c.send encodeZwpInputMethodV2Activate(ime.id)
    for i in 0 ..< ime.popupIds.len:
      c.syncInputPopup(c.lookup(ime.popupIds[i]), input, activated)
    if update.generation == 0 or
        (not activated and ime.inputMethodSerial == update.serial):
      return
    let fields = update.fields
    if fields.surrounding.isSome:
      let surrounding = fields.surrounding.get()
      c.send encodeZwpInputMethodV2SurroundingText(
        ime.id, surrounding.text, uint32(surrounding.cursor), uint32(surrounding.anchor)
      )
    c.send encodeZwpInputMethodV2TextChangeCause(ime.id, fields.changeCause)
    if fields.content.isSome:
      let content = fields.content.get()
      c.send encodeZwpInputMethodV2ContentType(ime.id, content.hint, content.purpose)
    c.send encodeZwpInputMethodV2Done(ime.id)
    ime.inputMethodGeneration = update.generation
    ime.inputMethodSerial = update.serial
    ime.inputMethodSerials.record(update)
  except LameError:
    c.dropClient()

proc idleInhibitAvailabilityChanged*(c: Client) =
  if c.closing:
    return
  let index = globals.find(idleInhibitManager)
  let available = c.scene.enableIdleInhibit
  let objects = c.objects
  try:
    for _, resource in objects:
      case resource.kind
      of registry:
        if available:
          c.announceGlobal(resource.id, index)
        else:
          c.send encodeWlRegistryGlobalRemove(resource.id, uint32(index + 1))
      of idleInhibitManager:
        if not available:
          resource.idleManagerActive = false
      else:
        discard
  except LameError:
    c.dropClient()

proc dismissPopupGrab*(c: Client, grab: PopupGrab) =
  try:
    let popup = c.objects.getOrDefault(grab.id)
    if popup != nil and popup.kind == xdgPopup:
      c.dismissChildren(popup.shellSurface.coreSurface)
      c.dismissPopup(popup)
    else:
      c.retirePopupGrab(grab.id)
  except LameError:
    c.dropClient()

proc invalidateSelectionOffer(offer: var Resource) =
  if offer != nil:
    offer.transferSource = nil
    offer = nil

proc invalidateOffer(device: Resource) =
  device.selectionOffer.invalidateSelectionOffer()

proc advertiseOffer(
    c: Client, device, offer: Resource, source: DataSource
) {.lameRaises.} =
  c.send encodeWlDataDeviceDataOffer(device.id, offer.id)
  for i in 0 ..< source.mimeTypes.len:
    c.send encodeWlDataOfferOffer(offer.id, source.mimeTypes[i])

proc sendSelection(c: Client, device: Resource, source: DataSource) {.lameRaises.} =
  device.invalidateOffer()
  var offerId = 0'u32
  if source != nil:
    let offer = c.registerOffer(device.version)
    offerId = offer.id
    offer.transferSource = source
    device.selectionOffer = offer
    c.advertiseOffer(device, offer, source)
  c.send encodeWlDataDeviceSelection(device.id, offerId)

proc sendPrimarySelection(
    c: Client, device: Resource, source: DataSource
) {.lameRaises.} =
  device.invalidateOffer()
  var offerId = 0'u32
  if source != nil:
    let offer = c.registerServerResource(primaryOffer, device.version)
    offerId = offer.id
    offer.transferSource = source
    device.selectionOffer = offer
    c.send encodeZwpPrimarySelectionDeviceV1DataOffer(device.id, offerId)
    for i in 0 ..< source.mimeTypes.len:
      c.send encodeZwpPrimarySelectionOfferV1Offer(offerId, source.mimeTypes[i])
  c.send encodeZwpPrimarySelectionDeviceV1Selection(device.id, offerId)

proc sendControlSelection(
    c: Client, device: Resource, source: DataSource, primary: bool
) {.lameRaises.} =
  if primary:
    device.primarySelectionOffer.invalidateSelectionOffer()
  else:
    device.invalidateOffer()
  var offerId = 0'u32
  if source != nil:
    let offer = c.registerServerResource(dataControlOffer, device.version)
    offerId = offer.id
    offer.transferSource = source
    if primary:
      device.primarySelectionOffer = offer
    else:
      device.selectionOffer = offer
    c.send encodeExtDataControlDeviceV1DataOffer(device.id, offerId)
    for i in 0 ..< source.mimeTypes.len:
      c.send encodeExtDataControlOfferV1Offer(offerId, source.mimeTypes[i])
  if primary:
    c.send encodeExtDataControlDeviceV1PrimarySelection(device.id, offerId)
  else:
    c.send encodeExtDataControlDeviceV1Selection(device.id, offerId)

func dataControlSelection(c: Client, primary: bool): DataSource =
  if c.scene.sessionLocked:
    return nil
  if primary: c.seat.primarySelection else: c.seat.selection

proc updateDataControl(c: Client) {.lameRaises.} =
  if c.dataControlDevices.len == 0:
    return
  let selection = c.dataControlSelection(primary = false)
  if c.advertisedControlSelection != selection:
    for i in 0 ..< c.dataControlDevices.len:
      c.sendControlSelection(c.dataControlDevices[i], selection, primary = false)
    c.advertisedControlSelection = selection
  let primary = c.dataControlSelection(primary = true)
  if c.advertisedControlPrimarySelection != primary:
    for i in 0 ..< c.dataControlDevices.len:
      c.sendControlSelection(c.dataControlDevices[i], primary, primary = true)
    c.advertisedControlPrimarySelection = primary

proc updateSelections(c: Client, focused: bool) {.lameRaises.} =
  if focused:
    let source = c.seat.selection
    if not c.selectionFocused or c.advertisedSelection != source:
      for i in 0 ..< c.dataDevices.len:
        c.sendSelection(c.dataDevices[i], source)
      c.advertisedSelection = source
    let primary = c.seat.primarySelection
    if not c.selectionFocused or c.advertisedPrimarySelection != primary:
      for i in 0 ..< c.primaryDevices.len:
        c.sendPrimarySelection(c.primaryDevices[i], primary)
      c.advertisedPrimarySelection = primary
    c.selectionFocused = true
  elif c.selectionFocused:
    for i in 0 ..< c.dataDevices.len:
      c.dataDevices[i].invalidateOffer()
    for i in 0 ..< c.primaryDevices.len:
      c.sendPrimarySelection(c.primaryDevices[i], nil)
    c.selectionFocused = false
    c.advertisedSelection = nil
    c.advertisedPrimarySelection = nil
    c.selectionSerials = default(typeof(c.selectionSerials))
    c.nextSelectionSerial = 0

proc syncSelections*(c: Client, target: Layer) =
  if not c.closing:
    try:
      c.updateSelections(not c.scene.sessionLocked and c.owns(target))
      c.updateDataControl()
    except LameError:
      c.dropClient()

proc outputModeChanged*(c: Client, changed: DisplayOutput, previous: DisplayOutput) =
  if not c.closing:
    try:
      let geometry = changed.geometry
      let old = previous.geometry
      let moved = changed.x != previous.x or changed.y != previous.y
      let resized =
        geometry.logicalWidth != old.logicalWidth or
        geometry.logicalHeight != old.logicalHeight
      let modeChanged =
        geometry.modeWidth != old.modeWidth or geometry.modeHeight != old.modeHeight or
        geometry.refreshMilliHz != old.refreshMilliHz
      let integerScaleChanged = geometry.integerScale() != old.integerScale()
      if moved or resized:
        for i in 0 ..< c.xdgOutputs.len:
          let bound = c.xdgOutputs[i]
          if bound.outputBase.attachedOutput == changed:
            c.sendXdgOutputUpdate(bound, moved, resized)
      if moved or resized or modeChanged or integerScaleChanged:
        for i in 0 ..< c.outputs.len:
          let bound = c.outputs[i]
          if bound.attachedOutput != changed:
            continue
          if moved:
            c.sendOutputGeometry(bound)
          if integerScaleChanged and bound.version >= 2:
            c.send encodeWlOutputScale(bound.id, geometry.integerScale())
          if modeChanged:
            c.sendOutputMode(bound)
          c.sendOutputDone(bound)
      if c.activeLock != nil and (moved or resized):
        let lock = c.activeLock
        for i in 0 ..< lock.lockSurfaceIds.len:
          let role = c.lookup(lock.lockSurfaceIds[i])
          if role.lockOutput == changed:
            if moved:
              c.updateSurfaceTree(role.lockCore, ownCommit = false)
            if resized:
              c.sendLockConfigure(role)
    except LameError:
      c.dropClient()

proc updateOutputConstraints(c: Client) {.lameRaises.} =
  let objects = c.objects
  for _, role in objects:
    if role.kind == xdgToplevel and
        not role.shellSurface.coreSurface.mapping.needsConfigure:
      if role.window.mode == windowed:
        c.updateWindowedBounds(role)
      else:
        c.configureWindowMode(role, notifyUnchanged = false)

proc outputConstraintsChanged*(c: Client) =
  if not c.closing:
    try:
      c.updateOutputConstraints()
      c.updatePopups()
    except LameError:
      c.dropClient()

proc desktopLayoutChanged*(c: Client, workAreaChanged: bool) =
  if c.closing:
    return
  try:
    for i in 0 ..< c.desktopRoles.len:
      let role = c.desktopRoles[i]
      if role.desktop.initialized and role.desktop.output != nil:
        c.sendLayerConfigure(role)
    if workAreaChanged:
      c.updateOutputConstraints()
    c.updatePopups()
    if c.transport.wantsWrite:
      c.transport.flush()
  except LameError:
    c.dropClient()

proc updateSuspension*(c: Client) =
  if not c.closing:
    try:
      c.syncSuspension()
    except LameError:
      c.dropClient()

proc updateActivation*(c: Client, layer: Layer, active: bool) =
  let role = c.toplevelAt(layer)
  if role != nil and role.window.activated != active:
    role.window.activated = active
    try:
      c.sendToplevelConfigure(role)
    except LameError:
      c.dropClient()

func resizeDimension(size: int64, low, high, output: int32): int32 =
  let minimum = min(output, max(low, 1))
  let maximum =
    if high == 0:
      output
    else:
      min(high, output)
  int32(clamp(size, int64(minimum), int64(max(minimum, maximum))))

func mappedRole(role: Resource): bool =
  role != nil and role.shellSurface.coreSurface.mapping.isMapped() and
    role.shellSurface.coreSurface.layer != nil

proc mappedWindows*(registry: ToplevelRegistry): seq[ManagedWindow] =
  result = @[]
  let roles = registry.roles
  for key, role in roles:
    if role.mappedRole():
      let parent = role.transientParent
      let limits = role.limits
      result.add(
        ManagedWindow(
          id: key,
          parentId: (if parent.mappedRole(): parent.toplevelKey else: 0'u64),
          title: role.title,
          appId: role.appId,
          bounds: role.shellSurface.coreSurface.layer.bounds,
          minWidth: limits.minWidth,
          minHeight: limits.minHeight,
          maxWidth: limits.maxWidth,
          maxHeight: limits.maxHeight,
        )
      )

proc requestWindowPlacement*(c: Client, id: uint64, bounds: Rect): bool {.lameRaises.} =
  let role = c.toplevels.roles.getOrDefault(id)
  if not role.mappedRole() or c.closing:
    return false
  let core = role.shellSurface.coreSurface
  let layer = core.layer
  if c.objects.getOrDefault(role.id) != role or layer.windowMode != windowed or
      role.wantsMaximized or role.wantsFullscreen or not core.mapping.canConfigure() or
      (c.seat != nil and c.seat.windowGrab.target == layer):
    return false
  let limits = role.limits
  if bounds.width < limits.minWidth or bounds.height < limits.minHeight or
      (limits.maxWidth > 0 and bounds.width > limits.maxWidth) or
      (limits.maxHeight > 0 and bounds.height > limits.maxHeight):
    return false
  let prior = role.window
  if prior.place and prior.x == bounds.x and prior.y == bounds.y and
      prior.width == int32(bounds.width) and prior.height == int32(bounds.height):
    return true
  if not prior.place and layer.bounds == bounds:
    return true
  inc layer.positionGeneration
  role.window = WindowConfigure(
    width: int32(bounds.width),
    height: int32(bounds.height),
    x: bounds.x,
    y: bounds.y,
    place: true,
    activated: prior.activated,
    positionGeneration: layer.positionGeneration,
  )
  c.sendToplevelConfigure(role)
  true

proc updateWindowGrab*(c: Client, grab: WindowGrab, x, y: WireFixed, done: bool) =
  let layer = grab.target
  let role = c.toplevelAt(layer)
  if role == nil:
    return
  let dx = (int64(int32(x)) shr 8) - grab.pointerX
  let dy = (int64(int32(y)) shr 8) - grab.pointerY
  if grab.edges == 0:
    c.scene.positionWindow(layer, grab.bounds.x + dx, grab.bounds.y + dy)
    try:
      c.updateWindowedBounds(role)
      c.updatePopups()
    except LameError:
      c.dropClient()
    return
  var width = grab.bounds.width
  var height = grab.bounds.height
  if (grab.edges and 4) != 0:
    width -= dx
  elif (grab.edges and 8) != 0:
    width += dx
  if (grab.edges and 1) != 0:
    height -= dy
  elif (grab.edges and 2) != 0:
    height += dy
  let bounds = role.limits
  let area = c.scene.outputBounds(c.scene.outputFor(grab.bounds))
  let w =
    if (grab.edges and 12) != 0:
      resizeDimension(width, bounds.minWidth, bounds.maxWidth, int32(area.width))
    else:
      int32(width)
  let h =
    if (grab.edges and 3) != 0:
      resizeDimension(height, bounds.minHeight, bounds.maxHeight, int32(area.height))
    else:
      int32(height)
  if not done and role.window.width == w and role.window.height == h:
    return
  role.window.width = w
  role.window.height = h
  role.window.resizing = not done
  try:
    c.sendToplevelConfigure(role)
  except LameError:
    c.dropClient()

proc sendDevice(
    c: Client, device: Resource, event: InputEvent, target: Layer, serial: uint32
) {.lameRaises.} =
  let id = device.id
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
  of pointerRelativeMotion, pointerGesture:
    return
  if device.kind == inputPointer and device.version >= 5:
    c.send encodeWlPointerFrame(id)
  if serial != 0 and c.experimentalXdgShell and c.scene.manageWindows and
      event.kind in
      {pointerEnter, pointerButton, keyboardEnter, keyboardKey, keyboardModifiers}:
    let previous =
      (c.nextActivationTrigger + c.activationTriggers.len - 1) mod
      c.activationTriggers.len
    if c.activationTriggers[previous].serial != serial:
      c.activationTriggers[c.nextActivationTrigger] = newTrigger(serial)
      c.nextActivationTrigger =
        (c.nextActivationTrigger + 1) mod c.activationTriggers.len
  if c.selectionFocused and
      event.kind in {keyboardEnter, keyboardKey, keyboardModifiers, pointerButton} and
      serial notin c.selectionSerials:
    # Selection clients can submit the key, modifier, or button serial that
    # triggered the operation by the time their request reaches the compositor.
    c.selectionSerials[c.nextSelectionSerial] = serial
    c.nextSelectionSerial = (c.nextSelectionSerial + 1) mod c.selectionSerials.len

proc deliverRelativeMotion(c: Client, event: InputEvent) {.lameRaises.} =
  let highTime = uint32(event.motionUsec shr 32)
  let lowTime = uint32(event.motionUsec and uint64(high(uint32)))
  for i in 0 ..< c.relativePointers.len:
    let relative = c.relativePointers[i]
    let pointer = relative.relativePointerBase
    if pointer.listening and c.objects.getOrDefault(pointer.id) == pointer:
      c.send encodeZwpRelativePointerV1RelativeMotion(
        relative.id, highTime, lowTime, event.dx, event.dy, event.dxUnaccel,
        event.dyUnaccel,
      )

proc sendGesture(
    c: Client, device: Resource, event: GestureEvent, surfaceId, serial: uint32
) {.lameRaises.} =
  let id = device.id
  case event.phase
  of gestureBegin:
    case device.kind
    of swipeGesture:
      c.send encodeZwpPointerGestureSwipeV1Begin(
        id, serial, event.time, surfaceId, event.fingers
      )
    of pinchGesture:
      c.send encodeZwpPointerGesturePinchV1Begin(
        id, serial, event.time, surfaceId, event.fingers
      )
    else:
      c.send encodeZwpPointerGestureHoldV1Begin(
        id, serial, event.time, surfaceId, event.fingers
      )
    device.gestureActive = true
  of gestureUpdate:
    case device.kind
    of swipeGesture:
      c.send encodeZwpPointerGestureSwipeV1Update(id, event.time, event.dx, event.dy)
    of pinchGesture:
      c.send encodeZwpPointerGesturePinchV1Update(
        id, event.time, event.dx, event.dy, event.scale, event.rotation
      )
    else:
      discard
  of gestureEnd:
    let cancelled = int32(event.cancelled)
    case device.kind
    of swipeGesture:
      c.send encodeZwpPointerGestureSwipeV1End(id, serial, event.time, cancelled)
    of pinchGesture:
      c.send encodeZwpPointerGesturePinchV1End(id, serial, event.time, cancelled)
    else:
      c.send encodeZwpPointerGestureHoldV1End(id, serial, event.time, cancelled)
    device.gestureActive = false

proc deliverGesture(
    c: Client, event: GestureEvent, target: Layer, serial: uint32
) {.lameRaises.} =
  let kind =
    case event.kind
    of gestureSwipe: swipeGesture
    of gesturePinch: pinchGesture
    of gestureHold: holdGesture
  for i in 0 ..< c.gestures.len:
    let device = c.gestures[i]
    if device.kind == kind:
      if event.phase == gestureBegin:
        let pointer = device.gesturePointer
        if pointer.listening and c.objects.getOrDefault(pointer.id) == pointer:
          c.sendGesture(device, event, target.identity.surfaceId, serial)
      elif device.gestureActive:
        c.sendGesture(device, event, 0, serial)

proc releaseGesturePointer(c: Client, pointer: Resource) {.lameRaises.} =
  var serial = 0'u32
  for i in 0 ..< c.gestures.len:
    let device = c.gestures[i]
    if device.gesturePointer == pointer and device.gestureActive:
      if serial == 0:
        serial = c.seat.nextSerial()
      c.sendGesture(
        device,
        GestureEvent(phase: gestureEnd, time: c.seat.gesture.time, cancelled: true),
        0,
        serial,
      )

proc deliverInput*(c: Client, event: InputEvent, target: Layer, serial: uint32) =
  if c.closing:
    return
  try:
    case event.kind
    of seatCapabilities:
      if (event.capabilities and SeatPointer) == 0:
        for i in 0 ..< c.pointers.len:
          c.pointers[i].listening = false
      if (event.capabilities and SeatKeyboard) == 0:
        for i in 0 ..< c.keyboards.len:
          c.keyboards[i].listening = false
      for i in 0 ..< c.seats.len:
        c.sendDevice(c.seats[i], event, target, serial)
    of pointerEnter, pointerLeave, pointerMotion, pointerButton, pointerAxis:
      for i in 0 ..< c.pointers.len:
        if c.pointers[i].listening:
          c.sendDevice(c.pointers[i], event, target, serial)
    of pointerRelativeMotion:
      c.deliverRelativeMotion(event)
    of pointerGesture:
      c.deliverGesture(event.gesture, target, serial)
    else:
      for i in 0 ..< c.keyboards.len:
        if c.keyboards[i].listening:
          c.sendDevice(c.keyboards[i], event, target, serial)
  except LameError:
    c.dropClient()

proc removeDevice(devices: var seq[Resource], id: uint32) =
  for i in 0 ..< devices.len:
    if devices[i].id == id:
      devices.delete(i)
      break

proc registerGesture(
    c: Client, id, pointerId: uint32, kind: Kind, version: uint32
) {.lameRaises.} =
  let pointer = c.nullable(pointerId, inputPointer)
  let gesture = c.register(id, kind, version)
  gesture.gesturePointer = pointer
  c.gestures.add(gesture)

proc handlePointerGestures(
    c: Client, manager: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "get_swipe_gesture":
    let req = packet.decode(decodeZwpPointerGesturesV1GetSwipeGesture)
    c.registerGesture(req.id, req.pointer, swipeGesture, min(manager.version, 2'u32))
  of "get_pinch_gesture":
    let req = packet.decode(decodeZwpPointerGesturesV1GetPinchGesture)
    c.registerGesture(req.id, req.pointer, pinchGesture, min(manager.version, 2'u32))
  of "get_hold_gesture":
    let req = packet.decode(decodeZwpPointerGesturesV1GetHoldGesture)
    c.registerGesture(req.id, req.pointer, holdGesture, manager.version)
  else:
    discard packet.decode(decodeZwpPointerGesturesV1Release)
    c.retire(manager.id)

proc sendDragAction(c: Client, offer: DragOffer, action: uint32) {.lameRaises.} =
  if action != offer.action or not offer.actionAnnounced:
    offer.action = action
    offer.actionAnnounced = true
    if offer.version >= 3:
      c.send encodeWlDataOfferAction(offer.id, action)
    let source = offer.source
    if source.version >= 3:
      source.notifySource(encodeWlDataSourceAction(source.id, action))

proc enterDragTarget*(c: Client, drag: DragSession, target: Layer) =
  if c.dataDevices.len == 0:
    return
  # The first live data device owns drag focus for this client.
  let device = c.dataDevices[0]
  let source = drag.source
  let serial = c.seat.nextSerial()
  try:
    var offerId = 0'u32
    if source != nil:
      let resource = c.registerOffer(device.version)
      offerId = resource.id
      let offer =
        DragOffer(source: source, id: offerId, version: device.version, serial: serial)
      resource.dragOffer = offer
      c.advertiseOffer(device, resource, source)
      if device.version >= 3:
        c.send encodeWlDataOfferSourceActions(offerId, source.actions)
      elif (source.actions and DragCopy) != 0:
        c.sendDragAction(offer, DragCopy)
      drag.offer = offer
    c.send encodeWlDataDeviceEnter(
      device.id,
      serial,
      target.identity.surfaceId,
      localCoordinate(c.seat.pointerX, target.originX),
      localCoordinate(c.seat.pointerY, target.originY),
      offerId,
    )
    drag.target = target
    drag.deviceId = device.id
  except LameError:
    c.dropClient()

proc moveDragTarget*(c: Client, drag: DragSession, time: uint32) =
  let target = drag.target
  try:
    c.send encodeWlDataDeviceMotion(
      drag.deviceId,
      time,
      localCoordinate(c.seat.pointerX, target.originX),
      localCoordinate(c.seat.pointerY, target.originY),
    )
  except LameError:
    c.dropClient()

proc leaveDragTarget*(c: Client, drag: DragSession) =
  let deviceId = drag.deviceId
  drag.offer.invalidateDragOffer()
  drag.target = nil
  drag.offer = nil
  drag.deviceId = 0
  if c != nil and not c.closing and deviceId != 0:
    try:
      c.send encodeWlDataDeviceLeave(deviceId)
    except LameError:
      c.dropClient()

proc dropDragTarget*(c: Client, drag: DragSession): bool =
  let offer = drag.offer
  if drag.source != nil and (
    offer == nil or offer.state != dragEntered or offer.action == 0 or
    (offer.version >= 3 and not offer.accepted)
  ):
    return false
  try:
    c.send encodeWlDataDeviceDrop(drag.deviceId)
    if offer != nil:
      offer.state = dragDropped
      offer.inAsk = offer.action == DragAsk
      let source = offer.source
      if source.version >= 3:
        source.notifySource(encodeWlDataSourceDndDropPerformed(source.id))
    result = true
  except LameError:
    c.dropClient()
    result = false

proc hideDragIcon*(c: Client, icon: SurfaceIdentity) =
  if icon != nil and icon.alive:
    let core = c.objects.getOrDefault(icon.surfaceId)
    try:
      c.hideSubsurfaces(core)
      c.hideSurface(core)
    except LameError:
      c.dropClient()

proc cancelDrag*(drag: DragSession) =
  drag.source.cancelDragSource()

func hasSelectionFocus(c: Client): bool =
  let focus = c.seat.keyboardFocus
  not c.scene.sessionLocked and c.owns(focus) and focus.mapped

func validSelectionSerial(c: Client, serial: uint32): bool =
  serial != 0 and serial in c.selectionSerials and c.hasSelectionFocus()

proc addMimeType(source: DataSource, mime: string) {.lameRaises.} =
  if not source.used and mime.len > 0 and mime notin source.mimeTypes:
    if source.mimeTypes.len >= MaxDataMimeTypes or
        mime.len > MaxDataMimeBytes - source.mimeBytes:
      fail(1, 2, "data source MIME type limit reached")
    source.mimeTypes.add(mime)
    source.mimeBytes += mime.len

proc handleDataManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "create_data_source":
    let req = packet.decode(decodeWlDataDeviceManagerCreateDataSource)
    let source = c.register(req.id, dataSource, resource.version)
    let actions = if resource.version < 3: DragCopy else: 0'u32
    source.transferSource = DataSource(
      id: req.id,
      version: resource.version,
      clientId: c.id,
      transport: c.transport,
      actions: actions,
    )
  else:
    let req = packet.decode(decodeWlDataDeviceManagerGetDataDevice)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "data device requires a wl_seat")
    let device = c.register(req.id, dataDevice, resource.version)
    if c.hasSelectionFocus():
      c.updateSelections(true)
      c.sendSelection(device, c.seat.selection)
    c.dataDevices.add(device)

proc handleDataSource(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let source = resource.transferSource
  case name
  of "offer":
    source.addMimeType(packet.decode(decodeWlDataSourceOffer).mimeType)
  of "destroy":
    discard packet.decode(decodeWlDataSourceDestroy)
    if c.seat.selection == source:
      c.seat.selection = nil
    source.transport = nil
    c.retire(resource.id)
    if c.hasSelectionFocus():
      c.updateSelections(true)
  else:
    let req = packet.decode(decodeWlDataSourceSetActions)
    if (req.dndActions and not DragActions) != 0:
      fail(resource.id, DataSourceInvalidMask, "invalid drag-and-drop action mask")
    if source.used or source.actionsSet:
      fail(resource.id, DataSourceInvalid, "drag-and-drop actions are already set")
    source.actions = req.dndActions
    source.actionsSet = true

proc handleDataDevice(
    c: Client, device: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "set_selection":
    let req = packet.decode(decodeWlDataDeviceSetSelection)
    let resource = c.nullable(req.source, dataSource)
    let source: DataSource = if resource == nil: nil else: resource.transferSource
    if source != nil and source.used:
      fail(device.id, DataDeviceUsedSource, "data source has already been used")
    if source != nil and source.actionsSet:
      fail(
        source.id, DataSourceInvalid, "drag-and-drop source cannot set the selection"
      )
    if c.validSelectionSerial(req.serial):
      c.seat.selection.replaceSelection(source)
      c.updateSelections(true)
  of "start_drag":
    let req = packet.decode(decodeWlDataDeviceStartDrag)
    let resource = c.nullable(req.source, dataSource)
    let origin = c.nullable(req.origin, surface)
    let icon = c.nullable(req.icon, surface)
    let source: DataSource = if resource == nil: nil else: resource.transferSource
    if source != nil and source.used:
      fail(device.id, DataDeviceUsedSource, "data source has already been used")
    let seat = c.seat
    if c.scene.sessionLocked or seat.drag != nil or seat.windowGrab.target != nil or
        seat.popupGrabs.len != 0 or req.serial == 0 or req.serial != seat.buttonSerial or
        seat.buttons.len != 1 or origin.layer == nil or not origin.layer.mapped or
        origin.layer != seat.pointerFocus:
      return
    var identity: SurfaceIdentity = nil
    if icon != nil:
      if icon.xdgSurfaceId != 0 or icon.role notin {noRole, dragIconRole}:
        fail(device.id, DataDeviceRole, "drag icon surface already has a role")
      icon.role = dragIconRole
      identity = icon.identity
    if source != nil:
      source.used = true
    seat.drag = DragSession(
      origin: origin.layer, icon: identity, source: source, button: seat.serialButton
    )
    seat.discardDragButtons = true
    seat.buttonSerial = 0
    if icon != nil:
      c.updateSurfaceTree(icon, false)
  else:
    discard packet.decode(decodeWlDataDeviceRelease)
    let drag = c.seat.drag
    if drag != nil and drag.deviceId == device.id and
        drag.target.identity.clientId == c.id:
      leaveDragTarget(nil, drag)
    device.invalidateOffer()
    c.dataDevices.removeDevice(device.id)
    c.retire(device.id)

proc handleDragOffer(
    c: Client, offer: DragOffer, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if offer.state == dragFinished and name != "destroy":
    let code = if name == "finish": DataOfferInvalidFinish else: DataOfferInvalid
    fail(offer.id, code, "drag-and-drop offer has already finished")
  let source = offer.source
  let live = source != nil and source.transport != nil
  case name
  of "accept":
    let req = packet.decode(decodeWlDataOfferAccept)
    if live and req.serial == offer.serial:
      var mime = default(Option[string])
      if req.mimeType.isSome and req.mimeType.get in source.mimeTypes:
        mime = req.mimeType
      offer.accepted = mime.isSome
      source.notifySource(encodeWlDataSourceTarget(source.id, mime))
  of "receive":
    let req = packet.decode(decodeWlDataOfferReceive)
    if live and req.mimeType in source.mimeTypes:
      # Dispatch closes the original FD after enqueue duplicates it.
      source.notifySource(encodeWlDataSourceSend(source.id, req.mimeType, req.fd))
  of "destroy":
    discard packet.decode(decodeWlDataOfferDestroy)
    if offer.state == dragDropped:
      if offer.version < 3:
        offer.finishDragOffer()
      else:
        source.cancelDragSource()
    offer.invalidateDragOffer()
    c.retire(offer.id)
  of "finish":
    discard packet.decode(decodeWlDataOfferFinish)
    if offer.state != dragDropped or not offer.accepted or
        offer.action notin [DragCopy, DragMove]:
      fail(
        offer.id, DataOfferInvalidFinish, "drag-and-drop offer is not ready to finish"
      )
    offer.finishDragOffer()
  else:
    let req = packet.decode(decodeWlDataOfferSetActions)
    if (req.dndActions and not DragActions) != 0:
      fail(
        offer.id, DataOfferInvalidMask, "invalid destination drag-and-drop action mask"
      )
    let preferred = req.preferredAction
    if preferred != 0 and (
      preferred notin [DragCopy, DragMove, DragAsk] or
      (preferred and req.dndActions) == 0
    ):
      fail(offer.id, DataOfferInvalidAction, "invalid preferred drag-and-drop action")
    if live:
      let available = req.dndActions and source.actions
      if offer.state == dragDropped:
        if offer.inAsk:
          if preferred notin [DragCopy, DragMove] or (preferred and available) == 0:
            fail(
              offer.id, DataOfferInvalidAction,
              "choose a final action offered by the source",
            )
          offer.action = preferred
      else:
        var action = 0'u32
        if (preferred and available) != 0:
          action = preferred
        else:
          for candidate in [DragCopy, DragMove, DragAsk]:
            if (candidate and available) != 0:
              action = candidate
              break
        c.sendDragAction(offer, action)

proc handleDataOffer(
    c: Client, offer: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if offer.dragOffer != nil:
    c.handleDragOffer(offer.dragOffer, name, packet)
    return
  case name
  of "accept":
    discard packet.decode(decodeWlDataOfferAccept)
  of "receive":
    let req = packet.decode(decodeWlDataOfferReceive)
    let source = offer.transferSource
    if source != nil and source == c.seat.selection and c.hasSelectionFocus():
      source.sendSelectionData(req.mimeType, req.fd)
  of "destroy":
    discard packet.decode(decodeWlDataOfferDestroy)
    offer.transferSource = nil
    c.retire(offer.id)
  of "finish":
    discard packet.decode(decodeWlDataOfferFinish)
    fail(offer.id, DataOfferInvalidFinish, "finish requires a drag-and-drop offer")
  else:
    discard packet.decode(decodeWlDataOfferSetActions)
    fail(offer.id, DataOfferInvalid, "set_actions requires a drag-and-drop offer")

proc handlePrimaryManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "create_source":
    let req = packet.decode(decodeZwpPrimarySelectionDeviceManagerV1CreateSource)
    let source = c.register(req.id, primarySource)
    source.transferSource = DataSource(
      kind: primaryDataSource,
      id: req.id,
      version: 1,
      clientId: c.id,
      transport: c.transport,
    )
  of "get_device":
    let req = packet.decode(decodeZwpPrimarySelectionDeviceManagerV1GetDevice)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "primary selection device requires a wl_seat")
    let device = c.register(req.id, primaryDevice)
    if c.hasSelectionFocus():
      c.updateSelections(true)
      c.sendPrimarySelection(device, c.seat.primarySelection)
    c.primaryDevices.add(device)
  else:
    discard packet.decode(decodeZwpPrimarySelectionDeviceManagerV1Destroy)
    c.retire(resource.id)

proc handlePrimarySource(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let source = resource.transferSource
  if name == "offer":
    source.addMimeType(packet.decode(decodeZwpPrimarySelectionSourceV1Offer).mimeType)
  else:
    discard packet.decode(decodeZwpPrimarySelectionSourceV1Destroy)
    if c.seat.primarySelection == source:
      c.seat.primarySelection = nil
    source.transport = nil
    c.retire(resource.id)
    if c.hasSelectionFocus():
      c.updateSelections(true)

proc handlePrimaryDevice(
    c: Client, device: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "set_selection":
    let req = packet.decode(decodeZwpPrimarySelectionDeviceV1SetSelection)
    let resource = c.nullable(req.source, primarySource)
    let source: DataSource = if resource == nil: nil else: resource.transferSource
    if not c.validSelectionSerial(req.serial) or (source != nil and source.used):
      return
    let seat = c.seat
    let previousSerial = seat.primarySelectionSerial
    if previousSerial != 0 and previousSerial in c.selectionSerials and
        req.serial - previousSerial >= 0x8000_0000'u32:
      return
    seat.primarySelection.replaceSelection(source)
    seat.primarySelectionSerial = req.serial
    c.updateSelections(true)
  else:
    discard packet.decode(decodeZwpPrimarySelectionDeviceV1Destroy)
    device.invalidateOffer()
    c.primaryDevices.removeDevice(device.id)
    c.retire(device.id)

proc handlePrimaryOffer(
    c: Client, offer: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "receive":
    let req = packet.decode(decodeZwpPrimarySelectionOfferV1Receive)
    let source = offer.transferSource
    if source != nil and source == c.seat.primarySelection and c.hasSelectionFocus():
      source.sendSelectionData(req.mimeType, req.fd)
  else:
    discard packet.decode(decodeZwpPrimarySelectionOfferV1Destroy)
    offer.transferSource = nil
    c.retire(offer.id)

proc handleDataControlManager(
    c: Client, manager: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "create_data_source":
    let req = packet.decode(decodeExtDataControlManagerV1CreateDataSource)
    let resource = c.register(req.id, dataControlSource)
    resource.transferSource = DataSource(
      kind: controlDataSource,
      id: req.id,
      version: 1,
      clientId: c.id,
      transport: c.transport,
    )
  of "get_data_device":
    let req = packet.decode(decodeExtDataControlManagerV1GetDataDevice)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "data control device requires a wl_seat")
    let device = c.register(req.id, dataControlDevice)
    c.updateDataControl()
    let selection = c.dataControlSelection(primary = false)
    let primary = c.dataControlSelection(primary = true)
    c.sendControlSelection(device, selection, primary = false)
    c.sendControlSelection(device, primary, primary = true)
    c.advertisedControlSelection = selection
    c.advertisedControlPrimarySelection = primary
    c.dataControlDevices.add(device)
  else:
    discard packet.decode(decodeExtDataControlManagerV1Destroy)
    c.retire(manager.id)

proc handleDataControlSource(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let source = resource.transferSource
  if name == "offer":
    let req = packet.decode(decodeExtDataControlSourceV1Offer)
    if source.used:
      fail(resource.id, DataControlInvalidOffer, "cannot offer a MIME type after use")
    source.addMimeType(req.mimeType)
  else:
    discard packet.decode(decodeExtDataControlSourceV1Destroy)
    if c.seat.selection == source:
      c.seat.selection = nil
    if c.seat.primarySelection == source:
      c.seat.primarySelection = nil
    source.transport = nil
    c.retire(resource.id)

proc handleDataControlDevice(
    c: Client, device: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeExtDataControlDeviceV1Destroy)
    device.invalidateOffer()
    device.primarySelectionOffer.invalidateSelectionOffer()
    c.dataControlDevices.removeDevice(device.id)
    c.retire(device.id)
    return
  let primary = name == "set_primary_selection"
  let sourceId =
    if primary:
      packet.decode(decodeExtDataControlDeviceV1SetPrimarySelection).source
    else:
      packet.decode(decodeExtDataControlDeviceV1SetSelection).source
  let resource = c.nullable(sourceId, dataControlSource)
  let source: DataSource = if resource == nil: nil else: resource.transferSource
  if source != nil and source.used:
    fail(device.id, DataControlUsedSource, "data control source has already been used")
  if c.scene.sessionLocked:
    if source != nil:
      source.used = true
      source.cancelSelection()
  elif primary:
    c.seat.primarySelection.replaceSelection(source)
  else:
    c.seat.selection.replaceSelection(source)

proc handleDataControlOffer(
    c: Client, offer: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "receive":
    let req = packet.decode(decodeExtDataControlOfferV1Receive)
    let source = offer.transferSource
    if not c.scene.sessionLocked and source != nil and
        (source == c.seat.selection or source == c.seat.primarySelection):
      source.sendSelectionData(req.mimeType, req.fd)
  else:
    discard packet.decode(decodeExtDataControlOfferV1Destroy)
    offer.transferSource = nil
    c.retire(offer.id)

proc handleSeat(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "get_pointer":
    let id = packet.decode(decodeWlSeatGetPointer).id
    if (c.seat.supported and SeatPointer) == 0:
      fail(resource.id, 0, "seat has no pointer capability")
    let device = c.register(id, inputPointer, resource.version)
    device.listening = (c.seat.capabilities and SeatPointer) != 0
    c.pointers.add(device)
    let focus = c.seat.pointerFocus
    if c.owns(focus) and c.scene.visibleOnOutput(focus):
      c.sendDevice(
        device,
        InputEvent(kind: pointerEnter, x: c.seat.pointerX, y: c.seat.pointerY),
        focus,
        c.seat.pointerSerial,
      )
  of "get_keyboard":
    let id = packet.decode(decodeWlSeatGetKeyboard).id
    if (c.seat.supported and SeatKeyboard) == 0:
      fail(resource.id, 0, "seat has no keyboard capability")
    let device = c.register(id, inputKeyboard, resource.version)
    device.listening = (c.seat.capabilities and SeatKeyboard) != 0
    c.keyboards.add(device)
    let keymap = c.seat.keymap()
    if keymap.fd >= 0:
      c.sendDevice(device, keymap, nil, 0)
    if device.version >= 4:
      c.send encodeWlKeyboardRepeatInfo(id, 25, 600)
    let focus = c.seat.keyboardFocus
    if c.owns(focus) and c.scene.visibleOnOutput(focus):
      let serial = c.seat.keyboardSerial
      c.sendDevice(
        device, InputEvent(kind: keyboardEnter, keys: c.seat.keys), focus, serial
      )
      c.sendDevice(device, c.seat.modifiers, focus, serial)
  of "release":
    discard packet.decode(decodeWlSeatRelease)
    c.seats.removeDevice(resource.id)
    c.retire(resource.id)
  else:
    discard packet.decode(decodeWlSeatGetTouch)
    fail(resource.id, 0, "seat has no touch capability")

func activeCursor(c: Client): Resource =
  let cursor = c.scene.cursorSurface
  if cursor != nil and cursor.alive and cursor.clientId == c.id and c.scene.showsCursor():
    let core = c.objects.getOrDefault(cursor.surfaceId)
    if core != nil and core.layer != nil:
      return core
  nil

func frameVisible(c: Client, core: Resource, output: DisplayOutput): bool =
  c.scene.visibleOnOutput(core.layer, output) and
    (output == nil or core.layer.intersectsOutput(output))

func frameCursor(c: Client, output: DisplayOutput): Resource =
  if output == nil or c.scene.cursorOutput() == output:
    c.activeCursor()
  else:
    nil

func hasPendingFrames*(c: Client, output: DisplayOutput): bool =
  if not c.closing:
    for i in 0 ..< c.mappedSurfaces.len:
      let core = c.mappedSurfaces[i]
      if core.committedFrames.len != 0 and c.frameVisible(core, output):
        return true
    let cursor = c.frameCursor(output)
    if cursor != nil and cursor.committedFrames.len != 0:
      return true
  false

proc repaintFrames(c: Client, core: Resource, timeMs: uint32): bool {.lameRaises.} =
  if core == nil or core.committedFrames.len == 0:
    return false
  for i in 0 ..< core.committedFrames.len:
    let id = core.committedFrames[i]
    c.send encodeWlCallbackDone(id, timeMs)
    c.retire(id)
  core.committedFrames.setLen(0)
  true

proc repaint*(c: Client, timeMs: uint32, output: DisplayOutput): bool =
  if c.closing:
    return true
  try:
    var queued = c.repaintFrames(c.frameCursor(output), timeMs)
    for i in 0 ..< c.mappedSurfaces.len:
      let core = c.mappedSurfaces[i]
      if c.frameVisible(core, output) and c.repaintFrames(core, timeMs):
        queued = true
    if queued:
      c.transport.flush()
    result = true
  except LameError:
    result = false

proc submitPresentation*(c: Client, layer: Layer, outputId: OutputId) =
  for i in 0 ..< layer.presentationFeedback.len:
    c.submittedFeedback.mgetOrPut(outputId, @[]).add(layer.presentationFeedback[i])
  layer.presentationFeedback.setLen(0)

proc finishPresentation*(
    c: Client, outputId: OutputId, sample: Option[PresentationSample]
): bool =
  if c.closing or outputId notin c.submittedFeedback:
    return true
  try:
    let feedback = c.submittedFeedback.getOrDefault(outputId)
    c.submittedFeedback.del(outputId)
    for i in 0 ..< feedback.len:
      let id = feedback[i]
      if sample.isSome:
        for j in 0 ..< c.outputs.len:
          let output = c.outputs[j]
          if output.attachedOutput.id == outputId:
            c.send encodeWpPresentationFeedbackSyncOutput(id, output.id)
        let timing = sample.get()
        c.send encodeWpPresentationFeedbackPresented(
          id,
          uint32(timing.seconds shr 32),
          uint32(timing.seconds and uint64(high(uint32))),
          timing.nanoseconds,
          timing.refresh,
          uint32(timing.sequence shr 32),
          uint32(timing.sequence and uint64(high(uint32))),
          timing.flags,
        )
      else:
        c.send encodeWpPresentationFeedbackDiscarded(id)
      c.retire(id)
    c.transport.flush()
    result = true
  except LameError:
    result = false

proc handleSubcompositor(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeWlSubcompositorDestroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeWlSubcompositorGetSubsurface)
    let core = c.nullable(req.surface, surface)
    let parent = c.nullable(req.parent, surface)
    if core.xdgSurfaceId != 0 or core.role notin {noRole, subsurfaceRole} or
        core.subsurfaceId != 0:
      fail(resource.id, 0, "wl_surface already has a role object or a different role")
    var ancestor = parent
    while ancestor != nil:
      if ancestor == core:
        fail(resource.id, 1, "a subsurface cannot be its own ancestor")
      ancestor = c.objects.getOrDefault(ancestor.parentId)

    let role = c.register(req.id, subsurface)
    role.subsurfaceCore = core
    core.role = subsurfaceRole
    core.subsurfaceId = role.id
    core.parentId = parent.id
    core.synchronized = true
    if parent.pendingChildren.len == 0:
      parent.pendingChildren.add(0)
    parent.pendingChildren.add(core.id)

func stackIndex(stack: openArray[uint32], id: uint32): int =
  for i in 0 ..< stack.len:
    if stack[i] == id:
      return i
  -1

proc moveSubsurface(
    c: Client, core: Resource, objectId, siblingId: uint32, above: bool
) {.lameRaises.} =
  if core.parentId != 0:
    let sibling = c.nullable(siblingId, surface)
    let parent = c.objects.getOrDefault(core.parentId)
    if sibling == core or (sibling != parent and sibling.parentId != parent.id):
      fail(objectId, 0, "restacking requires the parent or another subsurface sibling")
    parent.pendingChildren.delete(stackIndex(parent.pendingChildren, core.id))
    let target = if sibling == parent: 0'u32 else: sibling.id
    let index = stackIndex(parent.pendingChildren, target) + int(above)
    when defined(nimony):
      assert index >= 0
      parent.pendingChildren.insert([core.id], index)
    else:
      parent.pendingChildren.insert(core.id, index)

proc forgetSubsurfaceParent(c: Client, core: Resource) {.lameRaises.} =
  c.hideSubsurfaces(core)
  c.hideSurface(core)
  c.releaseBuffer(core.cachedState.buffer)
  for i in 0 ..< core.cachedState.frames.len:
    c.retire(core.cachedState.frames[i])
  c.discardFeedback(core.cachedState.feedback)
  core.cachedState = SurfaceState()
  core.cachedCommit = false
  core.parentId = 0
  core.childX = 0
  core.childY = 0
  core.pendingChildX = 0
  core.pendingChildY = 0

proc handleSubsurface(
    c: Client,
    resource: Resource,
    name: string,
    packet: IncomingMessage,
    onCommit: CommitHandler,
) {.lameRaises.} =
  let core = resource.subsurfaceCore
  case name
  of "destroy":
    discard packet.decode(decodeWlSubsurfaceDestroy)
    let parent = c.objects.getOrDefault(core.parentId)
    if parent != nil:
      let activeIndex = stackIndex(parent.activeChildren, core.id)
      if activeIndex >= 0:
        parent.activeChildren.delete(activeIndex)
        if parent.activeChildren.len == 1:
          parent.activeChildren.setLen(0)
      parent.pendingChildren.delete(stackIndex(parent.pendingChildren, core.id))
      if parent.pendingChildren.len == 1:
        parent.pendingChildren.setLen(0)
    c.forgetSubsurfaceParent(core)
    core.subsurfaceId = 0
    c.retire(resource.id)
    if parent != nil:
      c.updateSurfaceTree(parent, false)
  of "set_position":
    let req = packet.decode(decodeWlSubsurfaceSetPosition)
    if core.parentId != 0:
      core.pendingChildX = req.x
      core.pendingChildY = req.y
  of "place_above":
    let req = packet.decode(decodeWlSubsurfacePlaceAbove)
    c.moveSubsurface(core, resource.id, req.sibling, true)
  of "place_below":
    let req = packet.decode(decodeWlSubsurfacePlaceBelow)
    c.moveSubsurface(core, resource.id, req.sibling, false)
  of "set_sync":
    discard packet.decode(decodeWlSubsurfaceSetSync)
    core.synchronized = true
  of "set_desync":
    discard packet.decode(decodeWlSubsurfaceSetDesync)
    if core.parentId != 0 and core.synchronized:
      core.synchronized = false
      if not c.isSynchronized(core):
        var changes = CommitBatch(observer: onCommit)
        let cached = c.applyCachedState(core, changes)
        c.applyChildCommits(core, true, cached, changes)
        c.updateSurfaceTree(core, false)
        c.notifyAttachments(changes)
  else:
    fail(resource.id, 1, "unsupported wl_subsurface request")

proc handleViewporter(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeWpViewporterDestroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeWpViewporterGetViewport)
    let core = c.nullable(req.surface, surface)
    if core.viewportId != 0:
      fail(resource.id, ViewportExists, "surface already has a viewport")
    let bound = c.register(req.id, viewport)
    bound.extensionCore = core
    core.viewportId = bound.id

proc handleViewport(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let core = resource.extensionCore
  if name == "destroy":
    discard packet.decode(decodeWpViewportDestroy)
    if core != nil:
      core.viewportId = 0
      core.pendingViewport = BufferViewport()
    c.retire(resource.id)
    return
  if core == nil:
    fail(resource.id, ViewportNoSurface, "viewport surface was destroyed")
  if name == "set_source":
    let req = packet.decode(decodeWpViewportSetSource)
    let x = int32(req.x)
    let y = int32(req.y)
    let width = int32(req.width)
    let height = int32(req.height)
    if x == -FixedUnit and y == -FixedUnit and width == -FixedUnit and
        height == -FixedUnit:
      core.pendingViewport.source = Rect()
    elif x < 0 or y < 0 or width <= 0 or height <= 0:
      fail(resource.id, ViewportBadValue, "invalid viewport source rectangle")
    else:
      core.pendingViewport.source = Rect(x: x, y: y, width: width, height: height)
  else:
    let req = packet.decode(decodeWpViewportSetDestination)
    if req.width == -1 and req.height == -1:
      core.pendingViewport.width = 0
      core.pendingViewport.height = 0
    elif req.width <= 0 or req.height <= 0:
      fail(resource.id, ViewportBadValue, "invalid viewport destination size")
    else:
      core.pendingViewport.width = req.width
      core.pendingViewport.height = req.height

proc handleFractionalScaleManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeWpFractionalScaleManagerV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeWpFractionalScaleManagerV1GetFractionalScale)
    let core = c.nullable(req.surface, surface)
    if core.fractionalScaleId != 0:
      fail(resource.id, FractionalScaleExists, "surface already has a fractional scale")
    let bound = c.register(req.id, fractionalScale)
    bound.extensionCore = core
    core.fractionalScaleId = bound.id
    c.send encodeWpFractionalScaleV1PreferredScale(bound.id, core.preferredScale)

proc handleAlphaModifier(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeWpAlphaModifierV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeWpAlphaModifierV1GetSurface)
    let core = c.nullable(req.surface, surface)
    if core.alphaModifierId != 0:
      fail(resource.id, AlphaModifierExists, "surface already has an alpha modifier")
    let modifier = c.register(req.id, alphaModifierSurface)
    modifier.extensionCore = core
    core.alphaModifierId = modifier.id

proc handleAlphaModifierSurface(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let core = resource.extensionCore
  if core == nil:
    fail(resource.id, AlphaModifierNoSurface, "alpha modifier surface was destroyed")
  if name == "destroy":
    discard packet.decode(decodeWpAlphaModifierSurfaceV1Destroy)
    core.pendingOpacity = high(uint32)
    core.alphaModifierId = 0
    c.retire(resource.id)
  else:
    core.pendingOpacity =
      packet.decode(decodeWpAlphaModifierSurfaceV1SetMultiplier).factor

proc constraintRegion(c: Client, id: uint32): InputRegion {.lameRaises.} =
  let bounds = c.nullable(id, region)
  if bounds == nil:
    return nil
  bounds.inputBoundsShared = true
  bounds.inputBounds

proc requestConstraint(
    c: Client,
    manager, id, surfaceId, pointerId, regionId, lifetime: uint32,
    locked: bool,
) {.lameRaises.} =
  let core = c.nullable(surfaceId, surface)
  discard c.nullable(pointerId, inputPointer)
  if lifetime notin 1'u32 .. 2'u32:
    fail(1, 1, "invalid pointer constraint lifetime")
  if core.pointerConstraint != nil and not core.pointerConstraint.defunct:
    fail(manager, 1, "surface already has a pointer constraint on this seat")
  let initial = ConstraintState(region: c.constraintRegion(regionId))
  let constraint = PointerConstraint(
    clientId: c.id,
    id: id,
    locked: locked,
    persistent: lifetime == 2,
    pending: initial,
    committed: initial,
  )
  let resource = c.register(id, if locked: lockedPointer else: confinedPointer)
  resource.constraint = constraint
  resource.constraintSurfaceId = core.id
  core.pointerConstraint = constraint

proc handlePointerConstraints(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeZwpPointerConstraintsV1Destroy)
    c.retire(resource.id)
  of "lock_pointer":
    let req = packet.decode(decodeZwpPointerConstraintsV1LockPointer)
    c.requestConstraint(
      resource.id,
      req.id,
      req.surface,
      req.pointer,
      req.region,
      req.lifetime,
      locked = true,
    )
  else:
    let req = packet.decode(decodeZwpPointerConstraintsV1ConfinePointer)
    c.requestConstraint(
      resource.id,
      req.id,
      req.surface,
      req.pointer,
      req.region,
      req.lifetime,
      locked = false,
    )

proc handlePointerConstraint(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let constraint = resource.constraint
  case name
  of "destroy":
    if constraint.locked:
      discard packet.decode(decodeZwpLockedPointerV1Destroy)
    else:
      discard packet.decode(decodeZwpConfinedPointerV1Destroy)
    if c.seat.constraint == constraint:
      c.seat.endConstraint(c.scene, useHint = true)
    constraint.defunct = true
    let core = c.objects.getOrDefault(resource.constraintSurfaceId)
    if core != nil and core.kind == surface and core.pointerConstraint == constraint:
      core.pointerConstraint = nil
    c.retire(resource.id)
  of "set_region":
    let regionId =
      if constraint.locked:
        packet.decode(decodeZwpLockedPointerV1SetRegion).region
      else:
        packet.decode(decodeZwpConfinedPointerV1SetRegion).region
    if not constraint.defunct:
      constraint.pending.region = c.constraintRegion(regionId)
  else:
    let req = packet.decode(decodeZwpLockedPointerV1SetCursorPositionHint)
    if not constraint.defunct:
      constraint.pending.hasHint = true
      constraint.pending.hint = (req.surfaceX, req.surfaceY)

proc handleTextInputManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeZwpTextInputManagerV3Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeZwpTextInputManagerV3GetTextInput)
    discard c.nullable(req.seat, inputSeat)
    let bound = c.register(req.id, Kind.textInput)
    let input = TextInputObject(clientId: c.id, id: bound.id)
    bound.textInputObject = input
    c.textInputs.add(input)
    if c.textInputFocus != nil:
      c.send encodeZwpTextInputV3Enter(input.id, c.textInputFocus.identity.surfaceId)

func validTextIndex(text: string, index: int32): bool =
  index >= 0 and index <= text.len and
    (index == text.len or (ord(text[int(index)]) and 0xc0) != 0x80)

proc handleInputMethodManager(
    c: Client, manager: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "get_input_method":
    let req = packet.decode(decodeZwpInputMethodManagerV2GetInputMethod)
    discard c.nullable(req.seat, inputSeat)
    let ime = c.register(req.inputMethod, inputMethod)
    if c.seat.inputMethodClient != 0:
      c.send encodeZwpInputMethodV2Unavailable(ime.id)
    else:
      c.seat.inputMethodClient = c.id
      c.activeInputMethod = ime
  else:
    discard packet.decode(decodeZwpInputMethodManagerV2Destroy)
    c.retire(manager.id)

proc retireInputPopup(c: Client, popup: Resource) {.lameRaises.} =
  let core = popup.candidateCore
  if core != nil:
    c.hideSubsurfaces(core)
    c.hideSurface(core)
    core.roleId = 0
  c.retire(popup.id)

proc handleInputMethod(
    c: Client, ime: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let owned = c.activeInputMethod == ime
  case name
  of "commit_string":
    let req = packet.decode(decodeZwpInputMethodV2CommitString)
    if owned and req.text.len <= 4000 and req.text.validateUtf8() == -1:
      ime.inputMethodPending.hasCommit = true
      ime.inputMethodPending.committed = some(req.text)
  of "set_preedit_string":
    let req = packet.decode(decodeZwpInputMethodV2SetPreeditString)
    if owned and req.text.len <= 4000 and req.text.validateUtf8() == -1 and (
      (req.cursorBegin == -1 and req.cursorEnd == -1) or (
        req.text.validTextIndex(req.cursorBegin) and
        req.text.validTextIndex(req.cursorEnd)
      )
    ):
      ime.inputMethodPending.hasPreedit = true
      ime.inputMethodPending.preedit = some(req.text)
      ime.inputMethodPending.cursorBegin = req.cursorBegin
      ime.inputMethodPending.cursorEnd = req.cursorEnd
  of "delete_surrounding_text":
    let req = packet.decode(decodeZwpInputMethodV2DeleteSurroundingText)
    if owned and uint64(req.beforeLength) + uint64(req.afterLength) <= 4000:
      ime.inputMethodPending.hasDelete = true
      ime.inputMethodPending.beforeLength = req.beforeLength
      ime.inputMethodPending.afterLength = req.afterLength
  of "commit":
    let req = packet.decode(decodeZwpInputMethodV2Commit)
    if owned:
      var batch = move(ime.inputMethodPending)
      ime.inputMethodPending = TextInputBatch()
      let input = c.seat.activeTextInput(c.scene)
      if input != nil and ime.inputMethodSerials.resolve(req.serial, batch) and
          batch.generation == input.update.generation:
        c.seat.inputMethodEvents.add(
          InputMethodEvent(kind: inputMethodEdit, batch: move(batch))
        )
  of "get_input_popup_surface":
    let req = packet.decode(decodeZwpInputMethodV2GetInputPopupSurface)
    let popup = c.register(req.id, inputMethodPopupSurface)
    popup.methodId = ime.id
    ime.popupIds.add(popup.id)
    if owned:
      let core = c.nullable(req.surface, surface)
      if core == nil or core.role != noRole or core.xdgSurfaceId != 0:
        fail(ime.id, 0, "input popup requires a wl_surface without a role")
      core.role = inputPopupRole
      core.roleId = popup.id
      popup.candidateCore = core
  of "grab_keyboard":
    let req = packet.decode(decodeZwpInputMethodV2GrabKeyboard)
    let grab = c.register(req.keyboard, inputMethodKeyboardGrab)
    let input = c.seat.activeTextInput(c.scene)
    let keymap = c.seat.keymap()
    if keymap.fd >= 0 and owned and input != nil and
        input.update.generation == ime.inputMethodGeneration and c.inputMethodGrab == nil:
      c.inputMethodGrab = grab
      c.seat.inputMethodGrabGeneration = input.update.generation
      inc c.seat.inputMethodGrabSerial
      c.send encodeZwpInputMethodKeyboardGrabV2RepeatInfo(grab.id, 25, 600)
      c.sendInputMethodKeyboard(keymap)
      c.sendInputMethodKeyboard(c.seat.modifiers)
  else:
    discard packet.decode(decodeZwpInputMethodV2Destroy)
    for i in 0 ..< ime.popupIds.len:
      c.retireInputPopup(c.lookup(ime.popupIds[i]))
    if owned:
      c.seat.inputMethodClient = 0
      c.endInputMethodGrab()
      c.seat.inputMethodEvents.setLen(0)
      c.activeInputMethod = nil
    c.retire(ime.id)

proc notifyVirtualKeyboard(
    c: Client, keyboard: Resource, event = InputEvent(), reset = false
) =
  let seat = c.seat
  let input = seat.activeTextInput(c.scene)
  if c.activeInputMethod == nil or seat.inputMethodGrabGeneration == 0 or input == nil or
      seat.inputMethodGrabGeneration != input.update.generation or
      keyboard.virtualKeymapRevision != seat.keymapRevision:
    return
  let current = c.inputMethodVirtualKeyboard
  if reset:
    if current != keyboard:
      return
    c.inputMethodVirtualKeyboard = nil
  else:
    if current != nil and current != keyboard and
        current.virtualKeymapRevision == seat.keymapRevision:
      return
    c.inputMethodVirtualKeyboard = keyboard
  seat.inputMethodEvents.add InputMethodEvent(
    kind: inputMethodKeyboard,
    grabSerial: seat.inputMethodGrabSerial,
    keymapRevision: seat.keymapRevision,
    reset: reset,
    keyEvent: event,
  )

proc handleVirtualKeyboard(
    c: Client, keyboard: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "keymap":
    let req = packet.decode(decodeZwpVirtualKeyboardV1Keymap)
    let revision =
      if c.seat.matchesKeymap(req.format, req.size, req.fd):
        c.seat.keymapRevision
      else:
        0'u64
    if keyboard.virtualKeymapProvided and keyboard.virtualKeymapRevision != revision:
      c.notifyVirtualKeyboard(keyboard, reset = true)
    keyboard.virtualKeymapProvided = true
    keyboard.virtualKeymapRevision = revision
  of "key":
    let req = packet.decode(decodeZwpVirtualKeyboardV1Key)
    if not keyboard.virtualKeymapProvided:
      fail(keyboard.id, 0, "virtual keyboard needs a keymap before key events")
    if req.key <= 0x2ff and req.state <= 1:
      c.notifyVirtualKeyboard(
        keyboard,
        InputEvent(kind: keyboardKey, time: req.time, code: req.key, state: req.state),
      )
  of "modifiers":
    let req = packet.decode(decodeZwpVirtualKeyboardV1Modifiers)
    if not keyboard.virtualKeymapProvided:
      fail(keyboard.id, 0, "virtual keyboard needs a keymap before modifiers")
    c.notifyVirtualKeyboard(
      keyboard,
      InputEvent(
        kind: keyboardModifiers,
        depressed: req.modsDepressed,
        latched: req.modsLatched,
        locked: req.modsLocked,
        group: req.group,
      ),
    )
  else:
    discard packet.decode(decodeZwpVirtualKeyboardV1Destroy)
    c.notifyVirtualKeyboard(keyboard, reset = true)
    c.retire(keyboard.id)

proc commitTextInput(c: Client, input: TextInputObject) =
  input.update.serial = nextTextInputSerial(input.update.serial)
  if c.textInputFocus != nil:
    case input.action
    of textInputEnable:
      if c.seat.textInputActive == nil or c.seat.textInputActive == input:
        inc c.seat.textInputGeneration
        c.seat.textInputActive = input
        input.update.generation = c.seat.textInputGeneration
        input.firstSerial = input.update.serial
    of textInputDisable:
      if c.seat.textInputActive == input:
        c.seat.textInputActive = nil
      input.update.generation = 0
    of textInputUnchanged:
      discard
    if c.seat.textInputActive == input:
      input.update.fields = input.pending
  input.pending.changeCause = 0
  input.action = textInputUnchanged

proc handleTextInput(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let input = resource.textInputObject
  let focused = c.textInputFocus != nil
  case name
  of "destroy":
    discard packet.decode(decodeZwpTextInputV3Destroy)
    if c.seat.textInputActive == input:
      c.seat.textInputActive = nil
    for i in 0 ..< c.textInputs.len:
      if c.textInputs[i] == input:
        c.textInputs.delete(i)
        break
    c.retire(resource.id)
  of "enable":
    discard packet.decode(decodeZwpTextInputV3Enable)
    if focused:
      input.action = textInputEnable
      input.pending = TextInputFields()
  of "disable":
    discard packet.decode(decodeZwpTextInputV3Disable)
    if focused:
      input.action = textInputDisable
      input.pending = TextInputFields()
  of "set_surrounding_text":
    let req = packet.decode(decodeZwpTextInputV3SetSurroundingText)
    if focused and req.text.len <= 4000 and req.text.validateUtf8() == -1 and
        req.text.validTextIndex(req.cursor) and req.text.validTextIndex(req.anchor):
      input.pending.surrounding =
        some(TextSurrounding(text: req.text, cursor: req.cursor, anchor: req.anchor))
  of "set_text_change_cause":
    let req = packet.decode(decodeZwpTextInputV3SetTextChangeCause)
    if focused and req.cause <= 1:
      input.pending.changeCause = req.cause
  of "set_content_type":
    let req = packet.decode(decodeZwpTextInputV3SetContentType)
    if focused and req.hint <= 1023 and req.purpose <= 13:
      input.pending.content = some(TextContent(hint: req.hint, purpose: req.purpose))
  of "set_cursor_rectangle":
    let req = packet.decode(decodeZwpTextInputV3SetCursorRectangle)
    if focused and req.width >= 0 and req.height >= 0:
      input.pending.rectangle =
        some(TextRectangle(x: req.x, y: req.y, width: req.width, height: req.height))
  else:
    discard packet.decode(decodeZwpTextInputV3Commit)
    c.commitTextInput(input)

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
    if resource.version >= 5 and (req.x != 0 or req.y != 0):
      fail(
        resource.id, WlInvalidOffset,
        "use wl_surface.offset with surface version 5 or later",
      )
    let attached = c.nullable(req.buffer, buffer)
    if attached != nil and resource.role == layerShellRole and resource.roleId != 0 and
        not resource.mapping.canAttach:
      fail(
        resource.roleId, LayerInvalidSurface,
        "ack configure before attaching a layer buffer",
      )
    if attached != nil and resource.xdgSurfaceId != 0:
      if resource.role == toplevelRole and resource.roleId != 0:
        let role = c.objects.getOrDefault(resource.roleId)
        if role.decorationId != 0:
          let decoration = c.objects.getOrDefault(role.decorationId)
          if not decoration.sentDecoration:
            fail(
              decoration.id, DecorationUnconfiguredBuffer,
              "configure the decoration before attaching a buffer",
            )
      if resource.roleId == 0:
        fail(resource.xdgSurfaceId, XdgNotConstructed, "xdg_surface has no role object")
      if not resource.mapping.canAttach:
        fail(
          resource.xdgSurfaceId, XdgUnconfiguredBuffer, "ack configure before attaching"
        )
    resource.pendingBuffer = attached
    if resource.version < 5:
      resource.x = req.x
      resource.y = req.y
    resource.attaching = true
  of "offset":
    let req = packet.decode(decodeWlSurfaceOffset)
    resource.x = req.x
    resource.y = req.y
  of "commit":
    discard packet.decode(decodeWlSurfaceCommit)
    c.commitSurface(resource, onCommit)
  of "damage":
    let req = packet.decode(decodeWlSurfaceDamage)
    resource.pendingDamage.surface.addDamage(
      Rect(x: req.x, y: req.y, width: req.width, height: req.height)
    )
  of "damage_buffer":
    let req = packet.decode(decodeWlSurfaceDamageBuffer)
    resource.pendingDamage.buffer.addDamage(
      Rect(x: req.x, y: req.y, width: req.width, height: req.height)
    )
  of "set_buffer_transform":
    let req = packet.decode(decodeWlSurfaceSetBufferTransform)
    if req.transform notin 0'i32 .. 7'i32:
      fail(resource.id, WlInvalidTransform, "unknown Wayland buffer transform")
    resource.pendingTransform = req.transform
  of "set_buffer_scale":
    let req = packet.decode(decodeWlSurfaceSetBufferScale)
    if req.scale <= 0:
      fail(resource.id, WlInvalidScale, "buffer scale must be positive")
    resource.pendingScale = req.scale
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
    if resource.xdgSurfaceId != 0 or resource.subsurfaceId != 0 or (
      resource.role in {layerShellRole, sessionLockRole, inputPopupRole} and
      resource.roleId != 0
    ):
      fail(resource.id, WlDefunctRole, "destroy role objects before wl_surface")
    let constraint = resource.pointerConstraint
    if constraint != nil:
      if c.seat.constraint == constraint:
        c.seat.endConstraint(c.scene)
        c.sendConstraintState(constraint, active = false)
      constraint.defunct = true
      resource.pointerConstraint = nil
    c.hideSubsurfaces(resource)
    c.hideSurface(resource, notify = false)
    for i in 0 ..< resource.pendingChildren.len:
      let childId = resource.pendingChildren[i]
      if childId != 0:
        c.forgetSubsurfaceParent(c.objects.getOrDefault(childId))
    if resource.identity != nil and c.scene.cursorSurface == resource.identity:
      c.scene.setCursorShape(1)
    c.scene.remove(resource.layer)
    c.retireFrameCallbacks(resource)
    if resource.viewportId != 0:
      c.objects.getOrDefault(resource.viewportId).extensionCore = nil
    if resource.fractionalScaleId != 0:
      c.objects.getOrDefault(resource.fractionalScaleId).extensionCore = nil
    c.discardFeedback(resource.pendingFeedback)
    c.discardFeedback(resource.cachedState.feedback)
    if resource.alphaModifierId != 0:
      c.objects.getOrDefault(resource.alphaModifierId).extensionCore = nil
    if c.textInputFocus != nil and c.textInputFocus.identity == resource.identity:
      c.updateTextInputFocus(nil)
    if resource.identity != nil:
      resource.identity.alive = false
    c.retire(resource.id)
  else:
    fail(resource.id, 1, "unsupported wl_surface request")

proc sendDmaBufFeedback(c: Client, id, version: uint32) {.lameRaises.} =
  discard c.register(id, dmaBufFeedback, version)
  let renderer = c.scene.renderer.dmaBuf
  var indices = newSeq[byte](renderer.formats.len * 2)
  for i in 0 ..< renderer.formats.len:
    let index = uint16(i)
    copyMem(addr indices[i * 2], addr index, sizeof(index))
  c.send encodeZwpLinuxDmabufFeedbackV1FormatTable(
    id, renderer.tableFd, renderer.tableSize
  )
  c.send encodeZwpLinuxDmabufFeedbackV1MainDevice(id, renderer.device)
  c.send encodeZwpLinuxDmabufFeedbackV1TrancheTargetDevice(id, renderer.device)
  c.send encodeZwpLinuxDmabufFeedbackV1TrancheFlags(id, 0)
  c.send encodeZwpLinuxDmabufFeedbackV1TrancheFormats(id, indices)
  c.send encodeZwpLinuxDmabufFeedbackV1TrancheDone(id)
  c.send encodeZwpLinuxDmabufFeedbackV1Done(id)

proc handleDmaBufGlobal(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeZwpLinuxDmabufV1Destroy)
    c.retire(resource.id)
  of "create_params":
    let req = packet.decode(decodeZwpLinuxDmabufV1CreateParams)
    let params = c.register(req.paramsId, dmaBufParams, resource.version)
    params.params = DmaBufParams()
  of "get_default_feedback":
    let req = packet.decode(decodeZwpLinuxDmabufV1GetDefaultFeedback)
    c.sendDmaBufFeedback(req.id, resource.version)
  else:
    let req = packet.decode(decodeZwpLinuxDmabufV1GetSurfaceFeedback)
    discard c.nullable(req.surface, surface)
    c.sendDmaBufFeedback(req.id, resource.version)

proc dmaBufImportFailed(
    c: Client, resource: Resource, bufferId: uint32
) {.lameRaises.} =
  if bufferId != 0:
    fail(resource.id, DmaBufInvalidBuffer, "could not import a DMA-BUF wl_buffer")
  c.send encodeZwpLinuxBufferParamsV1Failed(resource.id)

proc createDmaBuf(
    c: Client, resource: Resource, width, height: int32, fourcc, flags, bufferId: uint32
) {.lameRaises.} =
  let params = resource.params
  params.used = true
  defer:
    c.clearDmaBufPlanes(params)
  if width <= 0 or height <= 0 or width > MaxShmDimension or height > MaxShmDimension or
      int64(width) * height > MaxShmFrameBytes div sizeof(uint32):
    fail(resource.id, DmaBufInvalidDimensions, "invalid DMA-BUF dimensions")
  if (params.mask and 1) == 0:
    fail(resource.id, DmaBufIncomplete, "missing DMA-BUF base plane")

  let renderer = c.scene.renderer
  let modifier = params.modifiers[0]
  let count = renderer.dmaBuf.planeCount(fourcc, modifier)
  if count == 0:
    if resource.version >= 4:
      fail(resource.id, DmaBufInvalidFormat, "unadvertised DMA-BUF format or modifier")
    c.dmaBufImportFailed(resource, bufferId)
    return
  if not params.matchesPlanes(count):
    fail(resource.id, DmaBufIncomplete, "wrong number of DMA-BUF planes")
  for i in 0 ..< int(count):
    if params.modifiers[i] != modifier:
      if resource.version >= 5:
        fail(resource.id, DmaBufInvalidFormat, "DMA-BUF plane modifiers differ")
      c.dmaBufImportFailed(resource, bufferId)
      return
    if not params.planes[i].validBounds(width, height, modifier, i == 0):
      fail(resource.id, DmaBufOutOfBounds, "invalid DMA-BUF plane stride or offset")
  if (flags and not 1'u32) != 0:
    c.dmaBufImportFailed(resource, bufferId)
    return

  var bound: Resource = nil
  if bufferId != 0:
    bound = c.register(bufferId, buffer)
  let imported = renderer.importDmaBuf(
    width, height, fourcc, modifier, params.planes.toOpenArray(0, int(count) - 1), flags
  )
  if imported == nil:
    c.dmaBufImportFailed(resource, bufferId)
    return
  let serverAllocated = bound == nil
  if serverAllocated:
    bound = c.registerServerResource(buffer, 1)
  bound.dmaImage = imported
  bound.dmaInverted = (flags and 1) != 0
  if serverAllocated:
    c.send encodeZwpLinuxBufferParamsV1Created(resource.id, bound.id)

proc handleDmaBufParams(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let params = resource.params
  if name == "destroy":
    discard packet.decode(decodeZwpLinuxBufferParamsV1Destroy)
    c.clearDmaBufPlanes(params)
    c.retire(resource.id)
    return
  if params.used:
    fail(resource.id, DmaBufAlreadyUsed, "DMA-BUF parameters have already been used")
  case name
  of "add":
    let req = packet.decode(decodeZwpLinuxBufferParamsV1Add)
    if req.planeIdx >= uint32(params.planes.len):
      fail(resource.id, DmaBufPlaneIndex, "DMA-BUF plane index is out of bounds")
    let mask = 1'u32 shl req.planeIdx
    if (params.mask and mask) != 0:
      fail(resource.id, DmaBufPlaneSet, "DMA-BUF plane was already set")
    if c.pendingDmaBufPlanes >= maxClientDmaBufPlanes or
        c.scene.pendingDmaBufPlanes >= maxDisplayDmaBufPlanes:
      fail(1, 2, "DMA-BUF pending plane limit reached")
    let index = int(req.planeIdx)
    params.planes[index] =
      DmaBufPlane(fd: packet.takeFd(0), offset: req.offset, stride: req.stride)
    params.modifiers[index] = (uint64(req.modifierHi) shl 32) or uint64(req.modifierLo)
    params.mask = params.mask or mask
    inc c.pendingDmaBufPlanes
    inc c.scene.pendingDmaBufPlanes
  of "create":
    let req = packet.decode(decodeZwpLinuxBufferParamsV1Create)
    c.createDmaBuf(resource, req.width, req.height, req.format, req.flags, 0)
  else:
    let req = packet.decode(decodeZwpLinuxBufferParamsV1CreateImmed)
    c.createDmaBuf(resource, req.width, req.height, req.format, req.flags, req.bufferId)

proc activationAuthorized(c: Client, token: Resource): bool =
  let seat = c.seat
  let keyboard =
    if c.owns(seat.keyboardFocus):
      seat.keyboardFocus.rootLayer()
    else:
      nil
  let pointer =
    if c.owns(seat.pointerFocus):
      seat.pointerFocus.rootLayer()
    else:
      nil
  if token.activationOrigin != nil:
    let origin = token.activationOrigin.layer.rootLayer()
    if origin == nil or (origin != pointer and origin != keyboard):
      return false
  elif keyboard == nil and pointer == nil:
    return false
  if token.activationSerial == 0:
    return false
  let now = getMonoTime()
  for i in 0 ..< c.activationTriggers.len:
    let trigger = c.activationTriggers[i]
    if trigger.serial == token.activationSerial and now < trigger.deadline:
      return true
  false

proc handleActivation(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeXdgActivationV1Destroy)
    c.retire(resource.id)
  of "get_activation_token":
    let req = packet.decode(decodeXdgActivationV1GetActivationToken)
    discard c.register(req.id, activationToken)
  else:
    let req = packet.decode(decodeXdgActivationV1Activate)
    let core = c.nullable(req.surface, surface)
    if core.role in {noRole, toplevelRole} and
        c.seat.activationTokens.redeemToken(req.token):
      c.activateWindow(core)

proc handleActivationToken(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeXdgActivationTokenV1Destroy)
    c.retire(resource.id)
    return
  if resource.activationCommitted:
    fail(resource.id, 0, "activation token object has already been committed")
  case name
  of "set_serial":
    let req = packet.decode(decodeXdgActivationTokenV1SetSerial)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "activation serial requires a wl_seat")
    resource.activationSerial = req.serial
  of "set_surface":
    let req = packet.decode(decodeXdgActivationTokenV1SetSurface)
    resource.activationOrigin = c.nullable(req.surface, surface)
  of "set_app_id":
    discard packet.decode(decodeXdgActivationTokenV1SetAppId)
  else:
    discard packet.decode(decodeXdgActivationTokenV1Commit)
    let authorized = c.activationAuthorized(resource)
    let token = c.seat.activationTokens.issueToken(authorized)
    resource.activationCommitted = true
    resource.activationOrigin = nil
    c.send encodeXdgActivationTokenV1Done(resource.id, token)

func channel8(value: uint32): uint32 =
  uint32((uint64(value) * 255 + uint64(high(uint32)) div 2) div uint64(high(uint32)))

proc handleSinglePixel(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeWpSinglePixelBufferManagerV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeWpSinglePixelBufferManagerV1CreateU32RgbaBuffer)
    let pixel =
      channel8(req.a) shl 24 or channel8(req.r) shl 16 or channel8(req.g) shl 8 or
      channel8(req.b)
    c.register(req.id, buffer).singlePixel = some(pixel)

proc syncShortcutInhibitors*(c: Client, target: Layer) =
  if c.closing:
    return
  try:
    for i in 0 ..< c.shortcutInhibitors.len:
      let inhibitor = c.shortcutInhibitors[i]
      let layer = inhibitor.inhibitedSurface.layer
      let active = layer != nil and layer == target and layer.visible()
      if active and not inhibitor.shortcutsActive:
        c.send encodeZwpKeyboardShortcutsInhibitorV1Active(inhibitor.id)
      inhibitor.shortcutsActive = active
      if layer != nil:
        layer.shortcutsInhibited = active
  except LameError:
    c.dropClient()

proc handleShortcutManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeZwpKeyboardShortcutsInhibitManagerV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeZwpKeyboardShortcutsInhibitManagerV1InhibitShortcuts)
    if c.lookup(req.seat).kind != inputSeat:
      fail(1, 1, "shortcut inhibitor requires a wl_seat")
    let core = c.nullable(req.surface, surface)
    for i in 0 ..< c.shortcutInhibitors.len:
      if c.shortcutInhibitors[i].inhibitedSurface == core:
        fail(resource.id, 0, "shortcuts are already inhibited on this surface")
    let inhibitor = c.register(req.id, shortcutInhibitor)
    inhibitor.inhibitedSurface = core
    c.shortcutInhibitors.add(inhibitor)

func canSetCursor(c: Client, pointer: Resource, serial: uint32): bool =
  pointer.listening and serial != 0 and serial == c.seat.pointerSerial and
    c.owns(c.seat.pointerFocus) and c.scene.visibleOnOutput(c.seat.pointerFocus)

proc handleCursorShapeManager(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "destroy":
    discard packet.decode(decodeWpCursorShapeManagerV1Destroy)
    c.retire(resource.id)
  of "get_pointer":
    let req = packet.decode(decodeWpCursorShapeManagerV1GetPointer)
    let pointer = c.nullable(req.pointer, inputPointer)
    let device = c.register(req.cursorShapeDevice, cursorShapeDevice, resource.version)
    device.cursorPointer = pointer
  else:
    discard packet.decode(decodeWpCursorShapeManagerV1GetTabletToolV2)
    fail(1, 1, "the seat has no tablet tool device")

proc handleCursorShapeDevice(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeWpCursorShapeDeviceV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeWpCursorShapeDeviceV1SetShape)
    let pointer = resource.cursorPointer
    if not pointer.listening or c.objects.getOrDefault(pointer.id) != pointer:
      return
    let lastShape =
      if resource.version >= 2:
        uint32(CursorShapeCount)
      else:
        34'u32
    if req.shape < 1 or req.shape > lastShape:
      fail(resource.id, 1, "unknown cursor shape")
    if c.canSetCursor(pointer, req.serial):
      c.scene.setCursorShape(req.shape)

proc idlePollTimeout*(c: Client, now: MonoTime, timeoutMs: int32): int32 =
  result = timeoutMs
  if c.closing or (c.scene.sessionLocked and c.id != c.scene.lockClient):
    return
  for i in 0 ..< c.idleNotifications.len:
    let timer = c.idleNotifications[i]
    if not timer.idled and not timer.idleInhibited:
      let nanoseconds = (timer.idleDeadline - now).inNanoseconds
      let wait = int32(
        min(int64(high(int32)), (max(0'i64, nanoseconds) + 999_999) div 1_000_000)
      )
      if result < 0 or wait < result:
        result = wait

proc updateIdleNotifications*(c: Client, now: MonoTime, input, inhibited: bool) =
  if c.closing or (c.scene.sessionLocked and c.id != c.scene.lockClient):
    return
  try:
    for i in 0 ..< c.idleNotifications.len:
      let timer = c.idleNotifications[i]
      let ignoreIdle = inhibited and not timer.inputIdleOnly
      if input or timer.idleInhibited != ignoreIdle:
        if timer.idled:
          c.send encodeExtIdleNotificationV1Resumed(timer.id)
          timer.idled = false
        timer.idleDeadline = now + initDuration(milliseconds = int64(timer.idleTimeout))
        timer.idleInhibited = ignoreIdle
      elif not timer.idled and not ignoreIdle and now >= timer.idleDeadline:
        c.send encodeExtIdleNotificationV1Idled(timer.id)
        timer.idled = true
  except LameError:
    c.closing = true

proc createIdleNotification(
    c: Client, manager: Resource, id, timeout, seat: uint32, inputOnly: bool
) {.lameRaises.} =
  if c.lookup(seat).kind != inputSeat:
    fail(1, 1, "idle notification requires a wl_seat")
  let timer = c.register(id, idleNotification, manager.version)
  timer.idleTimeout = timeout
  timer.idleDeadline = getMonoTime() + initDuration(milliseconds = int64(timeout))
  timer.inputIdleOnly = inputOnly
  c.idleNotifications.add(timer)

func captureActive(c: Client, session: Resource): bool =
  let output = session.captureOutput
  not session.captureStopped and output != nil and output.active and
    output.captureAvailable and not c.scene.sessionLocked and
    session.captureEpoch == output.captureEpoch

proc failCapture(c: Client, frame: Resource, reason: uint32) {.lameRaises.} =
  frame.captureSequence = 0
  frame.captureBuffer = nil
  c.send encodeExtImageCopyCaptureFrameV1Failed(frame.id, reason)

proc outputCaptureChanged*(c: Client) =
  if c.closing or outputCaptureCapability notin c.capabilities or
      c.captureSyncEpoch == c.scene.outputCaptureEpoch:
    return
  c.captureSyncEpoch = c.scene.outputCaptureEpoch
  let objects = c.objects
  try:
    for _, resource in objects:
      if resource.kind == imageCopyCaptureFrame and resource.captureSequence != 0 and
          not c.captureActive(resource.captureSession):
        c.failCapture(resource, CaptureFailedStopped)
    for _, resource in objects:
      if resource.kind == imageCopyCaptureSession and not resource.captureStopped and
          not c.captureActive(resource):
        resource.captureStopped = true
        c.send encodeExtImageCopyCaptureSessionV1Stopped(resource.id)
  except LameError:
    c.dropClient()

func pendingOutputCapture*(c: Client, output: DisplayOutput): set[bool] =
  if c.closing or outputCaptureCapability notin c.capabilities:
    return {}
  result = {}
  let objects = c.objects
  for _, resource in objects:
    if resource.kind == imageCopyCaptureFrame and resource.captureSequence != 0 and
        resource.captureSession.captureOutput == output and
        c.captureActive(resource.captureSession):
      result.incl(resource.captureSession.captureWithCursor)

proc completeCapture(
    c: Client, frame: Resource, sample: PresentationSample, pixels: ShmFrame
) {.lameRaises.} =
  try:
    frame.captureBuffer.storage.writeFrame(pixels)
  except LameError:
    c.failCapture(frame, CaptureFailedUnknown)
    return
  frame.captureSequence = 0
  frame.captureBuffer = nil
  c.send encodeExtImageCopyCaptureFrameV1Transform(frame.id, 0)
  c.send encodeExtImageCopyCaptureFrameV1Damage(
    frame.id, 0, 0, int32(pixels.width), int32(pixels.height)
  )
  c.send encodeExtImageCopyCaptureFrameV1PresentationTime(
    frame.id,
    uint32(sample.seconds shr 32),
    uint32(sample.seconds and 0xffff_ffff'u64),
    sample.nanoseconds,
  )
  c.send encodeExtImageCopyCaptureFrameV1Ready(frame.id)

proc completeOutputCapture*(
    c: Client,
    output: DisplayOutput,
    sequence: uint64,
    sample: PresentationSample,
    withoutCursor, withCursor: ShmFrame,
) =
  if c.closing or outputCaptureCapability notin c.capabilities:
    return
  let objects = c.objects
  try:
    for _, resource in objects:
      if resource.kind == imageCopyCaptureFrame and resource.captureSequence != 0 and
          resource.captureSequence <= sequence and
          resource.captureSession.captureOutput == output and
          c.captureActive(resource.captureSession):
        if resource.captureSession.captureWithCursor:
          c.completeCapture(resource, sample, withCursor)
        else:
          c.completeCapture(resource, sample, withoutCursor)
  except LameError:
    c.dropClient()

proc handleOutputCaptureSourceManager(
    c: Client, manager: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "create_source":
    let req = packet.decode(decodeExtOutputImageCaptureSourceManagerV1CreateSource)
    let binding = c.nullable(req.output, output)
    if binding == nil:
      fail(manager.id, 0, "missing capture output")
    let source = c.register(req.source, imageCaptureSource)
    source.sourceOutput = binding.attachedOutput
  else:
    discard packet.decode(decodeExtOutputImageCaptureSourceManagerV1Destroy)
    c.retire(manager.id)

proc handleImageCopyCaptureManager(
    c: Client, manager: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  case name
  of "create_session":
    let req = packet.decode(decodeExtImageCopyCaptureManagerV1CreateSession)
    let source = c.nullable(req.source, imageCaptureSource)
    if source == nil:
      fail(manager.id, 0, "missing capture source")
    if req.options > 1:
      fail(manager.id, CaptureInvalidOption, "unknown image copy capture options")
    let session = c.register(req.session, imageCopyCaptureSession)
    session.captureOutput = source.sourceOutput
    session.captureEpoch = source.sourceOutput.captureEpoch
    session.captureWithCursor = req.options == 1
    if c.captureActive(session):
      c.send encodeExtImageCopyCaptureSessionV1BufferSize(
        session.id,
        uint32(session.captureOutput.geometry.modeWidth),
        uint32(session.captureOutput.geometry.modeHeight),
      )
      c.send encodeExtImageCopyCaptureSessionV1ShmFormat(session.id, ShmXrgb8888)
      c.send encodeExtImageCopyCaptureSessionV1ShmFormat(session.id, ShmArgb8888)
      c.send encodeExtImageCopyCaptureSessionV1Done(session.id)
    else:
      session.captureStopped = true
      c.send encodeExtImageCopyCaptureSessionV1Stopped(session.id)
  of "create_pointer_cursor_session":
    let req =
      packet.decode(decodeExtImageCopyCaptureManagerV1CreatePointerCursorSession)
    discard c.nullable(req.source, imageCaptureSource)
    discard c.nullable(req.pointer, inputPointer)
    discard c.register(req.session, imageCopyCaptureCursorSession)
  else:
    discard packet.decode(decodeExtImageCopyCaptureManagerV1Destroy)
    c.retire(manager.id)

proc handleImageCopyCaptureCursorSession(
    c: Client, cursor: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "get_capture_session":
    let req = packet.decode(decodeExtImageCopyCaptureCursorSessionV1GetCaptureSession)
    if cursor.cursorCaptureRequested:
      fail(cursor.id, CaptureDuplicateSession, "cursor capture session already created")
    cursor.cursorCaptureRequested = true
    let session = c.register(req.session, imageCopyCaptureSession)
    # This output only supports embedding the cursor in its captured image.
    session.captureStopped = true
    c.send encodeExtImageCopyCaptureSessionV1Stopped(session.id)
  else:
    discard packet.decode(decodeExtImageCopyCaptureCursorSessionV1Destroy)
    c.retire(cursor.id)

proc handleImageCopyCaptureSession(
    c: Client, session: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "create_frame":
    let req = packet.decode(decodeExtImageCopyCaptureSessionV1CreateFrame)
    if session.captureFrameId != 0:
      fail(session.id, CaptureDuplicateFrame, "a capture frame is already live")
    let frame = c.register(req.frame, imageCopyCaptureFrame)
    session.captureFrameId = frame.id
    frame.captureSession = session
  else:
    discard packet.decode(decodeExtImageCopyCaptureSessionV1Destroy)
    c.retire(session.id)

proc handleImageCopyCaptureFrame(
    c: Client, frame: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name != "destroy" and frame.captureRequested:
    fail(frame.id, CaptureAlreadyCaptured, "frame capture already requested")
  case name
  of "destroy":
    discard packet.decode(decodeExtImageCopyCaptureFrameV1Destroy)
    frame.captureSession.captureFrameId = 0
    c.retire(frame.id)
  of "attach_buffer":
    let req = packet.decode(decodeExtImageCopyCaptureFrameV1AttachBuffer)
    frame.captureBuffer = c.nullable(req.buffer, buffer)
  of "damage_buffer":
    let req = packet.decode(decodeExtImageCopyCaptureFrameV1DamageBuffer)
    if req.x < 0 or req.y < 0 or req.width <= 0 or req.height <= 0:
      fail(frame.id, CaptureInvalidBufferDamage, "invalid capture buffer damage")
  else:
    discard packet.decode(decodeExtImageCopyCaptureFrameV1Capture)
    if frame.captureBuffer == nil:
      fail(frame.id, CaptureNoBuffer, "frame capture needs a buffer")
    frame.captureRequested = true
    if not c.captureActive(frame.captureSession):
      c.failCapture(frame, CaptureFailedStopped)
    elif frame.captureBuffer.storage == nil or
        frame.captureBuffer.storage.bufferDimensions() != (
          int(frame.captureSession.captureOutput.geometry.modeWidth),
          int(frame.captureSession.captureOutput.geometry.modeHeight),
        ):
      c.failCapture(frame, CaptureFailedConstraints)
    else:
      inc c.scene.outputCaptureSequence
      frame.captureSequence = c.scene.outputCaptureSequence

proc handleSessionLockManager(
    c: Client, manager: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeExtSessionLockManagerV1Destroy)
    c.retire(manager.id)
  else:
    let req = packet.decode(decodeExtSessionLockManagerV1Lock)
    let lock = c.register(req.id, sessionLock)
    if c.scene.lockClient != 0:
      c.send encodeExtSessionLockV1Finished(lock.id)
    else:
      c.activeLock = lock
      lock.lockCanCancel = not c.scene.sessionLocked
      c.scene.sessionLocked = true
      if c.seat != nil:
        c.seat.textInputActive = nil
        c.seat.inputMethodEvents.setLen(0)
      c.scene.lockClient = c.id
      c.scene.invalidateLockFrame()
      c.scene.sessionLockChanged()

proc confirmSessionLock*(c: Client): bool =
  if c.closing or c.activeLock == nil:
    return false
  try:
    c.send encodeExtSessionLockV1Locked(c.activeLock.id)
    c.scene.lockConfirmed = true
    c.scene.sessionLockChanged()
    true
  except LameError:
    c.dropClient()
    false

proc handleSessionLock(
    c: Client, lock: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "get_lock_surface":
    let req = packet.decode(decodeExtSessionLockV1GetLockSurface)
    let core = c.nullable(req.surface, surface)
    let boundOutput = c.nullable(req.output, output)
    if core == nil or boundOutput == nil:
      fail(1, 1, "lock surface requires a wl_surface and wl_output")
    let target = boundOutput.attachedOutput
    if core.role != noRole or core.xdgSurfaceId != 0:
      fail(lock.id, LockRoleError, "wl_surface already has a role")
    if core.pendingBuffer != nil or core.hasBuffer:
      fail(lock.id, LockAlreadyConstructed, "wl_surface already has a buffer")
    for i in 0 ..< lock.lockSurfaceIds.len:
      if c.lookup(lock.lockSurfaceIds[i]).lockOutput.id == target.id:
        fail(lock.id, LockDuplicateOutput, "output already has a lock surface")
    let role = c.register(req.id, sessionLockSurface)
    lock.lockSurfaceIds.add(role.id)
    role.lockCore = core
    role.lockOwner = lock
    role.lockOutput = target
    core.role = sessionLockRole
    core.roleId = role.id
    c.syncSurfaceScale(core)
    c.sendLockConfigure(role)
  else:
    let active = lock == c.activeLock
    let confirmed = active and c.scene.lockConfirmed
    if name == "unlock_and_destroy":
      discard packet.decode(decodeExtSessionLockV1UnlockAndDestroy)
      if not confirmed:
        fail(lock.id, LockInvalidUnlock, "lock has not been acknowledged")
    else:
      discard packet.decode(decodeExtSessionLockV1Destroy)
      if confirmed:
        fail(
          lock.id, LockInvalidDestroy,
          "use unlock_and_destroy for an active session lock",
        )
    if active:
      for i in 0 ..< lock.lockSurfaceIds.len:
        let core = c.lookup(lock.lockSurfaceIds[i]).lockCore
        c.hideSubsurfaces(core)
        c.hideSurface(core)
      c.activeLock = nil
      c.scene.lockClient = 0
      c.scene.lockConfirmed = false
      c.scene.sessionLocked = not (confirmed or lock.lockCanCancel)
      c.scene.sessionLockChanged()
    c.retire(lock.id)

proc handleSessionLockSurface(
    c: Client, role: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  let core = role.lockCore
  if name == "ack_configure":
    let serial = packet.decode(decodeExtSessionLockSurfaceV1AckConfigure).serial
    let configured = core.mapping.upcomingConfigure(serial)
    if not core.mapping.acknowledge(serial):
      fail(role.id, LockInvalidSerial, "unknown or already acknowledged lock configure")
    role.lockWidth = configured.width
    role.lockHeight = configured.height
  else:
    discard packet.decode(decodeExtSessionLockSurfaceV1Destroy)
    let index = role.lockOwner.lockSurfaceIds.find(role.id)
    assert index >= 0
    role.lockOwner.lockSurfaceIds.delete(index)
    core.roleId = 0
    c.unmap(core)
    c.retire(role.id)

proc handleLayerShell(
    c: Client, resource: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if name == "destroy":
    discard packet.decode(decodeZwlrLayerShellV1Destroy)
    c.retire(resource.id)
  else:
    let req = packet.decode(decodeZwlrLayerShellV1GetLayerSurface)
    let core = c.nullable(req.surface, surface)
    let requested = c.nullable(req.output, output)
    let target =
      if requested == nil:
        c.scene.primaryOutput()
      else:
        requested.attachedOutput
    if req.layer > 3:
      fail(resource.id, LayerInvalidBand, "unknown layer shell band")
    if core.xdgSurfaceId != 0 or core.roleId != 0 or
        core.role notin {noRole, layerShellRole}:
      fail(resource.id, LayerRoleError, "wl_surface already has a role")
    if core.hasBuffer or core.pendingBuffer != nil:
      fail(resource.id, LayerAlreadyConstructed, "wl_surface already has a buffer")
    let band = toBand(req.layer)
    let role = c.register(req.id, layerSurface, resource.version)
    role.desktopCore = core
    role.initialBand = band
    role.pendingLayerState = LayerShellState(band: band)
    role.desktop = DesktopSurface(state: role.pendingLayerState, output: target)
    core.role = layerShellRole
    core.roleId = role.id
    c.desktopRoles.add(role)
    if requested != nil and (target == nil or not target.active):
      c.closeLayerSurface(role)
    else:
      c.scene.addDesktopSurface(role.desktop)
      c.syncSurfaceScale(core)

proc handleLayerSurface(
    c: Client, role: Resource, name: string, packet: IncomingMessage
) {.lameRaises.} =
  if role.desktopClosed and name != "destroy":
    return
  let core = role.desktopCore
  case name
  of "set_size":
    let req = packet.decode(decodeZwlrLayerSurfaceV1SetSize)
    role.pendingLayerState.width = req.width
    role.pendingLayerState.height = req.height
  of "set_anchor":
    let req = packet.decode(decodeZwlrLayerSurfaceV1SetAnchor)
    if (req.anchor and not AnchorMask) != 0:
      fail(role.id, LayerInvalidAnchor, "invalid layer surface anchors")
    role.pendingLayerState.anchor = req.anchor
  of "set_exclusive_zone":
    let req = packet.decode(decodeZwlrLayerSurfaceV1SetExclusiveZone)
    role.pendingLayerState.exclusiveZone = req.zone
  of "set_margin":
    let req = packet.decode(decodeZwlrLayerSurfaceV1SetMargin)
    role.pendingLayerState.margins =
      LayerMargins(top: req.top, right: req.right, bottom: req.bottom, left: req.left)
  of "set_keyboard_interactivity":
    let req = packet.decode(decodeZwlrLayerSurfaceV1SetKeyboardInteractivity)
    let latest = if role.version >= 4: 2'u32 else: 1'u32
    if req.keyboardInteractivity > latest:
      fail(role.id, LayerInvalidKeyboard, "unknown layer shell keyboard mode")
    role.pendingLayerState.keyboard = LayerKeyboard(req.keyboardInteractivity)
  of "get_popup":
    let req = packet.decode(decodeZwlrLayerSurfaceV1GetPopup)
    let popup = c.nullable(req.popup, xdgPopup)
    let popupCore = popup.shellSurface.coreSurface
    if popup.popupParent != nil or not popupCore.mapping.needsConfigure or
        popup.dismissed:
      fail(
        popup.shellSurface.wmBase.id, XdgInvalidPopupParent,
        "popup already has a parent",
      )
    popup.popupParent = core
    popup.popupRoot = core
    for i in 0 ..< c.popupStack.len:
      let nested = c.popupStack[i]
      if nested.popupRoot == nil and c.descendsFrom(nested, popupCore):
        nested.popupRoot = core
  of "ack_configure":
    let req = packet.decode(decodeZwlrLayerSurfaceV1AckConfigure)
    if not core.mapping.acknowledge(req.serial):
      fail(role.id, LayerInvalidSurface, "unknown or consumed layer configure serial")
  of "set_layer":
    let req = packet.decode(decodeZwlrLayerSurfaceV1SetLayer)
    if req.layer > 3:
      fail(role.id, LayerInvalidSurface, "unknown layer shell band")
    role.pendingLayerState.band = toBand(req.layer)
  of "set_exclusive_edge":
    let req = packet.decode(decodeZwlrLayerSurfaceV1SetExclusiveEdge)
    if req.edge notin [0'u32, AnchorTop, AnchorBottom, AnchorLeft, AnchorRight]:
      fail(role.id, LayerInvalidEdge, "exclusive edge must select one anchor")
    role.pendingLayerState.exclusiveEdge = req.edge
  else:
    discard packet.decode(decodeZwlrLayerSurfaceV1Destroy)
    c.dismissChildren(core)
    c.unmap(core)
    c.scene.removeDesktopSurface(role.desktop)
    role.desktop.layer = nil
    core.mapping = XdgMapping()
    core.hasBuffer = false
    core.attaching = false
    core.pendingBuffer = nil
    core.roleId = 0
    c.retireFrameCallbacks(core)
    c.desktopRoles.removeDevice(role.id)
    c.retire(role.id)

include ./river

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
      c.syncMappedSurfaceOutputs()
      c.send encodeWlCallbackDone(id, 0)
      c.retire(id)
    else:
      let id = packet.decode(decodeWlDisplayGetRegistry).registry
      discard c.register(id, registry)
      c.registries.add(id)
      for index in 0 ..< globals.len:
        if globals[index] == output:
          for i in 0 ..< c.scene.outputs.len:
            c.announceOutput(id, c.scene.outputs[i].id)
        elif c.advertises(globals[index]):
          c.announceGlobal(id, index)
  of registry:
    c.bindGlobal(packet, resource)
  of presentationManager:
    if name == "destroy":
      discard packet.decode(decodeWpPresentationDestroy)
      c.retire(resource.id)
    else:
      let req = packet.decode(decodeWpPresentationFeedback)
      let core = c.nullable(req.surface, surface)
      let callback = c.register(req.callback, presentationFeedback, resource.version)
      core.pendingFeedback.add(callback.id)
  of compositor:
    if name == "create_surface":
      let id = packet.decode(decodeWlCompositorCreateSurface).id
      let core = c.register(id, surface, resource.version)
      core.pendingScale = 1
      core.pendingOpacity = high(uint32)
      core.preferredScale = c.scene.output.scale
      if core.version >= 6:
        c.send encodeWlSurfacePreferredBufferScale(
          id, integerScale(core.preferredScale)
        )
        c.send encodeWlSurfacePreferredBufferTransform(id, 0)
      if c.seat != nil or c.scene.presentationEnabled:
        core.identity = SurfaceIdentity(clientId: c.id, surfaceId: id, alive: true)
    else:
      let bounds = c.register(packet.decode(decodeWlCompositorCreateRegion).id, region)
      if c.seat != nil:
        bounds.inputBounds = InputRegion()
  of surface:
    c.handleSurface(resource, name, packet, onCommit)
  of viewporter:
    c.handleViewporter(resource, name, packet)
  of viewport:
    c.handleViewport(resource, name, packet)
  of fractionalScaleManager:
    c.handleFractionalScaleManager(resource, name, packet)
  of fractionalScale:
    discard packet.decode(decodeWpFractionalScaleV1Destroy)
    let core = resource.extensionCore
    if core != nil:
      core.fractionalScaleId = 0
    c.retire(resource.id)
  of alphaModifier:
    c.handleAlphaModifier(resource, name, packet)
  of alphaModifierSurface:
    c.handleAlphaModifierSurface(resource, name, packet)
  of subcompositor:
    c.handleSubcompositor(resource, name, packet)
  of subsurface:
    c.handleSubsurface(resource, name, packet, onCommit)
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
  of dmaBufGlobal:
    c.handleDmaBufGlobal(resource, name, packet)
  of dmaBufParams:
    c.handleDmaBufParams(resource, name, packet)
  of dmaBufFeedback:
    discard packet.decode(decodeZwpLinuxDmabufFeedbackV1Destroy)
    c.retire(resource.id)
  of shmGlobal:
    if name == "release":
      discard packet.decode(decodeWlShmRelease)
      c.retire(resource.id)
    else:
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
  of xdgExporter:
    c.handleXdgExporter(resource, name, packet)
  of xdgExported:
    discard packet.decode(decodeZxdgExportedV2Destroy)
    c.revokeExport(resource)
    c.retire(resource.id)
  of xdgImporter:
    c.handleXdgImporter(resource, name, packet)
  of xdgImported:
    c.handleXdgImported(resource, name, packet)
  of sessionLockManager:
    c.handleSessionLockManager(resource, name, packet)
  of sessionLock:
    c.handleSessionLock(resource, name, packet)
  of sessionLockSurface:
    c.handleSessionLockSurface(resource, name, packet)
  of outputCaptureSourceManager:
    c.handleOutputCaptureSourceManager(resource, name, packet)
  of imageCaptureSource:
    discard packet.decode(decodeExtImageCaptureSourceV1Destroy)
    c.retire(resource.id)
  of imageCopyCaptureManager:
    c.handleImageCopyCaptureManager(resource, name, packet)
  of imageCopyCaptureSession:
    c.handleImageCopyCaptureSession(resource, name, packet)
  of imageCopyCaptureFrame:
    c.handleImageCopyCaptureFrame(resource, name, packet)
  of imageCopyCaptureCursorSession:
    c.handleImageCopyCaptureCursorSession(resource, name, packet)
  of layerShell:
    c.handleLayerShell(resource, name, packet)
  of layerSurface:
    c.handleLayerSurface(resource, name, packet)
  of xdgSurface:
    c.handleXdgSurface(resource, name, packet)
  of xdgToplevel:
    c.handleXdgToplevel(resource, name, packet)
  of xdgPositioner:
    c.handlePositioner(resource, name, packet)
  of xdgPopup:
    c.handlePopup(resource, name, packet)
  of xdgDecorationManager:
    c.handleDecorationManager(resource, name, packet)
  of xdgDecoration:
    c.handleDecoration(resource, name, packet)
  of xdgDialogManager:
    c.handleDialogManager(resource, name, packet)
  of xdgDialog:
    c.handleDialog(resource, name, packet)
  of inputSeat:
    c.handleSeat(resource, name, packet)
  of cursorShapeManager:
    c.handleCursorShapeManager(resource, name, packet)
  of cursorShapeDevice:
    c.handleCursorShapeDevice(resource, name, packet)
  of inputPointer:
    if name == "release":
      discard packet.decode(decodeWlPointerRelease)
      c.releaseGesturePointer(resource)
      c.pointers.removeDevice(resource.id)
      c.retire(resource.id)
    else:
      let req = packet.decode(decodeWlPointerSetCursor)
      let core = c.nullable(req.surface, surface)
      if c.canSetCursor(resource, req.serial):
        if core == nil:
          c.scene.setCursorSurface(nil, nil, 0, 0, 0, 0)
        else:
          if core.role notin {noRole, cursorRole} or core.xdgSurfaceId != 0:
            fail(resource.id, 0, "cursor surface already has a role")
          core.role = cursorRole
          c.scene.setCursorSurface(
            core.identity, core.layer, req.hotspotX, req.hotspotY, core.content.x,
            core.content.y,
          )
  of inputKeyboard:
    discard packet.decode(decodeWlKeyboardRelease)
    c.keyboards.removeDevice(resource.id)
    c.retire(resource.id)
  of dataManager:
    c.handleDataManager(resource, name, packet)
  of dataSource:
    c.handleDataSource(resource, name, packet)
  of dataDevice:
    c.handleDataDevice(resource, name, packet)
  of dataOffer:
    c.handleDataOffer(resource, name, packet)
  of activationGlobal:
    c.handleActivation(resource, name, packet)
  of activationToken:
    c.handleActivationToken(resource, name, packet)
  of singlePixelManager:
    c.handleSinglePixel(resource, name, packet)
  of shortcutManager:
    c.handleShortcutManager(resource, name, packet)
  of shortcutInhibitor:
    discard packet.decode(decodeZwpKeyboardShortcutsInhibitorV1Destroy)
    let layer = resource.inhibitedSurface.layer
    if layer != nil:
      layer.shortcutsInhibited = false
    c.shortcutInhibitors.removeDevice(resource.id)
    c.retire(resource.id)
  of pointerConstraints:
    c.handlePointerConstraints(resource, name, packet)
  of lockedPointer, confinedPointer:
    c.handlePointerConstraint(resource, name, packet)
  of textInputManager:
    c.handleTextInputManager(resource, name, packet)
  of textInput:
    c.handleTextInput(resource, name, packet)
  of inputMethodManager:
    c.handleInputMethodManager(resource, name, packet)
  of inputMethod:
    c.handleInputMethod(resource, name, packet)
  of inputMethodKeyboardGrab:
    discard packet.decode(decodeZwpInputMethodKeyboardGrabV2Release)
    if c.inputMethodGrab == resource:
      c.endInputMethodGrab()
    c.retire(resource.id)
  of inputMethodPopupSurface:
    discard packet.decode(decodeZwpInputPopupSurfaceV2Destroy)
    let ime = c.lookup(resource.methodId)
    ime.popupIds.delete(ime.popupIds.find(resource.id))
    c.retireInputPopup(resource)
  of virtualKeyboardManager:
    let req = packet.decode(decodeZwpVirtualKeyboardManagerV1CreateVirtualKeyboard)
    if c.nullable(req.seat, inputSeat) == nil:
      fail(resource.id, 0, "virtual keyboard requires a seat")
    discard c.register(req.id, virtualKeyboard)
  of virtualKeyboard:
    c.handleVirtualKeyboard(resource, name, packet)
  of relativePointerManager:
    if name == "destroy":
      discard packet.decode(decodeZwpRelativePointerManagerV1Destroy)
      c.retire(resource.id)
    else:
      let req = packet.decode(decodeZwpRelativePointerManagerV1GetRelativePointer)
      let pointer = c.nullable(req.pointer, inputPointer)
      let relative = c.register(req.id, relativePointer)
      relative.relativePointerBase = pointer
      c.relativePointers.add(relative)
  of relativePointer:
    discard packet.decode(decodeZwpRelativePointerV1Destroy)
    c.relativePointers.removeDevice(resource.id)
    c.retire(resource.id)
  of pointerGestures:
    c.handlePointerGestures(resource, name, packet)
  of swipeGesture, pinchGesture, holdGesture:
    case resource.kind
    of swipeGesture:
      discard packet.decode(decodeZwpPointerGestureSwipeV1Destroy)
    of pinchGesture:
      discard packet.decode(decodeZwpPointerGesturePinchV1Destroy)
    else:
      discard packet.decode(decodeZwpPointerGestureHoldV1Destroy)
    c.gestures.removeDevice(resource.id)
    c.retire(resource.id)
  of primaryManager:
    c.handlePrimaryManager(resource, name, packet)
  of primaryDevice:
    c.handlePrimaryDevice(resource, name, packet)
  of primarySource:
    c.handlePrimarySource(resource, name, packet)
  of primaryOffer:
    c.handlePrimaryOffer(resource, name, packet)
  of dataControlManager:
    c.handleDataControlManager(resource, name, packet)
  of dataControlDevice:
    c.handleDataControlDevice(resource, name, packet)
  of dataControlSource:
    c.handleDataControlSource(resource, name, packet)
  of dataControlOffer:
    c.handleDataControlOffer(resource, name, packet)
  of xdgOutputManager:
    c.handleXdgOutputManager(resource, name, packet)
  of xdgOutput:
    discard packet.decode(decodeZxdgOutputV1Destroy)
    c.xdgOutputs.removeDevice(resource.id)
    c.retire(resource.id)
  of idleInhibitManager:
    if name == "create_inhibitor":
      let req = packet.decode(decodeZwpIdleInhibitManagerV1CreateInhibitor)
      let inhibitor = c.register(req.id, idleInhibitor)
      if resource.idleManagerActive:
        let core = c.lookup(req.surface)
        if core.kind != surface:
          fail(1, 1, "idle inhibitor requires a wl_surface")
        if core.idleInhibition == nil:
          core.idleInhibition = IdleInhibition()
          if core.layer != nil:
            core.layer.idleInhibition = core.idleInhibition
        inhibitor.inhibition = core.idleInhibition
        inc inhibitor.inhibition.count
    else:
      discard packet.decode(decodeZwpIdleInhibitManagerV1Destroy)
      c.retire(resource.id)
  of idleInhibitor:
    discard packet.decode(decodeZwpIdleInhibitorV1Destroy)
    if resource.inhibition != nil:
      dec resource.inhibition.count
    c.retire(resource.id)
  of idleNotifier:
    case name
    of "destroy":
      discard packet.decode(decodeExtIdleNotifierV1Destroy)
      c.retire(resource.id)
    of "get_idle_notification":
      let req = packet.decode(decodeExtIdleNotifierV1GetIdleNotification)
      c.createIdleNotification(resource, req.id, req.timeout, req.seat, false)
    else:
      let req = packet.decode(decodeExtIdleNotifierV1GetInputIdleNotification)
      c.createIdleNotification(resource, req.id, req.timeout, req.seat, true)
  of idleNotification:
    discard packet.decode(decodeExtIdleNotificationV1Destroy)
    c.idleNotifications.removeDevice(resource.id)
    c.retire(resource.id)
  of output:
    discard packet.decode(decodeWlOutputRelease)
    c.outputs.removeDevice(resource.id)
    for i in 0 ..< c.mappedSurfaces.len:
      let core = c.mappedSurfaces[i]
      let entered = core.enteredOutputs.find(resource.id)
      if entered >= 0:
        core.enteredOutputs.delete(entered)
    c.retire(resource.id)
  of riverWindowManager:
    c.handleRiverWindowManager(resource, name, packet)
  of riverWindow:
    c.handleRiverWindow(resource, name, packet)
  of riverDecoration:
    c.handleRiverDecoration(resource, name, packet)
  of riverShellSurface:
    c.handleRiverShellSurface(resource, name, packet)
  of riverNode:
    c.handleRiverNode(resource, name, packet)
  of riverOutput:
    c.handleRiverOutput(resource, name, packet)
  of riverSeat:
    c.handleRiverSeat(resource, name, packet)
  of riverPointerBinding, riverXkbBinding:
    c.handleRiverBinding(resource, name, packet)
  of riverXkbBindings:
    c.handleRiverXkbBindings(resource, name, packet)
  of callback, presentationFeedback:
    fail(resource.id, 1, "no requests at the bound version of " & $resource.kind)

proc dispatchAvailable(c: Client, onCommit: CommitHandler) {.lameRaises.} =
  c.bufferedWork = false
  let deadline = getMonoTime() + initDuration(milliseconds = 2)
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
    # A commit can copy an entire frame. Return to input handling between
    # expensive commits, even if the request count is still small.
    if i == requestsPerStep - 1 or
        (resource.kind == surface and info.get.name == "commit" and
        getMonoTime() >= deadline):
      c.bufferedWork = true
      break
  if c.eof and not c.bufferedWork:
    c.dropClient()

proc service*(c: Client, readable: bool, onCommit: CommitHandler): bool =
  ## A fatal client error is delivered on its own connection only.
  try:
    if not c.closing:
      try:
        c.pollBufferCopies()
        if readable and not c.eof and not c.bufferedWork:
          c.eof = not c.transport.readAvailable()
        c.dispatchAvailable(onCommit)
      except ProtocolError as err:
        c.dropClient()
        c.bufferedWork = false
        c.objects.clear()
        c.send encodeWlDisplayError(1, err.objectId, err.code, err.msg)
      except WireError as err:
        c.dropClient()
        c.bufferedWork = false
        c.objects.clear()
        c.send encodeWlDisplayError(1, 1, 1, err.msg)
    c.transport.flush()
    result = not c.closing or c.transport.wantsWrite
  except LameError:
    result = false
