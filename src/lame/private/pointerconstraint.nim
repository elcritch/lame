## Pointer constraint state and clipping in output coordinates.

when defined(nimony):
  {.feature: "lenientnils".}

import ../wire
import ./[scene, xdgshell]

type
  PointerLocation* = tuple[x, y: WireFixed]

  ConstraintState* = object
    region*: InputRegion
    hasHint*: bool
    hint*: PointerLocation

  PointerConstraint* = ref object
    clientId*: uint64
    id*: uint32
    locked*, persistent*, defunct*: bool
    pending*, committed*: ConstraintState
    layer*: Layer

func pointerBounds(scene: Scene, layer: Layer): Rect =
  let (width, height) = layer.surfaceDimensions()
  intersect(
    Rect(x: layer.x, y: layer.y, width: width, height: height),
    Rect(width: scene.width, height: scene.height),
  )

func acceptsPoint(constraint: PointerConstraint, layer: Layer, x, y: int64): bool =
  let localX = (x shr 8) - layer.originX
  let localY = (y shr 8) - layer.originY
  constraint.committed.region.accepts(localX, localY) and
    layer.inputRegion.accepts(localX, localY)

func acceptsPoint*(
    constraint: PointerConstraint, scene: Scene, layer: Layer, point: PointerLocation
): bool =
  let bounds = scene.pointerBounds(layer)
  let x = int64(int32(point.x))
  let y = int64(int32(point.y))
  let pixelX = x shr 8
  let pixelY = y shr 8
  pixelX >= bounds.x and pixelX < bounds.x + bounds.width and pixelY >= bounds.y and
    pixelY < bounds.y + bounds.height and constraint.acceptsPoint(layer, x, y)

func clipAxis(
    constraint: PointerConstraint,
    layer: Layer,
    current, other, requested, low, high: int64,
    vertical: bool,
): int64 =
  if high <= low or current < low * 256 or current >= high * 256:
    return current
  result = clamp(requested, low * 256, high * 256 - 1)
  if result == current:
    return

  let forward = result > current
  let origin = if vertical: layer.originY else: layer.originX
  let across = (other shr 8) - (if vertical: layer.originX else: layer.originY)
  # Region membership can change only at one of its rectangle edges. Stop at
  # the nearest disallowed edge, including when both endpoints are in the region.
  for region in [constraint.committed.region, layer.inputRegion]:
    if region != nil:
      for i in 0 ..< region.operations.len:
        let rect = region.operations[i].bounds
        let acrossStart = if vertical: rect.x else: rect.y
        let acrossLength = if vertical: rect.width else: rect.height
        if across >= acrossStart and across < acrossStart + acrossLength:
          let start = origin + (if vertical: rect.y else: rect.x)
          let length = if vertical: rect.height else: rect.width
          for edge in [start, start + length]:
            if edge >= low and edge <= high:
              let boundary = edge * 256 - int64(not forward)
              if (forward and boundary > current and boundary <= result) or
                  (not forward and boundary < current and boundary >= result):
                let inside =
                  if vertical:
                    constraint.acceptsPoint(layer, other, boundary)
                  else:
                    constraint.acceptsPoint(layer, boundary, other)
                if not inside:
                  result =
                    if forward:
                      boundary - 1
                    else:
                      boundary + 1

func constrainMotion*(
    constraint: PointerConstraint, scene: Scene, current, requested: PointerLocation
): PointerLocation =
  if constraint.locked:
    return current
  let layer = constraint.layer
  let bounds = scene.pointerBounds(layer)
  let oldX = int64(int32(current.x))
  let oldY = int64(int32(current.y))
  let x = constraint.clipAxis(
    layer,
    oldX,
    oldY,
    int64(int32(requested.x)),
    bounds.x,
    bounds.x + bounds.width,
    vertical = false,
  )
  let y = constraint.clipAxis(
    layer,
    oldY,
    x,
    int64(int32(requested.y)),
    bounds.y,
    bounds.y + bounds.height,
    vertical = true,
  )
  (WireFixed(int32(x)), WireFixed(int32(y)))

func hintLocation*(
    constraint: PointerConstraint, scene: Scene, current: PointerLocation
): PointerLocation =
  let state = constraint.committed
  let layer = constraint.layer
  if constraint.locked and state.hasHint and layer.visible():
    let x =
      int64(int32(state.hint.x)) +
      clamp(layer.originX, -16_777_216'i64, 16_777_216'i64) * 256
    let y =
      int64(int32(state.hint.y)) +
      clamp(layer.originY, -16_777_216'i64, 16_777_216'i64) * 256
    if x in 0 .. int64(high(int32)) and y in 0 .. int64(high(int32)):
      let point = (WireFixed(int32(x)), WireFixed(int32(y)))
      if scene.hitTest(point[0], point[1]) == layer and scene.modalTarget(layer) == nil:
        return point
  current
