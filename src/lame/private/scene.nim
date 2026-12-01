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
    group: uint64
    x*, y*: int64
    frame: ShmFrame
    identity*: SurfaceIdentity
    originX*, originY*: int64
    inputRegion*: InputRegion
    mapped*: bool

  Scene* = ref object
    width*, height*: int32
    nextGroup: uint64
    bytes: int
    layers: seq[Layer]

const maxSceneBytes = 2 * MaxShmFrameBytes

proc setFrame*(
    scene: Scene, current: var Layer, parent: Layer, frame: sink ShmFrame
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
      inc scene.nextGroup
      current = Layer(group: scene.nextGroup)
      scene.layers.add(current)
    else:
      current = Layer(group: parent.group)
      # A popup belongs above its parent group and below later toplevels.
      var index = scene.layers.len
      while index > 0 and scene.layers[index - 1].group > parent.group:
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
