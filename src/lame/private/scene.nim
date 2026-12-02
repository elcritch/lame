## A bounded stack of compositor-owned, premultiplied surface snapshots.

when defined(nimony):
  {.feature: "lenientnils".}
  import std/[assertions, sequtils]

import ../shm
import ../wire
import ./[layershell, rendering, xdgshell]
include ./errorpragmas

const CursorShapeCount* = 36

type
  CursorImage* = object ## A premultiplied ARGB bitmap and its hotspot in image pixels.
    frame*: ShmFrame
    hotspotX*, hotspotY*: int32

  CursorTheme* = array[CursorShapeCount, CursorImage]

  CursorOverlay* = object ## A cursor bitmap clipped to the logical output.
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

  CursorTexture = object
    layer: Layer
    hotspotX, hotspotY: int32

  DesktopSurface* = ref object
    initialized*: bool
    state*: LayerShellState
    layer*: Layer
    placement*: LayerPlacement

  Scene* = ref object
    desktopDirty*: bool
    desktopSurfaces: seq[DesktopSurface]
    arrangedWorkArea: Rect
    hasWorkArea: bool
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
    width*, height*: int32
    revision*: uint64
    damage: Rect
    refreshMilliHz*: int32 = 60_000
    manageWindows*, enableIdleInhibit*, idleNotificationsEnabled*: bool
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

func outputBounds(scene: Scene): Rect =
  Rect(width: scene.width, height: scene.height)

proc addDamage*(bounds: var Rect, damage: Rect) =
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

proc markChanged*(scene: Scene) =
  inc scene.revision
  scene.damage = scene.outputBounds()

proc takeDamage*(scene: Scene): Rect =
  result = scene.damage
  scene.damage = Rect()

func rootLayer*(layer: Layer): Layer =
  if layer != nil and layer.toplevel != nil: layer.toplevel else: layer

func visible*(layer: Layer): bool =
  if layer == nil or not layer.mapped:
    return false
  var window = layer.rootLayer()
  while window != nil:
    if window.minimized:
      return false
    window = window.transientFor
  true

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
  let visible = intersect(dirty, scene.outputBounds())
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

func workArea*(scene: Scene): Rect =
  if scene.hasWorkArea:
    scene.arrangedWorkArea
  else:
    scene.outputBounds()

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
      if scene.manageWindows and band == windowBand:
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
  if group == nil or group.band != windowBand:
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
  let area = scene.workArea()
  let visibleX = min(32'i64, min(root.bounds.width, area.width))
  let visibleY = min(24'i64, min(root.bounds.height, area.height))
  let left =
    clamp(x, area.x + visibleX - root.bounds.width, area.x + area.width - visibleX)
  let top = clamp(y, area.y, area.y + area.height - visibleY)
  if left != root.bounds.x or top != root.bounds.y:
    scene.moveWindow(root, left, top)

func canFocusKeyboard*(layer: Layer): bool =
  layer.visible() and
    (layer.rootLayer().band == windowBand or layer.rootLayer().keyboard != keyboardNone)

func exclusiveKeyboardLayer*(scene: Scene): Layer =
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
    let bounds = desktop.placement.bounds
    scene.moveWindow(layer, bounds.x, bounds.y)
    layer.bounds = bounds

proc arrangeDesktop*(scene: Scene): bool =
  scene.desktopDirty = false
  let previous = scene.workArea()
  let output = scene.outputBounds()
  var available = output
  for band in countdown(overlayBand, backgroundBand):
    for i in 0 ..< scene.desktopSurfaces.len:
      let desktop = scene.desktopSurfaces[i]
      if desktop.initialized and desktop.state.band == band and desktop.layer != nil:
        let edge = desktop.state.reservationEdge()
        if edge != 0:
          scene.arrangeDesktopLayer(desktop, available)
          available.reserve(desktop.state, edge)
  for i in 0 ..< scene.desktopSurfaces.len:
    let desktop = scene.desktopSurfaces[i]
    if desktop.initialized and
        (desktop.layer == nil or desktop.state.reservationEdge() == 0):
      let area = if desktop.state.exclusiveZone < 0: output else: available
      scene.arrangeDesktopLayer(desktop, area)
  scene.arrangedWorkArea = available
  scene.hasWorkArea = true
  result = available != previous
  if result and scene.manageWindows:
    for i in 0 ..< scene.layers.len:
      let layer = scene.layers[i]
      if layer == layer.rootLayer() and layer.band == windowBand and
          layer.windowMode == windowed:
        scene.positionWindow(layer, layer.bounds.x, layer.bounds.y)

proc setModal*(scene: Scene, layer: Layer, modal: bool) =
  if layer != nil and layer.mapped and layer.modal != modal:
    layer.modal = modal
    scene.modalSurfaces += (if modal: 1 else: -1)

func modalTarget*(scene: Scene, layer: Layer): Layer =
  let root = layer.rootLayer()
  if root != nil and scene.modalSurfaces != 0:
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
        scene.modalTarget(layer) == nil:
      if first == nil:
        first = layer
      if found:
        return layer
      found = layer == root
  first

proc setMode*(scene: Scene, width, height, refreshMilliHz: int32) =
  let resized = width != scene.width or height != scene.height
  if resized and not scene.hasWorkArea:
    scene.arrangedWorkArea = scene.outputBounds()
    scene.hasWorkArea = true
  scene.width = width
  scene.height = height
  scene.refreshMilliHz = refreshMilliHz
  if resized:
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
  if scene.cursorVisible and layer != nil and layer.opacity != 0:
    let (x, y) = scene.cursorPosition()
    let (width, height) = layer.surfaceDimensions()
    intersect(Rect(x: x, y: y, width: width, height: height), scene.outputBounds())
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

func compositionStart*(scene: Scene): tuple[first: int, opaque: bool] =
  for i in countdown(scene.layers.high, 0):
    let layer = scene.layers[i]
    if layer.visible() and layer == layer.rootLayer() and layer.windowMode == fullscreen:
      var first = i
      while first > 0 and scene.layers[first - 1].rootLayer() == layer:
        dec first
      return (first, true)
  (0, false)

func intersectsOutput(scene: Scene, layer: Layer): bool =
  let (width, height) = layer.surfaceDimensions()
  width > 0 and height > 0 and layer.x < scene.width and layer.y < scene.height and
    layer.x + width > 0 and layer.y + height > 0

iterator presentationLayers*(scene: Scene): Layer =
  let (first, _) = scene.compositionStart()
  for i in first ..< scene.layers.len:
    let layer = scene.layers[i]
    if layer.presentationFeedback.len > 0 and layer.visible() and
        scene.intersectsOutput(layer):
      yield layer
  for i in 0 ..< scene.dragLayers.len:
    let layer = scene.dragLayers[i]
    if layer.presentationFeedback.len > 0 and scene.intersectsOutput(layer):
      yield layer

func inhibitsIdle(scene: Scene, layer: Layer): bool =
  layer.idleInhibition != nil and layer.idleInhibition.count > 0 and layer.visible() and
    scene.intersectsOutput(layer)

func idleInhibited*(scene: Scene): bool =
  if scene.enableIdleInhibit:
    let (first, _) = scene.compositionStart()
    for i in first ..< scene.layers.len:
      if scene.inhibitsIdle(scene.layers[i]):
        return true
    for i in 0 ..< scene.dragLayers.len:
      if scene.inhibitsIdle(scene.dragLayers[i]):
        return true
  false

func hitTest*(scene: Scene, x, y: WireFixed): Layer =
  let pixelX = int64(int32(x)) shr 8
  let pixelY = int64(int32(y)) shr 8
  if pixelX < 0 or pixelY < 0 or pixelX >= scene.width or pixelY >= scene.height:
    return nil
  let (first, _) = scene.compositionStart()
  for i in countdown(scene.layers.high, first):
    let layer = scene.layers[i]
    if not layer.visible():
      continue
    let (width, height) = layer.surfaceDimensions()
    if pixelX >= layer.x and pixelY >= layer.y and pixelX < layer.x + width and
        pixelY < layer.y + height and
        layer.inputRegion.accepts(pixelX - layer.originX, pixelY - layer.originY):
      return layer
  nil

func topLayer*(scene: Scene): Layer =
  for i in countdown(scene.layers.high, 0):
    let layer = scene.layers[i]
    if layer.rootLayer().band == windowBand and layer.visible():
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

proc draw(
    destination: var ShmFrame, layer: Layer, frame: ShmFrame, originX, originY: int64
) =
  let (width, height) = layer.surfaceDimensions()
  let left = max(0'i64, originX)
  let top = max(0'i64, originY)
  let right = min(int64(destination.width), originX + int64(width))
  let bottom = min(int64(destination.height), originY + int64(height))
  if left >= right or top >= bottom:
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
  if layer.viewport.width > 0 or layer.viewport.source.width > 0:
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
    let xFirst =
      source.x * (2 * int64(width)) + (2 * (left - originX) + 1) * source.width - xBias
    var ySample =
      source.y * (2 * int64(height)) + (2 * (top - originY) + 1) * source.height - yBias
    for y in int(top) ..< int(bottom):
      var outputIndex = y * destination.width + int(left)
      let inputRow = start + int(ySample div yDivisor) * rowStep
      var xSample = xFirst
      for x in int(left) ..< int(right):
        let inputIndex = inputRow + int(xSample div xDivisor) * columnStep
        destination.pixels[outputIndex] = over(
          applyOpacity(frame.pixels[inputIndex], layer.opacity),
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
        applyOpacity(frame.pixels[inputIndex], layer.opacity),
        destination.pixels[outputIndex],
      )
      inc outputIndex
      inputIndex += dx

proc compose*(scene: Scene, includeCursor = false): ShmFrame {.lameRaises.} =
  let width = int(scene.width)
  let height = int(scene.height)
  result =
    ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
  let (first, opaque) = scene.compositionStart()
  if opaque:
    for i in 0 ..< result.pixels.len:
      result.pixels[i] = 0xff00_0000'u32
  for i in first ..< scene.layers.len:
    let layer = scene.layers[i]
    if layer.visible() and layer.opacity != 0:
      if layer.image == nil:
        result.draw(layer, layer.frame, layer.x, layer.y)
      else:
        result.draw(layer, scene.renderer.readFrame(layer.image), layer.x, layer.y)
  for i in 0 ..< scene.dragLayers.len:
    let layer = scene.dragLayers[i]
    if layer.opacity != 0:
      if layer.image == nil:
        result.draw(layer, layer.frame, layer.x, layer.y)
      else:
        result.draw(layer, scene.renderer.readFrame(layer.image), layer.x, layer.y)
  let cursor = scene.cursorLayer
  if includeCursor and scene.cursorVisible and cursor != nil and cursor.opacity != 0:
    let (x, y) = scene.cursorPosition()
    if cursor.image == nil:
      result.draw(cursor, cursor.frame, x, y)
    else:
      result.draw(cursor, scene.renderer.readFrame(cursor.image), x, y)

proc composeCursor*(scene: Scene): CursorOverlay {.lameRaises.} =
  let layer = scene.cursorLayer
  if layer == nil or not scene.cursorVisible:
    return CursorOverlay()
  let (x, y) = scene.cursorPosition()
  let (width, height) = layer.surfaceDimensions()
  let left = max(0'i64, x)
  let top = max(0'i64, y)
  let right = min(int64(scene.width), x + width)
  let bottom = min(int64(scene.height), y + height)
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
  if layer.image == nil:
    result.frame.draw(layer, layer.frame, x - left, y - top)
  else:
    result.frame.draw(layer, scene.renderer.readFrame(layer.image), x - left, y - top)

proc drawTexture(renderer: Renderer, layer: Layer, x, y: int64) =
  if layer.image != nil and layer.opacity != 0:
    let (width, height) = layer.surfaceDimensions()
    var source = TextureRegion()
    if layer.viewport.width > 0 or layer.viewport.source.width > 0:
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
    renderer.drawImage(
      layer.image,
      x,
      y,
      int32(width),
      int32(height),
      layer.scale,
      layer.transform,
      source,
      layer.opacity,
    )

proc drawTextures*(scene: Scene) =
  let (first, _) = scene.compositionStart()
  for i in first ..< scene.layers.len:
    let layer = scene.layers[i]
    if layer.visible():
      scene.renderer.drawTexture(layer, layer.x, layer.y)
  for i in 0 ..< scene.dragLayers.len:
    let layer = scene.dragLayers[i]
    scene.renderer.drawTexture(layer, layer.x, layer.y)
  if scene.cursorVisible and scene.cursorLayer != nil:
    let (x, y) = scene.cursorPosition()
    scene.renderer.drawTexture(scene.cursorLayer, x, y)
