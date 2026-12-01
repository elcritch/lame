## A bounded stack of compositor-owned, premultiplied surface snapshots.

when defined(nimony):
  {.feature: "lenientnils".}
  import std/[assertions, sequtils]

import ../shm
import ../wire
import ./xdgshell
when not defined(nimony):
  import ./errors
include ./errorpragmas

type
  InputRegionOp* = object
    bounds*: Rect
    add*: bool

  InputRegion* = ref object
    operations*: seq[InputRegionOp]

  SurfaceIdentity* = ref object
    clientId*: uint64
    surfaceId*: uint32
    alive*: bool

  Layer* = ref object
    toplevel: Layer
    x*, y*: int64
    frame: ShmFrame
    identity*: SurfaceIdentity
    originX*, originY*: int64
    bounds*: Rect
    positionGeneration*: uint32
    inputRegion*: InputRegion
    mapped*: bool

  Scene* = ref object
    width*, height*: int32
    refreshMilliHz*: int32 = 60_000
    manageWindows*: bool
    nextWindow: int
    bytes: int
    layers: seq[Layer]

const maxSceneBytes = 2 * MaxShmFrameBytes

func rootLayer*(layer: Layer): Layer =
  if layer != nil and layer.toplevel != nil: layer.toplevel else: layer

proc setFrame*(
    scene: Scene,
    current: var Layer,
    parent: Layer,
    frame: sink ShmFrame,
    popupX = 0'i64,
    popupY = 0'i64,
): bool =
  let previousBytes =
    if current == nil:
      0
    else:
      current.frame.pixels.len * sizeof(uint32)
  let frameBytes = frame.pixels.len * sizeof(uint32)
  let retainedBytes = scene.bytes - previousBytes
  if frameBytes > maxSceneBytes - retainedBytes:
    return false

  if current == nil:
    if parent == nil:
      current = Layer()
      if scene.manageWindows:
        current.bounds.x =
          min(int64(scene.nextWindow * 48), max(0'i64, int64(scene.width) - 48))
        current.bounds.y =
          min(int64(scene.nextWindow * 32), max(0'i64, int64(scene.height) - 32))
        scene.nextWindow = (scene.nextWindow + 1) mod 8
      scene.layers.add(current)
    else:
      current = Layer(
        toplevel: parent.rootLayer(),
        bounds: Rect(x: parent.bounds.x + popupX, y: parent.bounds.y + popupY),
      )
      # A popup belongs above its parent group and below later toplevels.
      var index = scene.layers.len
      while index > 0 and scene.layers[index - 1].rootLayer() != current.toplevel:
        dec index
      when defined(nimony):
        assert index >= 0
        scene.layers.insert([current], index)
      else:
        scene.layers.insert(current, index)
  current.frame = frame
  current.mapped = true
  scene.bytes = retainedBytes + frameBytes
  true

proc raiseWindow*(scene: Scene, layer: Layer) =
  let root = layer.rootLayer()
  if scene.layers.len == 0 or scene.layers[scene.layers.high].rootLayer() == root:
    return
  var ordered: seq[Layer] = @[]
  for i in 0 ..< scene.layers.len:
    if scene.layers[i].rootLayer() != root:
      ordered.add(scene.layers[i])
  for i in 0 ..< scene.layers.len:
    if scene.layers[i].rootLayer() == root:
      ordered.add(scene.layers[i])
  scene.layers = ordered

proc moveWindow*(scene: Scene, root: Layer, x, y: int64) =
  let dx = x - root.bounds.x
  let dy = y - root.bounds.y
  for i in 0 ..< scene.layers.len:
    let layer = scene.layers[i]
    if layer.rootLayer() == root:
      layer.bounds.x += dx
      layer.bounds.y += dy
      layer.x += dx
      layer.y += dy
      layer.originX += dx
      layer.originY += dy

proc positionWindow*(scene: Scene, root: Layer, x, y: int64) =
  let visibleX = min(32'i64, min(root.bounds.width, int64(scene.width)))
  let visibleY = min(24'i64, min(root.bounds.height, int64(scene.height)))
  let left = clamp(x, visibleX - root.bounds.width, int64(scene.width) - visibleX)
  let top = clamp(y, 0'i64, int64(scene.height) - visibleY)
  if left != root.bounds.x or top != root.bounds.y:
    scene.moveWindow(root, left, top)

proc setMode*(scene: Scene, width, height, refreshMilliHz: int32) =
  let resized = width != scene.width or height != scene.height
  scene.width = width
  scene.height = height
  scene.refreshMilliHz = refreshMilliHz
  if resized and scene.manageWindows:
    for i in 0 ..< scene.layers.len:
      let layer = scene.layers[i]
      if layer.toplevel == nil:
        scene.positionWindow(layer, layer.bounds.x, layer.bounds.y)

proc remove*(scene: Scene, layer: var Layer) =
  if layer != nil:
    for i in 0 ..< scene.layers.len:
      if scene.layers[i] == layer:
        scene.bytes -= layer.frame.pixels.len * sizeof(uint32)
        scene.layers.delete(i)
        break
    layer.mapped = false
    layer.frame = ShmFrame()
    layer = nil

func accepts(region: InputRegion, x, y: int64): bool =
  if region == nil:
    return true
  for i in countdown(region.operations.high, 0):
    let bounds = region.operations[i].bounds
    if x >= bounds.x and y >= bounds.y and x < bounds.x + bounds.width and
        y < bounds.y + bounds.height:
      return region.operations[i].add
  false

func hitTest*(scene: Scene, x, y: WireFixed): Layer =
  let pixelX = int64(int32(x)) shr 8
  let pixelY = int64(int32(y)) shr 8
  if pixelX < 0 or pixelY < 0 or pixelX >= scene.width or pixelY >= scene.height:
    return nil
  for i in countdown(scene.layers.high, 0):
    let layer = scene.layers[i]
    if pixelX >= layer.x and pixelY >= layer.y and pixelX < layer.x + layer.frame.width and
        pixelY < layer.y + layer.frame.height and
        layer.inputRegion.accepts(pixelX - layer.originX, pixelY - layer.originY):
      return layer
  nil

func topLayer*(scene: Scene): Layer =
  if scene.layers.len > 0:
    return scene.layers[scene.layers.high]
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

proc draw(destination: var ShmFrame, layer: Layer) =
  let left = max(0'i64, layer.x)
  let top = max(0'i64, layer.y)
  let right = min(int64(destination.width), layer.x + int64(layer.frame.width))
  let bottom = min(int64(destination.height), layer.y + int64(layer.frame.height))
  if left >= right or top >= bottom:
    return

  for y in int(top) ..< int(bottom):
    var outputIndex = y * destination.width + int(left)
    var inputIndex = int(int64(y) - layer.y) * layer.frame.width + int(left - layer.x)
    for x in int(left) ..< int(right):
      destination.pixels[outputIndex] =
        over(layer.frame.pixels[inputIndex], destination.pixels[outputIndex])
      inc outputIndex
      inc inputIndex

proc compose*(scene: Scene): ShmFrame {.lameRaises.} =
  let width = int(scene.width)
  let height = int(scene.height)
  result =
    ShmFrame(width: width, height: height, pixels: newSeq[uint32](width * height))
  for i in 0 ..< scene.layers.len:
    result.draw(scene.layers[i])
