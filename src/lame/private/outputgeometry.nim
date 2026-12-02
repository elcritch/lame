## Conversion between an output's logical layout and its physical framebuffer.

when defined(nimony):
  {.feature: "lenientnils".}

import ../wire
import ./xdgshell
when not defined(nimony):
  import ./errors
include ./errorpragmas

const OutputScaleUnit* = 120'u32

type
  OutputId* = uint32

  OutputGeometry* = object
    ## Geometry in pixels and logical units. The scale uses the Wayland denominator 120.
    modeWidth*, modeHeight*, refreshMilliHz*: int32
    logicalWidth*, logicalHeight*: int32
    scale*: uint32

  DisplayOutput* = ref object
    id*: OutputId
    name*, description*: string
    x*, y*: int32
    geometry*: OutputGeometry
    workArea*: Rect
    active*, presentationInFlight*, captureAvailable*: bool
    captureEpoch*, lockFrame*: uint64

func bounds*(output: DisplayOutput): Rect =
  Rect(
    x: output.x,
    y: output.y,
    width: output.geometry.logicalWidth,
    height: output.geometry.logicalHeight,
  )

func logicalDimension(pixels: int32, scale: uint32): int64 =
  max(
    1'i64,
    (int64(pixels) * int64(OutputScaleUnit) + int64(scale div 2)) div int64(scale),
  )

proc initOutputGeometry*(
    width, height, refreshMilliHz: int32, scale: uint32
): OutputGeometry {.lameRaises.} =
  if scale == 0:
    failWire("output scale must be positive")
  let logicalWidth = logicalDimension(width, scale)
  let logicalHeight = logicalDimension(height, scale)
  if logicalWidth > high(int32) or logicalHeight > high(int32):
    failWire("logical output dimensions exceed the Wayland integer range")
  OutputGeometry(
    modeWidth: width,
    modeHeight: height,
    refreshMilliHz: refreshMilliHz,
    logicalWidth: int32(logicalWidth),
    logicalHeight: int32(logicalHeight),
    scale: scale,
  )

func integerScale*(scale: uint32): int32 =
  int32((uint64(scale) + OutputScaleUnit - 1) div OutputScaleUnit)

func integerScale*(geometry: OutputGeometry): int32 =
  integerScale(geometry.scale)

func physicalEdge(edge: int64, physical, logical: int32): int64 =
  # Adjacent surfaces share rounded edges. A full logical output fills the mode,
  # even when the exact fractional quotient of the mode is not an integer.
  let scaled = edge * physical
  if scaled >= 0:
    (scaled + logical div 2) div logical
  else:
    (scaled - logical div 2) div logical

func physicalRect*(geometry: OutputGeometry, bounds: Rect): Rect =
  let left = physicalEdge(bounds.x, geometry.modeWidth, geometry.logicalWidth)
  let top = physicalEdge(bounds.y, geometry.modeHeight, geometry.logicalHeight)
  let right =
    physicalEdge(bounds.x + bounds.width, geometry.modeWidth, geometry.logicalWidth)
  let bottom =
    physicalEdge(bounds.y + bounds.height, geometry.modeHeight, geometry.logicalHeight)
  Rect(x: left, y: top, width: right - left, height: bottom - top)

func clippedEdge(edge: int64, physical, logical: int32, roundUp: bool): int64 =
  let scaled = clamp(edge, 0'i64, int64(logical)) * physical
  (scaled + (if roundUp: logical - 1 else: 0)) div logical

func physicalDamage*(geometry: OutputGeometry, bounds: Rect): Rect =
  ## Converts logical damage to clipped framebuffer pixels, rounding outward.
  let left = clippedEdge(bounds.x, geometry.modeWidth, geometry.logicalWidth, false)
  let top = clippedEdge(bounds.y, geometry.modeHeight, geometry.logicalHeight, false)
  let right = clippedEdge(
    bounds.x + bounds.width, geometry.modeWidth, geometry.logicalWidth, true
  )
  let bottom = clippedEdge(
    bounds.y + bounds.height, geometry.modeHeight, geometry.logicalHeight, true
  )
  Rect(
    x: left, y: top, width: max(0'i64, right - left), height: max(0'i64, bottom - top)
  )

func logicalDelta(delta: int32, physical, logical: int32): WireFixed =
  let value = int64(delta) * logical div physical
  WireFixed(int32(clamp(value, int64(low(int32)), int64(high(int32)))))

func logicalPointer*(geometry: OutputGeometry, x, y: int32): tuple[x, y: WireFixed] =
  ## Converts 24.8 framebuffer coordinates or motion deltas to logical units.
  (
    logicalDelta(x, geometry.modeWidth, geometry.logicalWidth),
    logicalDelta(y, geometry.modeHeight, geometry.logicalHeight),
  )

func physicalCoordinate(coordinate: WireFixed, physical, logical: int32): int32 =
  let value = int64(int32(coordinate)) * physical div logical
  int32(clamp(value, 0'i64, min(int64(high(int32)), int64(physical) * 256 - 1)))

func physicalPointer*(geometry: OutputGeometry, x, y: WireFixed): tuple[x, y: int32] =
  ## Converts a logical pointer position to clamped 24.8 framebuffer coordinates.
  (
    physicalCoordinate(x, geometry.modeWidth, geometry.logicalWidth),
    physicalCoordinate(y, geometry.modeHeight, geometry.logicalHeight),
  )
