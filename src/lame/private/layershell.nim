## Geometry and stacking for wlr-layer-shell surfaces on one logical output.

import ./xdgshell

type
  LayerBand* = enum
    backgroundBand
    bottomBand
    windowBand
    topBand
    overlayBand
    inputPopupBand

  LayerKeyboard* = enum
    keyboardNone
    keyboardExclusive
    keyboardOnDemand

  LayerMargins* = object
    top*, right*, bottom*, left*: int32

  LayerShellState* = object
    band*: LayerBand
    keyboard*: LayerKeyboard
    width*, height*, anchor*, exclusiveEdge*: uint32
    exclusiveZone*: int32
    margins*: LayerMargins

  LayerPlacement* = object
    bounds*: Rect
    configureWidth*, configureHeight*: uint32

const
  AnchorTop* = 1'u32
  AnchorBottom* = 2'u32
  AnchorLeft* = 4'u32
  AnchorRight* = 8'u32
  AnchorVertical* = AnchorTop or AnchorBottom
  AnchorHorizontal* = AnchorLeft or AnchorRight
  AnchorMask* = AnchorVertical or AnchorHorizontal
  LayerRoleError* = 0'u32
  LayerInvalidBand* = 1'u32
  LayerAlreadyConstructed* = 2'u32
  LayerInvalidSurface* = 0'u32
  LayerInvalidSize* = 1'u32
  LayerInvalidAnchor* = 2'u32
  LayerInvalidKeyboard* = 3'u32
  LayerInvalidEdge* = 4'u32

func toBand*(value: uint32): LayerBand =
  # The wire order leaves the compositor's ordinary windows between bottom and top.
  case value
  of 0: backgroundBand
  of 1: bottomBand
  of 2: topBand
  else: overlayBand

func validSize*(state: LayerShellState): bool =
  (state.width > 0 or (state.anchor and AnchorHorizontal) == AnchorHorizontal) and
    (state.height > 0 or (state.anchor and AnchorVertical) == AnchorVertical)

func reservationEdge*(state: LayerShellState): uint32 =
  if state.exclusiveZone <= 0:
    return 0
  if state.exclusiveEdge != 0:
    return state.exclusiveEdge
  case state.anchor
  of AnchorTop, AnchorTop or AnchorHorizontal: AnchorTop
  of AnchorBottom, AnchorBottom or AnchorHorizontal: AnchorBottom
  of AnchorLeft, AnchorLeft or AnchorVertical: AnchorLeft
  of AnchorRight, AnchorRight or AnchorVertical: AnchorRight
  else: 0

proc reserve*(available: var Rect, state: LayerShellState, edge: uint32) =
  let zone = int64(state.exclusiveZone)
  case edge
  of AnchorTop:
    let amount = clamp(zone + state.margins.top, 0'i64, available.height)
    available.y += amount
    available.height -= amount
  of AnchorBottom:
    available.height -= clamp(zone + state.margins.bottom, 0'i64, available.height)
  of AnchorLeft:
    let amount = clamp(zone + state.margins.left, 0'i64, available.width)
    available.x += amount
    available.width -= amount
  of AnchorRight:
    available.width -= clamp(zone + state.margins.right, 0'i64, available.width)
  else:
    discard

func placeAxis(
    start, span, actual: int64,
    requested: uint32,
    marginStart, marginEnd: int32,
    startAnchored, endAnchored: bool,
): tuple[origin, size: int64, configured: uint32] =
  let first =
    if startAnchored:
      int64(marginStart)
    else:
      0'i64
  let last =
    if endAnchored:
      int64(marginEnd)
    else:
      0'i64
  let innerSpan = span - first - last
  let hint =
    if requested == 0:
      uint32(clamp(innerSpan, 0'i64, int64(high(uint32))))
    else:
      requested
  let size =
    if actual > 0:
      actual
    else:
      int64(hint)
  let origin =
    if startAnchored and not endAnchored:
      start + first
    elif endAnchored and not startAnchored:
      start + span - last - size
    else:
      start + first + (innerSpan - size) div 2
  (origin, size, hint)

func placeLayer*(
    state: LayerShellState, area: Rect, actualWidth, actualHeight: int64
): LayerPlacement =
  let (x, width, configuredWidth) = placeAxis(
    area.x,
    area.width,
    actualWidth,
    state.width,
    state.margins.left,
    state.margins.right,
    (state.anchor and AnchorLeft) != 0,
    (state.anchor and AnchorRight) != 0,
  )
  let (y, height, configuredHeight) = placeAxis(
    area.y,
    area.height,
    actualHeight,
    state.height,
    state.margins.top,
    state.margins.bottom,
    (state.anchor and AnchorTop) != 0,
    (state.anchor and AnchorBottom) != 0,
  )
  LayerPlacement(
    bounds: Rect(x: x, y: y, width: width, height: height),
    configureWidth: configuredWidth,
    configureHeight: configuredHeight,
  )
