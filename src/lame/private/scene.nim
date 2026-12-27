## A bounded stack of compositor-owned, premultiplied surface snapshots.

when defined(nimony):
  {.feature: "lenientnils".}
  import std/[assertions, sequtils]
else:
  {.experimental: "views".}

import ../shm
import ../wire
import ./[layershell, outputgeometry, rendering, xdgshell]
include ./errorpragmas

const CursorShapeCount* = 36

type
  CursorImage* = object ## A premultiplied ARGB bitmap and its hotspot in image pixels.
    frame*: ShmFrame
    hotspotX*, hotspotY*: int32

  CursorTheme* = array[CursorShapeCount, CursorImage]

  CursorOverlay* = object ## A cursor bitmap clipped to the physical framebuffer.
    frame*: ShmFrame
    x*, y*: int32

  InputRegionOp* = object
    bounds*: Rect
    add*: bool

  InputRegion* = ref object
    operations*: seq[InputRegionOp]

  SurfaceIdentity* = ref object
    clientId*: uint64
    surfaceId*: uint32
    alive*: bool

  BufferViewport* = object
    source*: Rect # In 24.8 fixed-point units after buffer transform and scale.
    width*, height*: int32

  SurfaceDamage* = object
    surface*, buffer*: Rect
    full*: bool

  IdleInhibition* = ref object
    count*: int

  Layer* = ref object
    toplevel, subsurfaceRoot, transientFor: Layer
    x*, y*: int64
    frame: ShmFrame
    image: RenderImage
    shmFormat: uint32 = high(uint32)
    scale*: int32 = 1
    transform*: int32
    viewport*: BufferViewport
    opacity*: uint32 = high(uint32)
    identity*: SurfaceIdentity
    presentationFeedback*: seq[uint32]
    originX*, originY*: int64
    bounds*: Rect
    positionGeneration*: uint32
    fixedOutputId*: OutputId
    windowMode*: WindowMode
    band*: LayerBand = windowBand
    keyboard*: LayerKeyboard
    minimized*: bool
    shortcutsInhibited*: bool
    modal: bool
    inputRegion*: InputRegion
    idleInhibition*: IdleInhibition
    mapped*: bool
    dragIcon: bool
    lockOutput*: DisplayOutput
    xdgToplevel*: bool
    managerHidden*: bool ## Hidden by an external window manager.

  CursorTexture = object
    layer: Layer
    hotspotX, hotspotY: int32

  DesktopSurface* = ref object
    initialized*: bool
    state*: LayerShellState
    output*: DisplayOutput
    layer*: Layer
    placement*: LayerPlacement

  Scene* = ref object
    desktopDirty*: bool
    desktopSurfaces: seq[DesktopSurface]
    cursorManaged: bool
    cursorShapeVersion*, cursorShape*: uint32
    cursorVisible*: bool
    cursorUsesNative*: bool = true
    cursorRevision*: uint64
    cursorSurface*: SurfaceIdentity
    cursorLayer: Layer
    cursorX, cursorY, cursorHotspotX, cursorHotspotY, cursorOffsetX, cursorOffsetY:
      int64
    cursorTheme: array[CursorShapeCount, CursorTexture]
    output*: OutputGeometry
    sessionLocked*, lockConfirmed*: bool
    lockClient*, lockFrame*: uint64
    outputs*: seq[DisplayOutput]
    lastOutputId*: OutputId
    revision*: uint64
    damage: Rect
    outputCaptureEpoch*, outputCaptureSequence*: uint64
    manageWindows*, enableIdleInhibit*, idleNotificationsEnabled*: bool
    externalManager*: bool ## A window manager client places, stacks and focuses windows.
    presentationEnabled*: bool
    relativePointerEnabled*, pointerConstraintsEnabled*, textInputEnabled*: bool
    pointerGesturesVersion*: uint32
    presentationClock*: uint32
    renderer*: Renderer
    pendingDmaBufPlanes*, pendingCopies*, pendingCopyBytes*: int
    nextWindow, modalSurfaces: int
    bytes: int
    layers, dragLayers: seq[Layer]

const
  maxSceneBytes = 2 * MaxShmFrameBytes
  FixedUnit* = 256

func width*(scene: Scene): int32 {.inline.} =
  scene.output.logicalWidth

func height*(scene: Scene): int32 {.inline.} =
  scene.output.logicalHeight

func addDamage*(bounds: var Rect, damage: Rect) =
  if damage.width > 0 and damage.height > 0:
    if bounds.width == 0 or bounds.height == 0:
      bounds = damage
    else:
      let x = min(bounds.x, damage.x)
      let y = min(bounds.y, damage.y)
      bounds = Rect(
        x: x,
        y: y,
        width: max(bounds.x + bounds.width, damage.x + damage.width) - x,
        height: max(bounds.y + bounds.height, damage.y + damage.height) - y,
      )

func desktopBounds*(scene: Scene): Rect =
  if scene.outputs.len == 0:
    return Rect(width: scene.width, height: scene.height)
  result = Rect()
  for i in 0 ..< scene.outputs.len:
    result.addDamage(scene.outputs[i].bounds())

proc markChanged*(scene: Scene) =
  inc scene.revision
  scene.damage = scene.desktopBounds()

proc takeDamage*(scene: Scene): Rect =
  result = scene.damage
  scene.damage = Rect()

proc sessionLockChanged*(scene: Scene) =
  scene.markChanged()
  inc scene.cursorRevision
  inc scene.outputCaptureEpoch
  for i in 0 ..< scene.outputs.len:
    inc scene.outputs[i].captureEpoch

proc invalidateLockFrame*(scene: Scene) =
  inc scene.lockFrame
  # The host uses zero to indicate that no acknowledgment is pending.
  if scene.lockFrame == 0:
    inc scene.lockFrame

proc invalidateLockPresentation*(scene: Scene) =
  if scene.sessionLocked and scene.lockClient != 0 and not scene.lockConfirmed:
    scene.invalidateLockFrame()
    scene.markChanged()

func rootLayer*(layer: Layer): Layer =
  if layer != nil and layer.toplevel != nil: layer.toplevel else: layer

func visible*(layer: Layer): bool =
  if layer == nil or not layer.mapped or layer.rootLayer().managerHidden:
    return false
  var window = layer.rootLayer()
  while window != nil:
    if window.minimized:
      return false
    window = window.transientFor
  true

func lockLayerVisible(root: Layer): bool =
  let output = root.lockOutput
  output != nil and output.active and root.visible() and
    root.bounds.width == output.geometry.logicalWidth and
    root.bounds.height == output.geometry.logicalHeight

func visibleOnOutput*(scene: Scene, layer: Layer, output: DisplayOutput = nil): bool =
  if not layer.visible():
    return false
  let root = layer.rootLayer()
  if scene.sessionLocked:
    scene.lockConfirmed and root.lockLayerVisible() and
      (output == nil or root.lockOutput == output)
  else:
    root.lockOutput == nil

func activeLockLayer*(scene: Scene, output: DisplayOutput = nil): Layer =
  if scene.sessionLocked and scene.lockConfirmed:
    for i in 0 ..< scene.layers.len:
      let layer = scene.layers[i]
      if layer.rootLayer() == layer and scene.visibleOnOutput(layer, output):
        return layer
  nil

func outputAt*(scene: Scene, x, y: int64): DisplayOutput =
  for i in 0 ..< scene.outputs.len:
    let output = scene.outputs[i]
    let bounds = output.bounds()
    if output.active and x >= bounds.x and y >= bounds.y and x < bounds.x + bounds.width and
        y < bounds.y + bounds.height:
      return output
  nil

func cursorOutput*(scene: Scene): DisplayOutput =
  scene.outputAt(scene.cursorX, scene.cursorY)

func showsCursor*(scene: Scene, output: DisplayOutput = nil): bool =
  if not scene.cursorVisible:
    return false
  if not scene.sessionLocked:
    return true
  let target = scene.cursorOutput()
  target != nil and (output == nil or output == target) and
    scene.activeLockLayer(target) != nil and
    (scene.cursorSurface == nil or scene.cursorSurface.clientId == scene.lockClient)

func keyboardLayer*(layer: Layer): Layer =
  if layer != nil and layer.subsurfaceRoot != nil: layer.subsurfaceRoot else: layer

func bufferDimensions*(layer: Layer): tuple[width, height: int] =
  if layer == nil:
    (0, 0)
  else:
    (layer.frame.width, layer.frame.height)

func transformedDimensions*(
    width, height: int, transform: int32
): tuple[width, height: int] =
  if (transform and 1) != 0:
    (height, width)
  else:
    (width, height)

func surfaceDimensions*(layer: Layer): tuple[width, height: int] =
  let (width, height) = layer.bufferDimensions()
  if width == 0:
    return (0, 0)
  let viewport = layer.viewport
  if viewport.width > 0:
    return (int(viewport.width), int(viewport.height))
  if viewport.source.width > 0:
    return (
      int(viewport.source.width div FixedUnit),
      int(viewport.source.height div FixedUnit),
    )
  let (transformedWidth, transformedHeight) =
    transformedDimensions(width, height, layer.transform)
  let scale = int(layer.scale)
  (transformedWidth div scale, transformedHeight div scale)

func hasDamage*(damage: SurfaceDamage): bool =
  damage.full or damage.surface.width > 0 or damage.buffer.width > 0

func bufferDamage(layer: Layer, damage: Rect, bounds: Rect): Rect =
  let (width, height) = layer.bufferDimensions()
  let (w, h) = (int64(width), int64(height))
  let area = intersect(damage, Rect(width: w, height: h))
  if area.width == 0 or area.height == 0:
    return Rect()
  if layer.viewport.width > 0 or layer.viewport.source.width > 0:
    return bounds

  # Invert the transform used when sampling the buffer, in edge coordinates.
  let (x, y) = (area.x, area.y)
  let (right, bottom) = (x + area.width, y + area.height)
  let (left, top, endX, endY) =
    case layer.transform
    of 1:
      (h - bottom, x, h - y, right)
    of 2:
      (w - right, h - bottom, w - x, h - y)
    of 3:
      (y, w - right, bottom, w - x)
    of 4:
      (w - right, y, w - x, bottom)
    of 5:
      (y, x, bottom, right)
    of 6:
      (x, h - bottom, right, h - y)
    of 7:
      (h - bottom, w - right, h - y, w - x)
    else:
      (x, y, right, bottom)
  let scale = int64(layer.scale)
  let dx = left div scale
  let dy = top div scale
  Rect(
    x: dx,
    y: dy,
    width: (endX + scale - 1) div scale - dx,
    height: (endY + scale - 1) div scale - dy,
  )

proc markSurfaceChanged*(scene: Scene, layer: Layer, damage: SurfaceDamage) =
  if scene.sessionLocked and layer.rootLayer().lockOutput != nil:
    scene.markChanged()
    return
  let (width, height) = layer.surfaceDimensions()
  let bounds = Rect(width: width, height: height)
  var dirty = bounds
  if damage.hasDamage() and not damage.full:
    var surface = damage.surface
    surface.x -= layer.x - layer.originX
    surface.y -= layer.y - layer.originY
    dirty = intersect(surface, bounds)
    dirty.addDamage(layer.bufferDamage(damage.buffer, bounds))
  dirty.x += layer.x
  dirty.y += layer.y
  let visible = intersect(dirty, scene.desktopBounds())
  if visible.width > 0 and visible.height > 0:
    inc scene.revision
    scene.damage.addDamage(visible)

func sourcePixels(layer: Layer, width, height: int): Rect =
  # Keep crop coordinates precise in transformed buffer pixels, before normalizing for GLES.
  let source = layer.viewport.source
  if source.width > 0:
    let scale = int64(layer.scale)
    Rect(
      x: source.x * scale,
      y: source.y * scale,
      width: source.width * scale,
      height: source.height * scale,
    )
  else:
    Rect(width: int64(width) * FixedUnit, height: int64(height) * FixedUnit)

func frameBytes(width, height: int): int =
  width * height * sizeof(uint32)

func frameBytes(frame: ShmFrame): int =
  frameBytes(frame.width, frame.height)

proc storeFrame*(scene: Scene, current: var Layer, frame: sink ShmFrame): bool =
  let previousBytes =
    if current == nil:
      0
    else:
      current.frame.frameBytes()
  let bytes = frame.frameBytes()
  let retainedBytes = scene.bytes - previousBytes
  if bytes > maxSceneBytes - retainedBytes:
    return false

  var image: RenderImage = nil
  if scene.renderer.enabled:
    image = scene.renderer.uploadFrame(frame)
    if image == nil:
      return false
    frame.pixels = @[]
  if current == nil:
    current = Layer()
  current.frame = frame
  current.image = image
  current.shmFormat = high(uint32)
  scene.bytes = retainedBytes + bytes
  true

proc storeShmBuffer*(
    scene: Scene, current: var Layer, buffer: ShmBuffer, damage: Rect
): bool {.lameRaises.} =
  let (width, height) = buffer.bufferDimensions()
  let bounds = Rect(width: width, height: height)
  if damage.width > 0 and damage.height > 0 and scene.renderer.update != nil and
      current != nil and current.image != nil and
      current.shmFormat == buffer.pixelFormat() and
      current.bufferDimensions() == (width, height):
    let area = intersect(damage, bounds)
    if area != bounds:
      if area.width == 0 or area.height == 0:
        buffer.checkShmBacking()
        return true
      let patch = buffer.readFrameRegion(
        int(area.x), int(area.y), int(area.width), int(area.height)
      )
      if scene.renderer.updateFrame(current.image, patch, int32(area.x), int32(area.y)):
        return true
  if not scene.storeFrame(current, buffer.readFrame()):
    return false
  current.shmFormat = buffer.pixelFormat()
  true

proc addChildLayer(layers: var seq[Layer], layer: Layer) =
  var index = layers.len
  while index > 0 and layers[index - 1].rootLayer() != layer.toplevel:
    dec index
  when defined(nimony):
    assert index >= 0
    layers.insert([layer], index)
  else:
    layers.insert(layer, index)

proc storeImage*(scene: Scene, current: var Layer, image: RenderImage): bool =
  let previousBytes =
    if current == nil:
      0
    else:
      current.frame.frameBytes()
  let (width, height) = image.dimensions()
  let bytes = frameBytes(width, height)
  let retainedBytes = scene.bytes - previousBytes
  if bytes > maxSceneBytes - retainedBytes:
    return false

  if current == nil:
    current = Layer()
  current.frame = ShmFrame(width: width, height: height)
  current.image = image
  current.shmFormat = high(uint32)
  scene.bytes = retainedBytes + bytes
  true

func primaryOutput*(scene: Scene): DisplayOutput =
  if scene.outputs.len > 0:
    scene.outputs[0]
  else:
    nil

func findOutput*(scene: Scene, id: OutputId): DisplayOutput =
  for i in 0 ..< scene.outputs.len:
    if scene.outputs[i].id == id:
      return scene.outputs[i]
  nil

func outputFor*(scene: Scene, bounds: Rect): DisplayOutput =
  let centerX = bounds.x + bounds.width div 2
  let centerY = bounds.y + bounds.height div 2
  var largest = -1'i64
  var nearest = high(int64)
  result = nil
  for i in 0 ..< scene.outputs.len:
    let output = scene.outputs[i]
    let area = output.bounds()
    let overlap = intersect(area, bounds)
    let coverage = overlap.width * overlap.height
    let distance =
      abs(centerX - clamp(centerX, area.x, area.x + area.width - 1)) +
      abs(centerY - clamp(centerY, area.y, area.y + area.height - 1))
    if coverage > largest or (coverage == largest and distance < nearest):
      result = output
      largest = coverage
      nearest = distance

func outputBounds*(scene: Scene, output: DisplayOutput): Rect =
  if output == nil:
    Rect(width: scene.width, height: scene.height)
  else:
    output.bounds()

func workArea*(scene: Scene, output: DisplayOutput): Rect =
  if output == nil:
    scene.outputBounds(output)
  else:
    output.workArea

func workArea*(scene: Scene): Rect =
  scene.workArea(scene.primaryOutput())

func bandEnd(layers: openArray[Layer], band: LayerBand): int =
  for i in 0 ..< layers.len:
    if layers[i].rootLayer().band > band:
      return i
  layers.len

proc insertLayers(layers: var seq[Layer], group: openArray[Layer], index: int) =
  when defined(nimony):
    assert index >= 0
    layers.insert(group, index)
  else:
    for i in 0 ..< group.len:
      layers.insert(group[i], index + i)

proc show*(
    scene: Scene,
    layer, parent, subsurfaceRoot: Layer,
    popupX = 0'i64,
    popupY = 0'i64,
    dragIcon = false,
    band = windowBand,
) =
  if parent == nil:
    layer.band = band
    layer.bounds = Rect()
    layer.dragIcon = dragIcon
    if dragIcon:
      scene.dragLayers.add(layer)
    else:
      if scene.manageWindows and not scene.externalManager and band == windowBand and
          layer.lockOutput == nil:
        let area = scene.workArea()
        layer.bounds.x =
          area.x + min(int64(scene.nextWindow * 48), max(0'i64, area.width - 48))
        layer.bounds.y =
          area.y + min(int64(scene.nextWindow * 32), max(0'i64, area.height - 32))
        scene.nextWindow = (scene.nextWindow + 1) mod 8
      let index = bandEnd(scene.layers, band)
      scene.layers.insertLayers([layer], index)
  else:
    layer.toplevel = parent.rootLayer()
    layer.subsurfaceRoot = subsurfaceRoot
    layer.dragIcon = parent.dragIcon
    layer.bounds = Rect(x: parent.bounds.x + popupX, y: parent.bounds.y + popupY)
    if layer.dragIcon:
      scene.dragLayers.addChildLayer(layer)
    else:
      scene.layers.addChildLayer(layer)
  layer.mapped = true
  scene.markChanged()

proc restackChildren(
    layers: var seq[Layer], root: Layer, stack: openArray[Layer]
): bool =
  var ordered: seq[Layer] = @[]
  for i in 0 ..< layers.len:
    let layer = layers[i]
    if layer == root:
      for j in 0 ..< stack.len:
        ordered.add(stack[j])
    elif layer.subsurfaceRoot != root:
      ordered.add(layer)
  if ordered.len != layers.len:
    layers = ordered
    return true
  for i in 0 ..< ordered.len:
    if ordered[i] != layers[i]:
      layers = ordered
      return true
  false

proc restackSubsurfaces*(scene: Scene, root: Layer, stack: openArray[Layer]) =
  let changed =
    if root.dragIcon:
      scene.dragLayers.restackChildren(root, stack)
    else:
      scene.layers.restackChildren(root, stack)
  if changed:
    scene.markChanged()

proc moveDragIcon*(scene: Scene, dx, dy: int64) =
  if scene.dragLayers.len == 0 or (dx == 0 and dy == 0):
    return
  for i in 0 ..< scene.dragLayers.len:
    let layer = scene.dragLayers[i]
    layer.originX += dx
    layer.originY += dy
    layer.x += dx
    layer.y += dy
    layer.bounds.x += dx
    layer.bounds.y += dy
  scene.markChanged()

func windowGroup(layer: Layer): Layer =
  result = layer.rootLayer()
  while result != nil and result.transientFor != nil:
    result = result.transientFor

proc raiseWindow*(scene: Scene, layer: Layer) =
  let group = layer.windowGroup()
  if group == nil or group.band != windowBand or group.lockOutput != nil:
    return
  let top = bandEnd(scene.layers, windowBand) - 1
  if top < 0 or scene.layers[top].windowGroup() == group:
    return
  var ordered, moved: seq[Layer] = @[]
  for i in 0 ..< scene.layers.len:
    let candidate = scene.layers[i]
    if candidate.windowGroup() == group:
      moved.add(candidate)
    else:
      ordered.add(candidate)
  ordered.insertLayers(moved, bandEnd(ordered, windowBand))
  scene.layers = ordered
  scene.markChanged()

proc placeRoot*(scene: Scene, root, other: Layer, above: bool) =
  ## Moves a root layer with its popups and subsurfaces within the window band:
  ## directly above or below `other`'s, or to the top or bottom of the band when
  ## `other` is nil. Transient links are ignored; the caller orders dialogs.
  if root == nil or root.band != windowBand or root == other or
      (other != nil and other.band != windowBand):
    return
  var ordered, moved: seq[Layer] = @[]
  for i in 0 ..< scene.layers.len:
    let layer = scene.layers[i]
    if layer.rootLayer() == root:
      moved.add(layer)
    else:
      ordered.add(layer)
  if moved.len == 0:
    return
  var index = -1
  if other == nil:
    if above:
      index = bandEnd(ordered, windowBand)
    else:
      index = bandEnd(ordered, LayerBand(ord(windowBand) - 1))
  else:
    for i in 0 ..< ordered.len:
      if ordered[i].rootLayer() == other:
        if index < 0 or above:
          index = if above: i + 1 else: i
        if not above:
          break
    if index < 0:
      return
  ordered.insertLayers(moved, index)
  if ordered != scene.layers:
    scene.layers = ordered
    scene.markChanged()

proc setLayerBand(scene: Scene, root: Layer, band: LayerBand) =
  if root.band != band:
    var ordered, moved: seq[Layer] = @[]
    for i in 0 ..< scene.layers.len:
      let layer = scene.layers[i]
      if layer.rootLayer() == root:
        moved.add(layer)
      else:
        ordered.add(layer)
    root.band = band
    ordered.insertLayers(moved, bandEnd(ordered, band))
    scene.layers = ordered
    scene.markChanged()

proc setTransient*(scene: Scene, child, parent: Layer) =
  if child == nil or child.transientFor == parent:
    return
  child.transientFor = nil
  if parent != nil:
    # Move the child and its own dialogs above the parent's window group.
    scene.raiseWindow(parent)
    scene.raiseWindow(child)
    child.transientFor = parent
  scene.markChanged()

proc moveWindow*(scene: Scene, root: Layer, x, y: int64) =
  let dx = x - root.bounds.x
  let dy = y - root.bounds.y
  if dx == 0 and dy == 0:
    return
  for i in 0 ..< scene.layers.len:
    let layer = scene.layers[i]
    if layer == root or layer.subsurfaceRoot == root or layer.toplevel == root:
      layer.bounds.x += dx
      layer.bounds.y += dy
      layer.x += dx
      layer.y += dy
      layer.originX += dx
      layer.originY += dy
  scene.markChanged()

proc minimize*(scene: Scene, layer: Layer) =
  if not layer.minimized:
    layer.minimized = true
    scene.markChanged()

proc restore*(scene: Scene, layer: Layer) =
  var window = layer.rootLayer()
  while window != nil:
    if window.minimized:
      window.minimized = false
      scene.markChanged()
    window = window.transientFor

proc positionWindow*(scene: Scene, root: Layer, x, y: int64) =
  let bounds = Rect(x: x, y: y, width: root.bounds.width, height: root.bounds.height)
  let area = scene.workArea(scene.outputFor(bounds))
  let visibleX = min(32'i64, min(root.bounds.width, area.width))
  let visibleY = min(24'i64, min(root.bounds.height, area.height))
  let left =
    clamp(x, area.x + visibleX - root.bounds.width, area.x + area.width - visibleX)
  let top = clamp(y, area.y, area.y + area.height - visibleY)
  if left != root.bounds.x or top != root.bounds.y:
    scene.moveWindow(root, left, top)

proc repositionWindows*(scene: Scene) =
  if scene.manageWindows and not scene.externalManager and scene.outputs.len > 0:
    for i in 0 ..< scene.layers.len:
      let layer = scene.layers[i]
      if layer == layer.rootLayer() and layer.band == windowBand and
          layer.lockOutput == nil and layer.windowMode == windowed:
        scene.positionWindow(layer, layer.bounds.x, layer.bounds.y)

func canFocusKeyboard*(layer: Layer): bool =
  layer.visible() and
    (layer.rootLayer().band == windowBand or layer.rootLayer().keyboard != keyboardNone)

func exclusiveKeyboardLayer*(scene: Scene): Layer =
  if scene.sessionLocked:
    return scene.activeLockLayer()
  for i in countdown(scene.layers.high, 0):
    let layer = scene.layers[i]
    if layer.rootLayer().band < topBand:
      break
    if layer == layer.rootLayer() and layer.visible() and
        layer.keyboard == keyboardExclusive:
      return layer
  nil

proc addDesktopSurface*(scene: Scene, desktop: DesktopSurface) =
  scene.desktopSurfaces.add(desktop)

proc removeDesktopSurface*(scene: Scene, desktop: DesktopSurface) =
  for i in 0 ..< scene.desktopSurfaces.len:
    if scene.desktopSurfaces[i] == desktop:
      scene.desktopSurfaces.delete(i)
      if desktop.initialized:
        scene.desktopDirty = true
      break

proc arrangeDesktopLayer(scene: Scene, desktop: DesktopSurface, area: Rect) =
  let layer = desktop.layer
  let (surfaceWidth, surfaceHeight) = layer.surfaceDimensions()
  desktop.placement = placeLayer(desktop.state, area, surfaceWidth, surfaceHeight)
  if layer != nil and layer.mapped:
    scene.setLayerBand(layer, desktop.state.band)
    layer.keyboard = desktop.state.keyboard
    layer.fixedOutputId = desktop.output.id
    let bounds = desktop.placement.bounds
    scene.moveWindow(layer, bounds.x, bounds.y)
    layer.bounds = bounds

proc arrangeDesktopOutput(scene: Scene, output: DisplayOutput): bool =
  let bounds = output.bounds()
  var available = bounds
  for band in countdown(overlayBand, backgroundBand):
    for i in 0 ..< scene.desktopSurfaces.len:
      let desktop = scene.desktopSurfaces[i]
      if desktop.output == output and desktop.initialized and desktop.state.band == band and
          desktop.layer != nil:
        let edge = desktop.state.reservationEdge()
        if edge != 0:
          scene.arrangeDesktopLayer(desktop, available)
          available.reserve(desktop.state, edge)
  for i in 0 ..< scene.desktopSurfaces.len:
    let desktop = scene.desktopSurfaces[i]
    if desktop.output == output and desktop.initialized and
        (desktop.layer == nil or desktop.state.reservationEdge() == 0):
      let area = if desktop.state.exclusiveZone < 0: bounds else: available
      scene.arrangeDesktopLayer(desktop, area)
  result = available != output.workArea
  output.workArea = available

proc arrangeDesktop*(scene: Scene): bool =
  scene.desktopDirty = false
  let primary = scene.primaryOutput()
  for i in 0 ..< scene.desktopSurfaces.len:
    let desktop = scene.desktopSurfaces[i]
    if desktop.output == nil:
      desktop.output = primary
  result = false
  for i in 0 ..< scene.outputs.len:
    if scene.arrangeDesktopOutput(scene.outputs[i]):
      result = true
  if result:
    scene.repositionWindows()

proc setModal*(scene: Scene, layer: Layer, modal: bool) =
  if layer != nil and layer.mapped and layer.modal != modal:
    layer.modal = modal
    scene.modalSurfaces += (if modal: 1 else: -1)

func modalTarget*(scene: Scene, layer: Layer): Layer =
  let root = layer.rootLayer()
  if not scene.sessionLocked and root != nil and scene.modalSurfaces != 0:
    for i in countdown(scene.layers.high, 0):
      let dialog = scene.layers[i]
      if dialog.modal and dialog.visible():
        var parent = dialog.transientFor
        while parent != nil:
          if parent == root:
            return dialog
          parent = parent.transientFor
  nil

func nextWindow*(scene: Scene, current: Layer): Layer =
  let root = current.rootLayer()
  var first: Layer = nil
  var found = root == nil
  for i in countdown(scene.layers.high, 0):
    let layer = scene.layers[i]
    if layer == layer.rootLayer() and layer.band == windowBand and
        layer.lockOutput == nil and scene.modalTarget(layer) == nil:
      if first == nil:
        first = layer
      if found:
        return layer
      found = layer == root
  first

proc setMode*(scene: Scene, geometry: OutputGeometry) =
  let resized =
    geometry.logicalWidth != scene.width or geometry.logicalHeight != scene.height
  let redraw =
    resized or geometry.modeWidth != scene.output.modeWidth or
    geometry.modeHeight != scene.output.modeHeight or
    geometry.scale != scene.output.scale
  scene.output = geometry
  if redraw:
    scene.markChanged()
    if scene.cursorLayer != nil:
      inc scene.cursorRevision
  if resized:
    scene.desktopDirty = true

proc removeLayer(layers: var seq[Layer], layer: Layer) =
  for i in 0 ..< layers.len:
    if layers[i] == layer:
      layers.delete(i)
      break

proc hide*(scene: Scene, layer: Layer) =
  if layer != nil and layer.mapped:
    scene.setModal(layer, false)
    if layer.dragIcon:
      scene.dragLayers.removeLayer(layer)
    else:
      scene.layers.removeLayer(layer)
    if layer.lockOutput != nil:
      inc scene.cursorRevision
    layer.mapped = false
    layer.toplevel = nil
    layer.subsurfaceRoot = nil
    scene.markChanged()

proc remove*(scene: Scene, layer: var Layer) =
  if layer != nil:
    if layer == layer.rootLayer():
      for i in 0 ..< scene.layers.len:
        if scene.layers[i].transientFor == layer:
          scene.layers[i].transientFor = layer.transientFor
    scene.hide(layer)
    scene.bytes -= layer.frame.frameBytes()
    layer.frame = ShmFrame()
    layer.image = nil
    layer = nil

proc selectCursor(
    scene: Scene,
    layer: Layer,
    surface: SurfaceIdentity,
    native: bool,
    hotspotX, hotspotY, offsetX, offsetY: int64,
) =
  if scene.cursorLayer != layer or scene.cursorSurface != surface or
      scene.cursorUsesNative != native or scene.cursorHotspotX != hotspotX or
      scene.cursorHotspotY != hotspotY or scene.cursorOffsetX != offsetX or
      scene.cursorOffsetY != offsetY:
    scene.cursorLayer = layer
    scene.cursorSurface = surface
    scene.cursorUsesNative = native
    scene.cursorHotspotX = hotspotX
    scene.cursorHotspotY = hotspotY
    scene.cursorOffsetX = offsetX
    scene.cursorOffsetY = offsetY
    inc scene.cursorRevision

proc setCursorShape*(scene: Scene, shape: uint32) =
  scene.cursorShape = shape
  let requested = scene.cursorTheme[int(shape) - 1]
  let texture =
    if requested.layer != nil:
      requested
    else:
      scene.cursorTheme[0]
  scene.selectCursor(
    texture.layer, nil, texture.layer == nil, texture.hotspotX, texture.hotspotY, 0, 0
  )

proc installCursorTheme*(scene: Scene, theme: sink CursorTheme) =
  scene.cursorManaged = true
  for i in 0 ..< theme.len:
    var layer = scene.cursorTheme[i].layer
    scene.remove(layer)
    scene.cursorTheme[i] = CursorTexture()
    let image = theme[i]
    let width = image.frame.width
    let height = image.frame.height
    if width in 1 .. 256 and height in 1 .. 256 and
        image.frame.pixels.len == width * height and image.hotspotX >= 0 and
        image.hotspotX < width and image.hotspotY >= 0 and image.hotspotY < height:
      if scene.storeFrame(layer, image.frame):
        scene.cursorTheme[i] = CursorTexture(
          layer: layer, hotspotX: image.hotspotX, hotspotY: image.hotspotY
        )
  scene.cursorShapeVersion = if scene.cursorTheme[0].layer == nil: 0'u32 else: 2'u32
  scene.setCursorShape(1)

proc detachRenderer*(scene: Scene) =
  # Any client-owned textures and pending copies must be released first.
  if scene.renderer.enabled:
    scene.installCursorTheme(default(CursorTheme))
  scene.renderer = Renderer()

proc enableCursorForwarding*(scene: Scene, shapeVersion: uint32) =
  scene.cursorManaged = true
  scene.cursorShapeVersion = shapeVersion
  scene.setCursorShape(1)

proc setCursorSurface*(
    scene: Scene,
    owner: SurfaceIdentity,
    layer: Layer,
    hotspotX, hotspotY, bufferX, bufferY: int64,
) =
  if scene.cursorManaged:
    scene.cursorShape = 0
    scene.selectCursor(layer, owner, false, hotspotX, hotspotY, bufferX, bufferY)

proc updateCursorSurface*(
    scene: Scene, owner: SurfaceIdentity, layer: Layer, bufferX, bufferY: int64
) =
  if owner != nil and scene.cursorSurface == owner:
    scene.cursorLayer = layer
    scene.cursorOffsetX = bufferX
    scene.cursorOffsetY = bufferY
    inc scene.cursorRevision

proc moveCursor*(scene: Scene, x, y: int64, visible: bool) =
  if scene.cursorVisible != visible or scene.cursorX != x or scene.cursorY != y:
    scene.cursorX = x
    scene.cursorY = y
    scene.cursorVisible = visible
    if scene.cursorLayer != nil:
      inc scene.cursorRevision

func cursorPosition(scene: Scene): tuple[x, y: int64] =
  (
    scene.cursorX - scene.cursorHotspotX + scene.cursorOffsetX,
    scene.cursorY - scene.cursorHotspotY + scene.cursorOffsetY,
  )

func cursorBounds*(scene: Scene): Rect =
  let layer = scene.cursorLayer
  if scene.showsCursor() and layer != nil and layer.opacity != 0:
    let (x, y) = scene.cursorPosition()
    let (width, height) = layer.surfaceDimensions()
    intersect(Rect(x: x, y: y, width: width, height: height), scene.desktopBounds())
  else:
    Rect()

func accepts*(region: InputRegion, x, y: int64): bool =
  if region == nil:
    return true
  for i in countdown(region.operations.high, 0):
    let bounds = region.operations[i].bounds
    if x >= bounds.x and y >= bounds.y and x < bounds.x + bounds.width and
        y < bounds.y + bounds.height:
      return region.operations[i].add
  false

func canShowOnOutput(layer: Layer, output: DisplayOutput): bool =
  if output == nil or not output.active or not layer.visible():
    return false
  let root = layer.rootLayer()
  (root.lockOutput == nil or root.lockOutput == output) and
    (root.fixedOutputId == 0 or root.fixedOutputId == output.id)

func intersectsOutput*(layer: Layer, output: DisplayOutput): bool =
  if not layer.canShowOnOutput(output):
    return false
  let (width, height) = layer.surfaceDimensions()
  let area = output.bounds()
  width > 0 and height > 0 and layer.x < area.x + area.width and
    layer.y < area.y + area.height and layer.x + width > area.x and
    layer.y + height > area.y

func compositionStart*(
    scene: Scene, output: DisplayOutput
): tuple[first: int, opaque: bool] =
  if scene.sessionLocked:
    return (0, true)
  for i in countdown(scene.layers.high, 0):
    let layer = scene.layers[i]
    if layer == layer.rootLayer() and layer.windowMode == fullscreen and
        layer.fixedOutputId == output.id and scene.visibleOnOutput(layer, output):
      var first = i
      while first > 0 and scene.layers[first - 1].rootLayer() == layer:
        dec first
      return (first, true)
  (0, false)

iterator compositionLayers(scene: Scene, output: DisplayOutput): Layer =
  let (first, _) = scene.compositionStart(output)
  for i in first ..< scene.layers.len:
    let layer = scene.layers[i]
    if scene.visibleOnOutput(layer, output) and layer.intersectsOutput(output):
      yield layer
  if not scene.sessionLocked:
    for i in 0 ..< scene.dragLayers.len:
      let layer = scene.dragLayers[i]
      if layer.intersectsOutput(output):
        yield layer

iterator presentationLayers*(scene: Scene, output: DisplayOutput): Layer =
  for layer in scene.compositionLayers(output):
    if layer.presentationFeedback.len > 0:
      yield layer

func inhibitsIdle(layer: Layer, output: DisplayOutput): bool =
  layer.idleInhibition != nil and layer.idleInhibition.count > 0 and
    layer.intersectsOutput(output)

func idleInhibited*(scene: Scene): bool =
  if scene.enableIdleInhibit:
    for j in 0 ..< scene.outputs.len:
      let output = scene.outputs[j]
      for layer in scene.compositionLayers(output):
        if layer.inhibitsIdle(output):
          return true
  false

func hitTest*(scene: Scene, x, y: WireFixed): Layer =
  let pixelX = int64(int32(x)) shr 8
  let pixelY = int64(int32(y)) shr 8
  let output = scene.outputAt(pixelX, pixelY)
  if output == nil:
    return nil
  let (first, _) = scene.compositionStart(output)
  for i in countdown(scene.layers.high, first):
    let layer = scene.layers[i]
    if not scene.visibleOnOutput(layer, output) or not layer.canShowOnOutput(output):
      continue
    let (width, height) = layer.surfaceDimensions()
    if pixelX >= layer.x and pixelY >= layer.y and pixelX < layer.x + width and
        pixelY < layer.y + height and
        layer.inputRegion.accepts(pixelX - layer.originX, pixelY - layer.originY):
      return layer
  nil

func screenshotWindowAt*(scene: Scene, output: DisplayOutput, x, y: int64): Layer =
  let (first, _) = scene.compositionStart(output)
  for i in countdown(scene.layers.high, first):
    let layer = scene.layers[i]
    if not scene.visibleOnOutput(layer, output) or not layer.canShowOnOutput(output) or
        layer.opacity == 0:
      continue
    let (width, height) = layer.surfaceDimensions()
    if x >= layer.x and y >= layer.y and x < layer.x + width and y < layer.y + height:
      let root = layer.rootLayer()
      return if root.xdgToplevel: root else: nil
  nil

func topLayer*(scene: Scene): Layer =
  if scene.sessionLocked:
    return scene.activeLockLayer()
  for i in countdown(scene.layers.high, 0):
    let layer = scene.layers[i]
    if layer.rootLayer().band == windowBand and scene.visibleOnOutput(layer):
      return layer
  nil

func over(source, destination: uint32): uint32 {.inline.} =
  let alpha = source shr 24
  if alpha == 255:
    return source
  if alpha == 0:
    return destination
  let inverse = 255 - alpha
  result = 0
  for shift in [0, 8, 16, 24]:
    let foreground = (source shr shift) and 255
    let background = (destination shr shift) and 255
    let value = foreground + (background * inverse + 127) div 255
    result = result or (min(value, 255'u32) shl shift)

func applyOpacity(pixel, opacity: uint32): uint32 {.inline.} =
  if opacity == high(uint32):
    return pixel
  const full = uint64(high(uint32))
  result = 0
  # The snapshot already has premultiplied colors, so all four channels scale together.
  for shift in [0, 8, 16, 24]:
    let channel = uint64((pixel shr shift) and 255)
    let scaled = (channel * uint64(opacity) + full div 2) div full
    result = result or (uint32(scaled) shl shift)

func physicalBounds(geometry: OutputGeometry, layer: Layer, x, y: int64): Rect =
  let (width, height) = layer.surfaceDimensions()
  geometry.physicalRect(Rect(x: x, y: y, width: width, height: height))

func sampleWideAxis(
    position, size, sourceStart, sourceSize, reverse: int64, sourcePixels: int
): int =
  # A very large viewport can exceed the range of the fixed-point products below.
  let ratio = (float64(position) + 0.5) / float64(size)
  let sample = (float64(sourceStart) + ratio * float64(sourceSize)) / float64(FixedUnit)
  let pixel = int(sample)
  let adjust = int(reverse != 0 and sample == float64(pixel))
  clamp(pixel - adjust, 0, sourcePixels - 1)

proc draw(
    destination: var ShmFrame,
    layer: Layer,
    frame: ShmFrame,
    bounds: Rect,
    scaledOutput: bool,
) =
  let (originX, originY, width, height) =
    (bounds.x, bounds.y, bounds.width, bounds.height)
  let left = max(0'i64, originX)
  let top = max(0'i64, originY)
  let right = min(int64(destination.width), originX + int64(width))
  let bottom = min(int64(destination.height), originY + int64(height))
  if left >= right or top >= bottom:
    return

  let pixels = frame.packedPixels()
  if pixels.len == 0:
    return

  # Apply the client's transform to look up the buffer pixel for each screen
  # position. Keeping the original snapshot also allows transform-only commits.
  let stride = frame.width
  let lastRow = (frame.height - 1) * stride
  let (start, columnStep, rowStep) =
    case layer.transform
    of 1:
      (lastRow, -stride, 1)
    of 2:
      (lastRow + stride - 1, -1, -stride)
    of 3:
      (stride - 1, stride, -1)
    of 4:
      (stride - 1, -1, stride)
    of 5:
      (0, stride, 1)
    of 6:
      (lastRow, 1, -stride)
    of 7:
      (lastRow + stride - 1, -stride, -1)
    else:
      (0, 1, stride)
  if scaledOutput or layer.viewport.width > 0 or layer.viewport.source.width > 0:
    let (sourceWidth, sourceHeight) =
      transformedDimensions(frame.width, frame.height, layer.transform)
    let source = layer.sourcePixels(sourceWidth, sourceHeight)
    # Map output pixel centers to the nearest texel of the transformed source.
    let xDivisor = 2 * int64(width) * FixedUnit
    let yDivisor = 2 * int64(height) * FixedUnit
    # GLES nearest sampling breaks ties toward the higher buffer index, including
    # when a transformed axis runs in reverse.
    let xBias = int64(columnStep < 0)
    let yBias = int64(rowStep < 0)
    let wideX = width > high(int32)
    let wideY = height > high(int32)
    let xFirst =
      if wideX:
        0'i64
      else:
        source.x * (2 * width) + (2 * (left - originX) + 1) * source.width - xBias
    var ySample =
      if wideY:
        0'i64
      else:
        source.y * (2 * height) + (2 * (top - originY) + 1) * source.height - yBias
    for y in int(top) ..< int(bottom):
      var outputIndex = y * destination.width + int(left)
      let row =
        if wideY:
          sampleWideAxis(
            int64(y) - originY, height, source.y, source.height, yBias, sourceHeight
          )
        else:
          int(ySample div yDivisor)
      let inputRow = start + row * rowStep
      var xSample = xFirst
      for x in int(left) ..< int(right):
        let column =
          if wideX:
            sampleWideAxis(
              int64(x) - originX, width, source.x, source.width, xBias, sourceWidth
            )
          else:
            int(xSample div xDivisor)
        let inputIndex = inputRow + column * columnStep
        destination.pixels[outputIndex] = over(
          applyOpacity(pixels[inputIndex], layer.opacity),
          destination.pixels[outputIndex],
        )
        inc outputIndex
        xSample += 2 * source.width
      ySample += 2 * source.height
    return

  let dx = columnStep * int(layer.scale)
  let dy = rowStep * int(layer.scale)
  let startColumn = int(left - originX) * dx
  for y in int(top) ..< int(bottom):
    var outputIndex = y * destination.width + int(left)
    var inputIndex = start + startColumn + int(int64(y) - originY) * dy
    for x in int(left) ..< int(right):
      destination.pixels[outputIndex] = over(
        applyOpacity(pixels[inputIndex], layer.opacity), destination.pixels[outputIndex]
      )
      inc outputIndex
      inputIndex += dx

proc drawLayer(
    scene: Scene,
    destination: var ShmFrame,
    layer: Layer,
    bounds: Rect,
    geometry: OutputGeometry,
) {.lameRaises.} =
  let scaled = geometry.scale != OutputScaleUnit
  if layer.image == nil:
    destination.draw(layer, layer.frame, bounds, scaled)
  else:
    let frame = scene.renderer.readFrame(layer.image)
    destination.draw(layer, frame, bounds, scaled)

func physicalBounds(output: DisplayOutput, layer: Layer, x, y: int64): Rect =
  output.geometry.physicalBounds(layer, x - output.x, y - output.y)

proc compose*(
    scene: Scene, output: DisplayOutput, includeCursor = false
): ShmFrame {.lameRaises.} =
  let geometry = output.geometry
  let width = int(geometry.modeWidth)
  let height = int(geometry.modeHeight)
  result =
    ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
  let (_, opaque) = scene.compositionStart(output)
  if opaque:
    for i in 0 ..< result.pixels.len:
      result.pixels[i] = 0xff00_0000'u32
  for layer in scene.compositionLayers(output):
    if layer.opacity != 0:
      scene.drawLayer(
        result, layer, output.physicalBounds(layer, layer.x, layer.y), geometry
      )
  let cursor = scene.cursorLayer
  if includeCursor and scene.showsCursor(output) and cursor != nil and
      cursor.opacity != 0:
    let (x, y) = scene.cursorPosition()
    scene.drawLayer(result, cursor, output.physicalBounds(cursor, x, y), geometry)

proc composeScreenshot*(
    scene: Scene, output: DisplayOutput, area: Rect, window: Layer
): ShmFrame {.lameRaises.} =
  let width = int(area.width)
  let height = int(area.height)
  result =
    ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
  if window == nil:
    for i in 0 ..< result.pixels.len:
      result.pixels[i] = 0xff00_0000'u32
  # Match the scene's stacking order. For an isolated window include its own
  # popups and subsurfaces inside the selected window geometry.
  for layer in scene.compositionLayers(output):
    if layer.opacity == 0 or (window != nil and layer.rootLayer() != window):
      continue
    var bounds = output.physicalBounds(layer, layer.x, layer.y)
    if bounds.x < area.x + area.width and bounds.y < area.y + area.height and
        bounds.x + bounds.width > area.x and bounds.y + bounds.height > area.y:
      bounds.x -= area.x
      bounds.y -= area.y
      scene.drawLayer(result, layer, bounds, output.geometry)

proc composeCursor*(scene: Scene, output: DisplayOutput): CursorOverlay {.lameRaises.} =
  let layer = scene.cursorLayer
  if layer == nil or not scene.showsCursor(output):
    return CursorOverlay()
  let (x, y) = scene.cursorPosition()
  let geometry = output.geometry
  var bounds = output.physicalBounds(layer, x, y)
  let left = max(0'i64, bounds.x)
  let top = max(0'i64, bounds.y)
  let right = min(int64(geometry.modeWidth), bounds.x + bounds.width)
  let bottom = min(int64(geometry.modeHeight), bounds.y + bounds.height)
  if left >= right or top >= bottom:
    return CursorOverlay()
  let clippedWidth = int(right - left)
  let clippedHeight = int(bottom - top)
  result = CursorOverlay(
    x: int32(left),
    y: int32(top),
    frame: ShmFrame(
      width: clippedWidth,
      height: clippedHeight,
      pixels: newSeq[uint32](clippedWidth * clippedHeight),
    ),
  )
  bounds.x -= left
  bounds.y -= top
  scene.drawLayer(result.frame, layer, bounds, geometry)

proc drawTexture(scene: Scene, output: DisplayOutput, layer: Layer, x, y: int64) =
  if layer.image != nil and layer.opacity != 0:
    let bounds = output.physicalBounds(layer, x, y)
    if bounds.width <= 0 or bounds.height <= 0:
      return
    var source = TextureRegion()
    if output.geometry.scale != OutputScaleUnit or layer.viewport.width > 0 or
        layer.viewport.source.width > 0:
      let (bufferWidth, bufferHeight) = layer.bufferDimensions()
      let (sourceWidth, sourceHeight) =
        transformedDimensions(bufferWidth, bufferHeight, layer.transform)
      let pixels = layer.sourcePixels(sourceWidth, sourceHeight)
      let fixedWidth = float64(sourceWidth * FixedUnit)
      let fixedHeight = float64(sourceHeight * FixedUnit)
      source = TextureRegion(
        x: float64(pixels.x) / fixedWidth,
        y: float64(pixels.y) / fixedHeight,
        width: float64(pixels.width) / fixedWidth,
        height: float64(pixels.height) / fixedHeight,
      )
    scene.renderer.drawImage(
      layer.image, bounds.x, bounds.y, bounds.width, bounds.height, layer.scale,
      layer.transform, source, layer.opacity,
    )

proc drawCursorTexture*(scene: Scene, output: DisplayOutput) =
  if scene.showsCursor(output) and scene.cursorLayer != nil:
    let (x, y) = scene.cursorPosition()
    scene.drawTexture(output, scene.cursorLayer, x, y)

proc drawTextures*(scene: Scene, output: DisplayOutput, includeCursor = true) =
  for layer in scene.compositionLayers(output):
    scene.drawTexture(output, layer, layer.x, layer.y)
  if includeCursor:
    scene.drawCursorTexture(output)
