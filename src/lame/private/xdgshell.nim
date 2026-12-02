## xdg-shell configure state, mapping, and popup geometry.

type
  Rect* = object
    x*, y*, width*, height*: int64

  MappingPhase = enum
    awaitingCommit
    awaitingAck
    readyToMap
    mapped

  WindowMode* = enum
    windowed
    maximized
    fullscreen

  WindowConfigure* = object
    width*, height*: int32
    mode*: WindowMode
    resizing*, activated*: bool
    acknowledged*, place*: bool
    x*, y*: int64
    anchorRight*, anchorBottom*: bool
    right*, bottom*: int64
    positionGeneration*: uint32
    outputId*: uint32
    popupBounds*: Rect

  Configure = object
    serial: uint32
    window: WindowConfigure

  XdgMapping* = object
    phase: MappingPhase
    pending: seq[Configure]
    acknowledged: Configure

const
  XdgRole* = 0'u32
  XdgDefunctSurfaces* = 1'u32
  XdgInvalidSurfaceState* = 4'u32
  XdgNotConstructed* = 1'u32
  XdgAlreadyConstructed* = 2'u32
  XdgUnconfiguredBuffer* = 3'u32
  XdgInvalidSerial* = 4'u32
  XdgInvalidSize* = 5'u32
  XdgDefunctRole* = 6'u32
  XdgInvalidResizeEdge* = 0'u32
  XdgInvalidToplevelParent* = 1'u32
  XdgInvalidToplevelSize* = 2'u32
  XdgStateMaximized* = 1'u32
  XdgStateFullscreen* = 2'u32
  XdgStateResizing* = 3'u32
  XdgStateActivated* = 4'u32
  XdgStateSuspended* = 9'u32
  MaxPendingConfigures* = 256

func needsConfigure*(mapping: XdgMapping): bool {.inline.} =
  mapping.phase == awaitingCommit

func canAttach*(mapping: XdgMapping): bool {.inline.} =
  mapping.phase in {readyToMap, mapped}

func isMapped*(mapping: XdgMapping): bool {.inline.} =
  mapping.phase == mapped

func canConfigure*(mapping: XdgMapping): bool =
  mapping.pending.len < MaxPendingConfigures

proc sentConfigure*(
    mapping: var XdgMapping, serial: uint32, window = WindowConfigure()
) =
  mapping.pending.add(Configure(serial: serial, window: window))
  if mapping.phase == awaitingCommit:
    mapping.phase = awaitingAck

proc acknowledge*(mapping: var XdgMapping, serial: uint32): bool =
  for i in 0 ..< mapping.pending.len:
    if mapping.pending[i].serial == serial:
      mapping.acknowledged = mapping.pending[i]
      mapping.acknowledged.window.acknowledged = true
      for j in i + 1 ..< mapping.pending.len:
        mapping.pending[j - i - 1] = mapping.pending[j]
      mapping.pending.setLen(mapping.pending.len - i - 1)
      if mapping.phase == awaitingAck:
        mapping.phase = readyToMap
      return true
  false

func upcomingConfigure*(mapping: XdgMapping, serial: uint32): WindowConfigure =
  if serial != 0:
    if mapping.acknowledged.serial == serial:
      return mapping.acknowledged.window
    for i in 0 ..< mapping.pending.len:
      if mapping.pending[i].serial == serial:
        return mapping.pending[i].window
  WindowConfigure()

proc takeConfigure*(mapping: var XdgMapping): WindowConfigure =
  result = mapping.acknowledged.window
  mapping.acknowledged = Configure()

proc commitBuffer*(mapping: var XdgMapping, hasBuffer: bool) =
  if hasBuffer:
    mapping.phase = mapped
  elif mapping.isMapped:
    mapping = XdgMapping()

func intersect*(a, b: Rect): Rect =
  let x = max(a.x, b.x)
  let y = max(a.y, b.y)
  Rect(
    x: x,
    y: y,
    width: max(0'i64, min(a.x + a.width, b.x + b.width) - x),
    height: max(0'i64, min(a.y + a.height, b.y + b.height) - y),
  )

type XdgPositioner* = object
  width*, height*: int64
  anchorRect*: Rect
  anchor*, gravity*, adjustments*: uint32
  offsetX*, offsetY*: int64
  reactive*: bool
  parentWidth*, parentHeight*: int64
  parentSerial*: uint32

const
  XdgNotTopmostPopup* = 2'u32
  XdgInvalidPopupParent* = 3'u32
  XdgInvalidPositioner* = 5'u32
  horizontal = [0'i64, 0, 0, -1, 1, -1, -1, 1, 1]
  vertical = [0'i64, -1, 1, 0, 0, -1, 1, -1, 1]

func complete*(rules: XdgPositioner): bool =
  rules.width > 0 and rules.height > 0 and rules.anchorRect.width > 0 and
    rules.anchorRect.height > 0

func anchorFits*(rules: XdgPositioner, parent: Rect): bool =
  let anchor = rules.anchorRect
  anchor.x >= 0 and anchor.y >= 0 and anchor.x + anchor.width <= parent.width and
    anchor.y + anchor.height <= parent.height

func clampAnchor*(rules: var XdgPositioner, parent: Rect) =
  let anchor = rules.anchorRect
  let x = clamp(anchor.x, 0'i64, parent.width - 1)
  let y = clamp(anchor.y, 0'i64, parent.height - 1)
  rules.anchorRect = Rect(
    x: x,
    y: y,
    width: clamp(anchor.x + anchor.width - x, 1'i64, parent.width - x),
    height: clamp(anchor.y + anchor.height - y, 1'i64, parent.height - y),
  )

func anchored(start, size, direction: int64): int64 =
  start + (direction + 1) * size div 2

func positionAxis(
    start, length, anchor, gravity, offset, size, parent, outputSize: int64,
    canFlip, canSlide, canResize: bool,
): tuple[start, size: int64] =
  let original = anchored(start, length, anchor) - anchored(0, size, -gravity) + offset
  let low = -parent
  let high = outputSize - parent
  result = (original, size)
  if original >= low and original + size <= high:
    return

  if canFlip:
    let flipped = anchored(start, length, -anchor) - anchored(0, size, gravity) + offset
    if flipped >= low and flipped + size <= high:
      return (flipped, size)
  if canSlide:
    if size <= outputSize:
      result.start = clamp(result.start, low, high - size)
    else:
      result.start = clamp(result.start, high - size, low)
  if canResize:
    let startInside = max(result.start, low)
    let endInside = min(result.start + size, high)
    if startInside < endInside:
      result = (startInside, endInside - startInside)

func placePopup*(
    rules: XdgPositioner, parentX, parentY: int64, width, height: int32
): Rect =
  let rect = rules.anchorRect
  let flags = rules.adjustments
  let x = positionAxis(
    rect.x,
    rect.width,
    horizontal[int(rules.anchor)],
    horizontal[int(rules.gravity)],
    rules.offsetX,
    rules.width,
    parentX,
    int64(width),
    (flags and 4) != 0,
    (flags and 1) != 0,
    (flags and 16) != 0,
  )
  let y = positionAxis(
    rect.y,
    rect.height,
    vertical[int(rules.anchor)],
    vertical[int(rules.gravity)],
    rules.offsetY,
    rules.height,
    parentY,
    int64(height),
    (flags and 8) != 0,
    (flags and 2) != 0,
    (flags and 32) != 0,
  )
  Rect(x: x.start, y: y.start, width: x.size, height: y.size)

func adjacent*(popup, parent: Rect): bool =
  let xOverlap = min(popup.x + popup.width, parent.width) - max(popup.x, 0)
  let yOverlap = min(popup.y + popup.height, parent.height) - max(popup.y, 0)
  (xOverlap > 0 and yOverlap >= 0) or (yOverlap > 0 and xOverlap >= 0)

func constrainPopup*(rules: XdgPositioner, parent: Rect, width, height: int32): Rect =
  result = rules.placePopup(parent.x, parent.y, width, height)
  if rules.adjustments != 0 and not result.adjacent(parent):
    # A slide or crop can pull the popup away from an offscreen parent.
    # Preserve the client's placement when confinement would detach it.
    var unchanged = rules
    unchanged.adjustments = 0
    result = unchanged.placePopup(parent.x, parent.y, width, height)
