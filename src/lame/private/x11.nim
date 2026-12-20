## Same-user X11 core protocol server sharing LAME's scene and event loop.

when defined(nimony):
  {.feature: "lenientnils".}
  import ./posixcompat as systemPosix
else:
  import std/posix as systemPosix
  import ./errors
import std/[algorithm, monotimes, strutils, times]
import ../[input, shm, transport, wire]
import ./[displaysocket, dmabuf, oscompat, rendering, scene, x11font, x11keys, x11render, x11shm, x11socket, x11wire]
from ./layershell import backgroundBand
from ./xdgshell import Rect, intersect
include ./errorpragmas

const
  maxPeers = 16
  maxRequestsPerPeer = 64
  requestSliceMs = 2
  # Fluxbox creates more than 128 windows for menus and decorations alone.
  # All windows and pixmaps still share the same pixel budget.
  maxWindows = 512
  maxPixmaps = 128
  maxGraphics = 128
  maxClipRectangles = 64
  gcGraphicsExposures = 1'u32 shl 16
  gcClipX = 1'u32 shl 17
  gcClipY = 1'u32 shl 18
  gcClipMask = 1'u32 shl 19
  maxWindowSize = 4096
  maxDrawPixels = 4 * 1024 * 1024
  maxPixels = 16 * 1024 * 1024
  maxProperties = 128
  maxAtoms = 1024
  maxPropertyBytes = 256 * 1024
  opaque = 0xff000000'u32
  coreAtoms = [
    "PRIMARY", "SECONDARY", "ARC", "ATOM", "BITMAP", "CARDINAL", "COLORMAP",
    "CURSOR", "CUT_BUFFER0", "CUT_BUFFER1", "CUT_BUFFER2", "CUT_BUFFER3",
    "CUT_BUFFER4", "CUT_BUFFER5", "CUT_BUFFER6", "CUT_BUFFER7", "DRAWABLE", "FONT",
    "INTEGER", "PIXMAP", "POINT", "RECTANGLE", "RESOURCE_MANAGER", "RGB_COLOR_MAP",
    "RGB_BEST_MAP", "RGB_BLUE_MAP", "RGB_DEFAULT_MAP", "RGB_GRAY_MAP", "RGB_GREEN_MAP",
    "RGB_RED_MAP", "STRING", "VISUALID", "WINDOW", "WM_COMMAND", "WM_HINTS",
    "WM_CLIENT_MACHINE", "WM_ICON_NAME", "WM_ICON_SIZE", "WM_NAME", "WM_NORMAL_HINTS",
    "WM_SIZE_HINTS", "WM_ZOOM_HINTS", "MIN_SPACE", "NORM_SPACE", "MAX_SPACE", "END_SPACE",
    "SUPERSCRIPT_X", "SUPERSCRIPT_Y", "SUBSCRIPT_X", "SUBSCRIPT_Y", "UNDERLINE_POSITION",
    "UNDERLINE_THICKNESS", "STRIKEOUT_ASCENT", "STRIKEOUT_DESCENT", "ITALIC_ANGLE", "X_HEIGHT",
    "QUAD_WIDTH", "WEIGHT", "POINT_SIZE", "RESOLUTION", "COPYRIGHT", "NOTICE", "FONT_NAME",
    "FAMILY_NAME", "FULL_NAME", "CAP_HEIGHT", "WM_CLASS", "WM_TRANSIENT_FOR",
  ]

type
  Packet = array[32, byte]

  ClipRegion = ref object
    rectangles: seq[Rect]

  Clip = object
    x, y: int
    # A missing mask allows all pixels. An empty region allows none.
    region: ClipRegion

  GraphicsContext = object
    clip: Clip
    id, foreground, background, font, planeMask: uint32
    operation: uint8
    windingFill: bool
    graphicsExposures: bool = true

  PolygonPoint = tuple[x, y: int]
  PolygonCrossing = tuple[x, direction: int]

  Property = object
    atom, kind: uint32
    format: byte
    bytes: seq[byte]

  Drawable = ref object
    id: uint32
    depth: byte
    frame: ShmFrame
    retained: int
    detached, temporary: bool
    gpu: RenderImage
    gpuStorage: IncomingMessage
    planes: seq[DmaBufPlane]
    modifier: uint64

  FenceMap = proc(fd: cint): pointer {.cdecl, raises: [].}
  FenceUnmap = proc(mapping: pointer) {.cdecl, raises: [].}
  FenceOp = proc(mapping: pointer): cint {.cdecl, raises: [].}
  FenceReset = proc(mapping: pointer) {.cdecl, raises: [].}
  FenceState = object
    mapping: pointer
    unmap: FenceUnmap
  SharedFence = ref FenceState

  PresentSelection = object
    id, window, mask: uint32

  PresentRequest = object
    window, serial, pixmapId, idleId: uint32
    pixmap: Drawable
    wait, idle: SharedFence
    target: uint64
    x, y: int
    update: ClipRegion

  GpuRegion = object
    id: uint32
    region: ClipRegion

  BackgroundKind = enum
    noBackground, parentRelative, backgroundPixel, backgroundPixmap

  Window = ref object
    drawable: Drawable
    parent: uint32
    children: seq[uint32]
    properties: seq[Property]
    x, y, width, height, border: int
    background, borderColor, doNotPropagate: uint32
    colorMapId: uint32
    backgroundKind: BackgroundKind
    tile: Drawable
    selections: array[maxPeers, uint32]
    layer: Layer
    inputOnly, overrideRedirect, mapped, dirty: bool

  Glyph = ref object
    id: uint32
    width, height, x, y, advanceX, advanceY: int
    alpha: seq[byte]

  GlyphStore = ref object
    depth: byte
    refs, bytes: int
    glyphs: seq[Glyph]

  GlyphSet = object
    id: uint32
    store: GlyphStore

  GlyphPlacement = object
    glyph: Glyph
    x, y: int

  Picture = ref object
    id: uint32
    drawable: Drawable
    color: uint32
    repeat: byte
    clip: Clip

  Peer = ref object
    transport: Transport
    slot: int
    input: array[maxRequest, byte]
    received: int
    ready, failed, retainPixmaps: bool
    serial: uint16
    graphics: seq[GraphicsContext]
    saveSet: seq[uint32]
    fonts, cursors, colorMaps: seq[uint32]
    segments: seq[X11Segment]
    pictures: seq[Picture]
    glyphSets: seq[GlyphSet]
    fences: seq[tuple[id: uint32, fence: SharedFence]]
    presentSelections: seq[PresentSelection]
    presents: seq[PresentRequest]
    regions: seq[GpuRegion]
    glxContexts: seq[uint32]
    glxWindows: seq[tuple[id, window: uint32]]

  InputGrab = object
    window: uint32
    mask, modifiers: uint16
    slot: int
    detail: byte
    keyboard, ownerEvents: bool

  Selection = object
    atom, window, time: uint32
    slot: int

  X11Server* = ref object
    lock: DisplayLock
    endpoint: DisplaySocket
    peers: array[maxPeers, Peer]
    windows: seq[Window]
    pixmaps: seq[Drawable]
    atoms: seq[string]
    selections: seq[Selection]
    pixels, propertyBytes, glyphBytes: int
    serverGrab: int
    clock, focus, pointerWindow: uint32
    pointerX, pointerY: int
    pointerInside, xFocused, pointerMoved: bool
    inputState: uint16
    keys: array[32, byte]
    pointerGrab, keyboardGrab: InputGrab
    passiveGrabs: seq[InputGrab]
    fenceLib: pointer
    mapFence: FenceMap
    unmapFence: FenceUnmap
    queryFence, triggerFence: FenceOp
    resetFence: FenceReset
    drm: bool

proc `=destroy`(fence: FenceState) =
  if fence.mapping != nil:
    fence.unmap(fence.mapping)

proc `=wasMoved`(fence: var FenceState) =
  fence.mapping = nil

proc `=copy`(dest: var FenceState, source: FenceState) {.error.}
proc `=dup`(source: FenceState): FenceState {.error.}

func xid(w: Window): uint32 = w.drawable.id
func baseId(p: Peer): uint32 = uint32(p.slot + 1) * idSpan
func owner(id: uint32): int = int(id div idSpan) - 1

func window(s: X11Server, id: uint32): Window =
  for wIndex in 0 ..< s.windows.len:
    let w = s.windows[wIndex]
    if w.xid == id:
      return w
  nil

func pixmap(s: X11Server, id: uint32): Drawable =
  for i in 0 ..< s.pixmaps.len:
    let tile = s.pixmaps[i]
    if tile.id == id:
      return tile
  nil

func drawable(s: X11Server, id: uint32): Drawable =
  let w = s.window(id)
  if w == nil: s.pixmap(id)
  elif w.inputOnly: nil
  else: w.drawable

func gcSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.graphics.len:
    let gc = p.graphics[i]
    if gc.id == id:
      return i
  -1

func segmentSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.segments.len:
    if p.segments[i].id == id:
      return i
  -1

func pictureSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.pictures.len:
    if p.pictures[i].id == id:
      return i
  -1

func picture(s: X11Server, id: uint32): Picture =
  let slot = owner(id)
  if slot in 0 ..< maxPeers:
    let p = s.peers[slot]
    if p != nil:
      let i = p.pictureSlot(id)
      if i >= 0:
        return p.pictures[i]
  nil

proc releaseDrawable(s: X11Server, d: Drawable) =
  if d != nil:
    dec d.retained
    if d.retained == 0 and d.detached:
      s.pixels -= d.frame.pixels.len

proc releasePicture(s: X11Server, p: Peer, slot: int) =
  s.releaseDrawable(p.pictures[slot].drawable)
  p.pictures.delete(slot)

proc releasePixmap(s: X11Server, d: Drawable) =
  if d.retained == 0:
    s.pixels -= d.frame.pixels.len
  else:
    d.detached = true

proc cancelPresents(s: X11Server, p: Peer, window: uint32)

proc freeTemporaryPixmaps(s: X11Server) =
  for i in countdown(s.pixmaps.high, 0):
    if s.pixmaps[i].temporary:
      s.releasePixmap(s.pixmaps[i])
      s.pixmaps.delete(i)

func freeClientSlot(s: X11Server, slot: int): bool =
  if s.peers[slot] != nil:
    return false
  # A background helper can leave its pixmap XIDs live after disconnecting.
  for i in 0 ..< s.pixmaps.len:
    if owner(s.pixmaps[i].id) == slot:
      return false
  true

func glyphSetSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.glyphSets.len:
    if p.glyphSets[i].id == id:
      return i
  -1

func fenceSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.fences.len:
    if p.fences[i].id == id: return i
  -1

func regionSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.regions.len:
    if p.regions[i].id == id: return i
  -1

func presentSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.presentSelections.len:
    if p.presentSelections[i].id == id: return i
  -1

func glxWindowSlot(p: Peer, id: uint32): int =
  for i in 0 ..< p.glxWindows.len:
    if p.glxWindows[i].id == id: return i
  -1

func glyphSet(s: X11Server, id: uint32): GlyphStore =
  let slot = owner(id)
  if slot in 0 ..< maxPeers:
    let p = s.peers[slot]
    if p != nil:
      let i = p.glyphSetSlot(id)
      if i >= 0:
        return p.glyphSets[i].store
  nil

func glyphSlot(store: GlyphStore, id: uint32): int =
  for i in 0 ..< store.glyphs.len:
    if store.glyphs[i].id == id:
      return i
  -1

proc releaseGlyphSet(s: X11Server, p: Peer, slot: int) =
  let store = p.glyphSets[slot].store
  dec store.refs
  if store.refs == 0:
    s.glyphBytes -= store.bytes
  p.glyphSets.delete(slot)

func available(s: X11Server, p: Peer, id: uint32): bool =
  (id and not idMask) == p.baseId() and s.window(id) == nil and s.drawable(id) == nil and
    p.gcSlot(id) < 0 and p.segmentSlot(id) < 0 and p.pictureSlot(id) < 0 and
    p.glyphSetSlot(id) < 0 and p.fenceSlot(id) < 0 and p.regionSlot(id) < 0 and
    p.presentSlot(id) < 0 and p.glxWindowSlot(id) < 0 and id notin p.glxContexts and
    id notin p.fonts and id notin p.cursors and id notin p.colorMaps

func colormapExists(s: X11Server, id: uint32): bool =
  if id == colormap:
    return true
  let slot = owner(id)
  slot in 0 ..< maxPeers and s.peers[slot] != nil and id in s.peers[slot].colorMaps

proc dropColormap(s: X11Server, id: uint32) =
  for i in 0 ..< s.windows.len:
    if s.windows[i].colorMapId == id:
      s.windows[i].colorMapId = 0

func atomExists(s: X11Server, id: uint32): bool = id > 0 and id <= uint32(s.atoms.len)

func outer(w: Window): Rect =
  Rect(x: int64(w.x), y: int64(w.y), width: int64(w.width + 2 * w.border),
       height: int64(w.height + 2 * w.border))

func geometry(s: X11Server, w: Window): tuple[x, y: int] =
  result = (0, 0)
  var current = w
  while current != nil:
    result.x += current.x + current.border
    result.y += current.y + current.border
    current = s.window(current.parent)

func viewable(s: X11Server, w: Window): bool =
  var current = w
  while current != nil:
    if not current.mapped:
      return false
    current = s.window(current.parent)
  true

func top(s: X11Server, w: Window): Window =
  result = w
  while result.parent != 0 and result.parent != root:
    result = s.window(result.parent)

proc dirty(s: X11Server, w: Window) =
  if w != nil:
    s.top(w).dirty = true

proc newImage(s: X11Server, d: Drawable, width, height: int, color: uint32): bool =
  let count = width * height
  let previous = d.frame.pixels.len
  if width > maxWindowSize or height > maxWindowSize or count > maxDrawPixels or
      count > maxPixels - s.pixels + previous:
    return false
  var next = ShmFrame(width: width, height: height, pixels: newSeq[uint32](count))
  for i in 0 ..< count:
    next.pixels[i] = color
  for y in 0 ..< min(height, d.frame.height):
    for x in 0 ..< min(width, d.frame.width):
      next.pixels[y * width + x] = d.frame.pixels[y * d.frame.width + x]
  d.frame = move(next)
  s.pixels += count - previous
  true

proc paintBackground(s: X11Server, w: Window, area: Rect) =
  var source = w
  var originX, originY = 0
  # A ParentRelative child shares the parent's tile origin, including borders.
  while source.backgroundKind == parentRelative:
    originX += source.x + source.border
    originY += source.y + source.border
    source = s.window(source.parent)
  if source.backgroundKind == noBackground:
    return
  let d = w.drawable
  let tile = source.tile
  for y in int(area.y) ..< int(area.y + area.height):
    let row = y * d.frame.width
    if tile == nil:
      for x in int(area.x) ..< int(area.x + area.width):
        d.frame.pixels[row + x] = source.background
    else:
      let tileWidth = tile.frame.width
      let tileHeight = tile.frame.height
      let tileRow = (((y + originY) mod tileHeight + tileHeight) mod tileHeight) * tileWidth
      for x in int(area.x) ..< int(area.x + area.width):
        let tileX = ((x + originX) mod tileWidth + tileWidth) mod tileWidth
        d.frame.pixels[row + x] = tile.frame.pixels[tileRow + tileX]

proc paintNewArea(s: X11Server, w: Window, oldWidth, oldHeight: int) =
  let width = w.drawable.frame.width
  let height = w.drawable.frame.height
  if width > oldWidth:
    s.paintBackground(w, Rect(x: int64(oldWidth), width: int64(width - oldWidth),
      height: int64(min(height, oldHeight))))
  if height > oldHeight:
    s.paintBackground(w, Rect(y: int64(oldHeight), width: int64(width),
      height: int64(height - oldHeight)))

proc sizeRoot(s: X11Server, w: Window): bool =
  let oldWidth = w.drawable.frame.width
  let oldHeight = w.drawable.frame.height
  if w.width == oldWidth and w.height == oldHeight:
    return true
  if not s.newImage(w.drawable, w.width, w.height, 0):
    return false
  s.paintNewArea(w, oldWidth, oldHeight)
  true

proc setup(p: Peer, scene: Scene) {.lameRaises.} =
  const screen = 44 + pictureDepths.len * 8
  var data = default(array[screen + 40 + pictureDepths.len * 8 + 24, byte])
  data[0] = 1
  data.put16(2, 11)
  data.put16(6, (data.len - 8) div 4)
  data.put32(8, 1)
  data.put32(12, p.baseId())
  data.put32(16, idMask)
  data.put16(24, 4)
  data.put16(26, maxRequest div 4)
  data[28] = 1
  data[29] = byte(pictureDepths.len)
  data[32] = 32
  data[33] = 32
  data[34] = 8
  data[35] = 255
  for i, ch in "LAME":
    data[40 + i] = byte(ch)
  for i, depth in pictureDepths:
    data[44 + i * 8] = depth
    data[45 + i * 8] = if depth < 24: depth else: 32'u8
    data[46 + i * 8] = 32
  data.put32(screen, root)
  data.put32(screen + 4, colormap)
  data.put32(screen + 8, 0x00ffffff)
  data.put16(screen + 20, int(scene.width))
  data.put16(screen + 22, int(scene.height))
  data.put16(screen + 24, max(1, int(scene.width) div 4))
  data.put16(screen + 26, max(1, int(scene.height) div 4))
  data.put16(screen + 28, 1)
  data.put16(screen + 30, 1)
  data.put32(screen + 32, visual)
  data[screen + 38] = 24
  data[screen + 39] = byte(pictureDepths.len)
  var offset = screen + 40
  for depth in pictureDepths:
    data[offset] = depth
    if depth == 24:
      data.put16(offset + 2, 1)
      data.put32(offset + 8, visual)
      data[offset + 12] = 4
      data[offset + 13] = 8
      data.put16(offset + 14, 256)
      data.put32(offset + 16, 0xff0000)
      data.put32(offset + 20, 0x00ff00)
      data.put32(offset + 24, 0x0000ff)
      offset += 24
    offset += 8
  p.transport.enqueue(data)
  p.ready = true

proc packet(p: Peer, kind: byte): Packet =
  result = default(Packet)
  result[0] = kind
  result.put16(2, int(p.serial))

proc error(p: Peer, code: byte, value = 0'u32) {.lameRaises.} =
  var reply = p.packet(0)
  reply[1] = code
  reply.put32(4, value)
  reply[10] = p.input[0]
  if p.input[0] >= 128:
    reply.put16(8, int(p.input[1]))
  p.transport.enqueue(reply)

proc reply(p: Peer, header: Packet, tail: openArray[byte]) {.lameRaises.} =
  var message = newSeq[byte](32 + padded(tail.len))
  for i, b in header:
    message[i] = b
  message.put32(4, uint32(padded(tail.len) div 4))
  for i, b in tail:
    message[32 + i] = b
  p.transport.enqueue(message)

proc event(p: Peer, packet: Packet) =
  if p == nil or not p.ready or p.failed:
    return
  var message = packet
  message.put16(2, int(p.serial))
  try:
    p.transport.enqueue(message)
  except LameError:
    p.failed = true

proc broadcast(s: X11Server, w: Window, mask: uint32, packet: Packet) =
  for i in 0 ..< w.selections.len:
    let selected = w.selections[i]
    if (selected and mask) != 0:
      s.peers[i].event(packet)

proc notifyStructure(s: X11Server, w: Window, packet: Packet) =
  var message = packet
  message.put32(4, w.xid)
  message.put32(8, w.xid)
  s.broadcast(w, structureMask, message)
  let parent = s.window(w.parent)
  if parent != nil:
    message.put32(4, parent.xid)
    s.broadcast(parent, substructureMask, message)

func redirect(s: X11Server, w: Window, sender: Peer): Peer =
  if w.overrideRedirect:
    return nil
  let parent = s.window(w.parent)
  if parent != nil:
    for i in 0 ..< parent.selections.len:
      let mask = parent.selections[i]
      if i != sender.slot and (mask and redirectMask) != 0:
        return s.peers[i]
  nil

proc expose(s: X11Server, w: Window) =
  if not w.inputOnly and s.viewable(w):
    var message = default(Packet)
    message[0] = 12
    message.put32(4, w.xid)
    message.put16(12, w.width)
    message.put16(14, w.height)
    s.broadcast(w, exposureMask, message)
    for childIndex in 0 ..< w.children.len:
      let child = w.children[childIndex]
      s.expose(s.window(child))

proc setMapped(s: X11Server, w: Window, mapped: bool) =
  if w.mapped == mapped:
    return
  w.mapped = mapped
  s.dirty(w)
  var message = default(Packet)
  message[0] = if mapped: 19'u8 else: 18'u8
  if mapped:
    message[12] = byte(w.overrideRedirect)
  s.notifyStructure(w, message)
  if mapped:
    s.expose(w)

proc unlinkWindow(parent: Window, id: uint32) =
  for i in 0 ..< parent.children.len:
    let child = parent.children[i]
    if child == id:
      parent.children.delete(i)
      return

proc destroy(s: X11Server, scene: Scene, w: Window) =
  if s.drm:
    for slot in 0 ..< s.peers.len:
      let p = s.peers[slot]
      if p != nil:
        s.cancelPresents(p, w.xid)
        for i in 0 ..< p.glxWindows.len:
          if p.glxWindows[i].window == w.xid:
            p.glxWindows[i].window = 0
  if w.mapped:
    s.setMapped(w, false)
  while w.children.len > 0:
    s.destroy(scene, s.window(w.children[^1]))
  s.dirty(w)
  var message = default(Packet)
  message[0] = 17
  s.notifyStructure(w, message)
  s.window(w.parent).unlinkWindow(w.xid)
  if w.layer != nil and w.layer.identity != nil:
    w.layer.identity.alive = false
  scene.remove(w.layer)
  for slot in 0 ..< maxPeers:
    let p = s.peers[slot]
    if p != nil:
      for i in countdown(p.pictures.high, 0):
        if p.pictures[i].drawable == w.drawable:
          s.releasePicture(p, i)
      for i in countdown(p.saveSet.high, 0):
        if p.saveSet[i] == w.xid:
          p.saveSet.delete(i)
  s.pixels -= w.drawable.frame.pixels.len
  s.releaseDrawable(w.tile)
  for propertyIndex in 0 ..< w.properties.len:
    let property = w.properties[propertyIndex]
    s.propertyBytes -= property.bytes.len
  for i in countdown(s.selections.high, 0):
    if s.selections[i].window == w.xid:
      s.selections.delete(i)
  if s.pointerGrab.window == w.xid:
    s.pointerGrab = InputGrab()
  if s.keyboardGrab.window == w.xid:
    s.keyboardGrab = InputGrab()
  for i in countdown(s.passiveGrabs.high, 0):
    if s.passiveGrabs[i].window == w.xid:
      s.passiveGrabs.delete(i)
  if s.focus == w.xid:
    s.focus = 1
  if s.pointerWindow == w.xid:
    s.pointerWindow = root
  for i in 0 ..< s.windows.len:
    let candidate = s.windows[i]
    if candidate == w:
      s.windows.delete(i)
      return

proc reparent(s: X11Server, scene: Scene, w, parent: Window, x, y: int) =
  let old = s.window(w.parent)
  let wasMapped = w.mapped
  if wasMapped:
    s.setMapped(w, false)
  s.dirty(w)
  scene.remove(w.layer)
  old.unlinkWindow(w.xid)
  parent.children.add(w.xid)
  w.parent = parent.xid
  w.x = x
  w.y = y
  var message = default(Packet)
  message[0] = 21
  message.put32(12, parent.xid)
  message.put16(16, x)
  message.put16(18, y)
  message[20] = byte(w.overrideRedirect)
  if old != parent:
    message.put32(4, old.xid)
    message.put32(8, w.xid)
    s.broadcast(old, substructureMask, message)
  s.notifyStructure(w, message)
  if wasMapped:
    s.setMapped(w, true)

proc renderTree(s: X11Server, w: Window, target: var ShmFrame, x, y: int, clip: Rect) =
  if not w.mapped or w.inputOnly:
    return
  let border = w.border
  let bounds = intersect(clip, Rect(x: int64(x), y: int64(y),
    width: int64(w.width + 2 * border), height: int64(w.height + 2 * border)))
  if bounds.width == 0 or bounds.height == 0:
    return
  if border > 0:
    for row in int(bounds.y) ..< int(bounds.y + bounds.height):
      for col in int(bounds.x) ..< int(bounds.x + bounds.width):
        target.pixels[row * target.width + col] = w.borderColor
  let dx = x + border
  let dy = y + border
  let inside = intersect(bounds, Rect(x: int64(dx), y: int64(dy),
    width: int64(w.width), height: int64(w.height)))
  let frame = w.drawable.frame
  if frame.pixels.len != 0:
    for row in int(inside.y) ..< int(inside.y + inside.height):
      for col in int(inside.x) ..< int(inside.x + inside.width):
        target.pixels[row * target.width + col] = frame.pixels[(row - dy) * frame.width + col - dx]
  for childIndex in 0 ..< w.children.len:
    let child = w.children[childIndex]
    let next = s.window(child)
    s.renderTree(next, target, dx + next.x, dy + next.y, inside)

proc publish(s: X11Server, scene: Scene) =
  let rootWindow = s.window(root)
  if rootWindow.dirty:
    rootWindow.dirty = false
    let frame = rootWindow.drawable.frame
    if frame.pixels.len > 0 and scene.storeFrame(rootWindow.layer, frame):
      if not rootWindow.layer.mapped:
        scene.show(rootWindow.layer, nil, nil, band = backgroundBand)
        rootWindow.layer.inputRegion = InputRegion()
      rootWindow.layer.bounds = rootWindow.outer()
      scene.markSurfaceChanged(rootWindow.layer, SurfaceDamage(full: true))
  for idIndex in 0 ..< rootWindow.children.len:
    let id = rootWindow.children[idIndex]
    let w = s.window(id)
    if not w.dirty:
      continue
    w.dirty = false
    if not w.mapped or w.inputOnly:
      scene.hide(w.layer)
      continue
    let bounds = w.outer()
    var frame = ShmFrame(width: int(bounds.width), height: int(bounds.height),
                         pixels: newSeq[uint32](int(bounds.width * bounds.height)))
    s.renderTree(w, frame, 0, 0, Rect(width: bounds.width, height: bounds.height))
    if not scene.storeFrame(w.layer, move(frame)):
      scene.hide(w.layer)
      continue
    if not w.layer.mapped:
      scene.show(w.layer, nil, nil)
      w.layer.x = bounds.x
      w.layer.y = bounds.y
      w.layer.originX = bounds.x
      w.layer.originY = bounds.y
      if w.layer.identity == nil:
        w.layer.identity = SurfaceIdentity(surfaceId: id, alive: true)
    else:
      scene.moveWindow(w.layer, bounds.x, bounds.y)
    w.layer.bounds = bounds
    scene.markSurfaceChanged(w.layer, SurfaceDamage(full: true))

proc propertySlot(w: Window, atom: uint32): int =
  for i in 0 ..< w.properties.len:
    let property = w.properties[i]
    if property.atom == atom:
      return i
  -1

proc propertyEvent(s: X11Server, w: Window, atom: uint32, deleted: bool) =
  var message = default(Packet)
  message[0] = 28
  message.put32(4, w.xid)
  message.put32(8, atom)
  message.put32(12, s.clock)
  message[16] = byte(deleted)
  s.broadcast(w, propertyMask, message)

proc deleteProperty(s: X11Server, w: Window, index: int) =
  let atom = w.properties[index].atom
  s.propertyBytes -= w.properties[index].bytes.len
  w.properties.delete(index)
  s.propertyEvent(w, atom, true)

proc setAttributes(w: Window, data: openArray[byte], offset: int, mask: uint32, slot: int) =
  w.borderColor = data.value(offset, mask, 8, w.borderColor) or opaque
  w.overrideRedirect = data.value(offset, mask, 512, uint32(w.overrideRedirect)) != 0
  w.selections[slot] = data.value(offset, mask, 2048, w.selections[slot])
  w.doNotPropagate = data.value(offset, mask, 4096, w.doNotPropagate)

proc setBackground(s: X11Server, w: Window, mask, backgroundId, pixel: uint32,
                   tile: Drawable) =
  if (mask and 3) == 0:
    return
  s.releaseDrawable(w.tile)
  w.tile = nil
  if (mask and 2) != 0:
    w.backgroundKind = backgroundPixel
    w.background = pixel or opaque
  elif backgroundId == 0 or (backgroundId == 1 and w.xid == root):
    w.backgroundKind = noBackground
  elif backgroundId == 1:
    w.backgroundKind = parentRelative
  else:
    w.backgroundKind = backgroundPixmap
    w.tile = tile
    inc tile.retained

func exclusiveConflict(w: Window, slot: int, mask: uint32): bool =
  for i in 0 ..< w.selections.len:
    let existing = w.selections[i]
    if i != slot and (existing and mask and (redirectMask or resizeRedirectMask or 4)) != 0:
      return true
  false

func roomForWindow(width, height, border: int): bool =
  let outerWidth = width + 2 * border
  let outerHeight = height + 2 * border
  outerWidth <= maxWindowSize and outerHeight <= maxWindowSize and
    outerWidth * outerHeight <= maxDrawPixels

proc restack(s: X11Server, scene: Scene, w: Window, parent: Window, sibling: uint32, below: bool) =
  parent.unlinkWindow(w.xid)
  var index = if below: 0 else: parent.children.len
  for i in 0 ..< parent.children.len:
    let child = parent.children[i]
    if child == sibling:
      index = if below: i else: i + 1
      break
  parent.children.add(w.xid)
  for i in countdown(parent.children.high, index + 1):
    parent.children[i] = parent.children[i - 1]
  parent.children[index] = w.xid
  if parent.xid == root:
    for childIndex in 0 ..< parent.children.len:
      let child = parent.children[childIndex]
      let layer = s.window(child).layer
      if layer != nil and layer.mapped:
        scene.raiseWindow(layer)
  else:
    s.dirty(w)

proc selectWindow(s: X11Server, id: uint32): int =
  for i in 0 ..< s.selections.len:
    let selection = s.selections[i]
    if selection.atom == id:
      return i
  -1

proc rectangleClip(data: openArray[byte]): Clip =
  let region = ClipRegion()
  for i in 0 ..< (data.len - 12) div 8:
    let offset = 12 + i * 8
    region.rectangles.add(Rect(
      x: int64(data.s16(offset)), y: int64(data.s16(offset + 2)),
      width: int64(data.u16(offset + 4)), height: int64(data.u16(offset + 6))))
  Clip(x: data.s16(8), y: data.s16(10), region: region)

func allows(clip: Clip, x, y: int): bool =
  if clip.region == nil:
    return true
  let cx = int64(x - clip.x)
  let cy = int64(y - clip.y)
  for i in 0 ..< clip.region.rectangles.len:
    let area = clip.region.rectangles[i]
    if cx >= area.x and cy >= area.y and cx < area.x + area.width and cy < area.y + area.height:
      return true
  false

proc finishCopy(s: X11Server, p: Peer, dest: Drawable, gc: GraphicsContext,
                requested, copied: Rect, opcode: byte) =
  # Window pixels are retained in LAME, so only source coordinates outside the
  # drawable can require exposure. Split the uncopied area into four strips.
  var exposed: seq[Rect] = @[]
  template addExposed(area: Rect) =
    let strip = area
    if strip.width > 0 and strip.height > 0:
      if gc.clip.region == nil:
        exposed.add(strip)
      else:
        for i in 0 ..< gc.clip.region.rectangles.len:
          var clip = gc.clip.region.rectangles[i]
          clip.x += int64(gc.clip.x)
          clip.y += int64(gc.clip.y)
          let visible = intersect(strip, clip)
          if visible.width > 0 and visible.height > 0:
            exposed.add(visible)

  if requested != copied:
    if copied.width == 0 or copied.height == 0:
      addExposed(requested)
    else:
      let right = copied.x + copied.width
      let bottom = copied.y + copied.height
      addExposed(Rect(x: requested.x, y: requested.y, width: requested.width,
        height: copied.y - requested.y))
      addExposed(Rect(x: requested.x, y: bottom, width: requested.width,
        height: requested.y + requested.height - bottom))
      addExposed(Rect(x: requested.x, y: copied.y, width: copied.x - requested.x,
        height: copied.height))
      addExposed(Rect(x: right, y: copied.y, width: requested.x + requested.width - right,
        height: copied.height))

  let w = s.window(dest.id)
  if w != nil:
    for i in 0 ..< exposed.len:
      s.paintBackground(w, exposed[i])
    if requested.width > 0 and requested.height > 0:
      s.dirty(w)
  if not gc.graphicsExposures:
    return

  var event = default(Packet)
  event.put32(4, dest.id)
  if exposed.len == 0:
    event[0] = 14 # NoExposure
    event[10] = opcode
    p.event(event)
  else:
    event[0] = 13 # GraphicsExposure
    event[20] = opcode
    for i in 0 ..< exposed.len:
      let area = exposed[i]
      event.put16(8, int(area.x))
      event.put16(10, int(area.y))
      event.put16(12, int(area.width))
      event.put16(14, int(area.height))
      event.put16(18, exposed.len - i - 1)
      p.event(event)

proc putPixel(d: Drawable, gc: GraphicsContext, x, y: int, color: uint32) =
  if x < 0 or y < 0 or x >= d.frame.width or y >= d.frame.height:
    return
  if not gc.clip.allows(x, y):
    return
  let index = y * d.frame.width + x
  let old = d.frame.pixels[index]
  let value = case gc.operation
    of 0: 0'u32
    of 1: color and old
    of 2: color and not old
    of 3: color
    of 4: not color and old
    of 5: old
    of 6: color xor old
    of 7: color or old
    of 8: not (color or old)
    of 9: not (color xor old)
    of 10: not old
    of 11: color or not old
    of 12: not color
    of 13: not color or old
    of 14: not (color and old)
    else: high(uint32)
  let validMask = case d.depth
    of 1: 1'u32
    of 4: 15'u32
    of 8: 255'u32
    of 24: 0xffffff'u32
    else: high(uint32)
  let mask = gc.planeMask and validMask
  let pixel = ((value and mask) or (old and not mask)) and validMask
  d.frame.pixels[index] = if d.depth == 24: pixel or opaque else: pixel

proc drawLine(d: Drawable, gc: GraphicsContext, x1, y1, x2, y2: int) =
  var x = x1
  var y = y1
  let dx = abs(x2 - x1)
  let dy = -abs(y2 - y1)
  let stepX = if x1 < x2: 1 else: -1
  let stepY = if y1 < y2: 1 else: -1
  var err = dx + dy
  while true:
    d.putPixel(gc, x, y, gc.foreground)
    if x == x2 and y == y2:
      break
    let doubled = 2 * err
    if doubled >= dy:
      err += dy
      x += stepX
    if doubled <= dx:
      err += dx
      y += stepY

proc compareCrossings(a, b: PolygonCrossing): int =
  cmp(a.x, b.x)

proc fillPolygon(d: Drawable, gc: GraphicsContext, points: openArray[PolygonPoint]) =
  if points.len < 3:
    return
  var top = points[0].y
  var bottom = top
  for i in 1 ..< points.len:
    top = min(top, points[i].y)
    bottom = max(bottom, points[i].y)
  var crossings: seq[PolygonCrossing] = @[]
  for y in max(0, top) ..< min(d.frame.height, bottom):
    crossings.setLen(0)
    var previous = points[^1]
    for i in 0 ..< points.len:
      let next = points[i]
      var first = previous
      var last = next
      previous = next
      let direction = if first.y <= last.y: 1 else: -1
      if direction < 0:
        swap(first, last)
      if y < first.y or y >= last.y:
        continue
      # Round the crossing up to the next pixel. Half-open spans include the
      # left and top edges so adjacent polygons do not fill a shared edge twice.
      let height = int64(last.y - first.y)
      let numerator = int64(y - first.y) * int64(last.x - first.x)
      let offset = numerator div height + int64(numerator mod height > 0)
      crossings.add((first.x + int(offset), direction))
    crossings.sort(compareCrossings)
    var winding = 0
    for i in 0 ..< crossings.len - 1:
      let crossing = crossings[i]
      winding += crossing.direction
      if (if gc.windingFill: winding != 0 else: (winding and 1) != 0):
        let left = max(0, crossing.x)
        let right = min(d.frame.width, crossings[i + 1].x)
        for x in left ..< right:
          d.putPixel(gc, x, y, gc.foreground)

func fontName(name: string): string =
  let requested = name.toLowerAscii()
  if requested == "cursor":
    return "cursor"
  if requested in ["fixed", "6x13", "*"] or
      (requested.len > 0 and requested[0] == '-'):
    return fixedFontName
  ""

proc fontMetrics(p: Peer, listName = "") {.lameRaises.} =
  var header = p.packet(1)
  var extra = newSeq[byte](28 + listName.len)
  header[1] = byte(listName.len)
  for offset in [8, 24]:
    header.put16(offset + 2, glyphAdvance)
    header.put16(offset + 4, glyphAdvance)
    header.put16(offset + 6, glyphAscent)
    if offset == 8:
      header.put16(offset + 8, glyphDescent)
  extra.put16(0, glyphDescent)
  extra.put16(10, 255)
  extra[19] = 1
  extra.put16(20, glyphAscent)
  extra.put16(22, glyphDescent)
  for i, ch in listName:
    extra[28 + i] = byte(ch)
  p.reply(header, extra)

proc drawGlyph(d: Drawable, gc: GraphicsContext, x, baseline, code: int, image: bool) =
  for row in 0 ..< glyphHeight:
    let bits = glyphRow(code, row)
    for col in 0 ..< glyphAdvance:
      let lit = (bits and (0x80'u8 shr col)) != 0
      if lit or image:
        d.putPixel(gc, x + col, baseline - glyphAscent + row,
                   if lit: gc.foreground else: gc.background)

func namedColor(name: string): int =
  let lower = name.toLowerAscii()
  case lower
  of "black": return 0
  of "white": return 0xffffff
  of "red": return 0xff0000
  of "green": return 0x00ff00
  of "blue": return 0x0000ff
  of "yellow": return 0xffff00
  of "cyan": return 0x00ffff
  of "magenta": return 0xff00ff
  of "gray", "grey": return 0xbebebe
  of "slategrey", "slategray", "slate grey", "slate gray": return 0x708090
  of "lightgray", "lightgrey", "light gray", "light grey": return 0xd3d3d3
  of "darkgray", "darkgrey", "dark gray", "dark grey": return 0xa9a9a9
  else: discard
  if lower.len in 5 .. 7 and (lower.startsWith("gray") or lower.startsWith("grey")):
    var percent = 0
    for i in 4 ..< lower.len:
      if lower[i] notin {'0' .. '9'}:
        return -1
      percent = percent * 10 + ord(lower[i]) - ord('0')
    if percent <= 100:
      let value = (percent * 255 + 50) div 100
      return value * 0x10101
  -1

proc setFocus(s: X11Server, id: uint32) =
  if s.focus == id:
    return
  let previous = s.window(s.focus)
  let next = s.window(id)
  var message = default(Packet)
  message[1] = 3 # NotifyNonlinear.
  if previous != nil:
    message[0] = 10
    message.put32(4, previous.xid)
    s.broadcast(previous, focusMask, message)
  s.focus = id
  if next != nil:
    message[0] = 9
    message.put32(4, next.xid)
    s.broadcast(next, focusMask, message)

func samplePicture(picture: Picture, x, y: int): uint32 =
  if not picture.clip.allows(x, y):
    return 0
  let d = picture.drawable
  if d == nil:
    return picture.color
  if d.frame.width <= 0 or d.frame.height <= 0:
    return 0
  var sx = x
  var sy = y
  if picture.repeat == 1:
    sx = ((x mod d.frame.width) + d.frame.width) mod d.frame.width
    sy = ((y mod d.frame.height) + d.frame.height) mod d.frame.height
  if sx < 0 or sy < 0 or sx >= d.frame.width or sy >= d.frame.height:
    return 0
  let pixel = d.frame.pixels[sy * d.frame.width + sx]
  case d.depth
  of 1: (pixel and 1) * 0xff000000'u32
  of 4: ((pixel and 15) * 17) shl 24
  of 8: (pixel and 255) shl 24
  of 24: pixel or opaque
  else: pixel

proc blendPixel(picture: Picture, x, y: int, source: uint32, op: byte) =
  if not picture.clip.allows(x, y):
    return
  let d = picture.drawable
  let index = y * d.frame.width + x
  let previous = d.frame.pixels[index]
  let color = case d.depth
    of 1: (previous and 1) * 0xff000000'u32
    of 4: ((previous and 15) * 17) shl 24
    of 8: (previous and 255) shl 24
    of 24: previous or opaque
    else: previous
  let mixed = blend(source, color, op)
  d.frame.pixels[index] = case d.depth
    of 1: mixed shr 31
    of 4: mixed shr 28
    of 8: mixed shr 24
    of 24: mixed or opaque
    else: mixed

include ./x11gpu
include ./x11glx
include ./x11requests

proc recv(fd: cint, data: pointer, size: csize_t, flags: cint): int {.
  importc, header: "<sys/socket.h>".}

proc service(s: X11Server, p: Peer, scene: Scene, readable: bool,
             popup: Window = nil): bool {.lameRaises.} =
  p.transport.flush()
  if readable:
    let deadline = getMonoTime() + initDuration(milliseconds = requestSliceMs)
    for attempt in 0 ..< maxRequestsPerPeer:
      let header = if p.ready: 4 else: 12
      template receiveTo(target: int) =
        if p.received < target:
          let count =
            if s.drm:
              p.transport.receivePacketBytes(addr p.input[p.received],
                                             target - p.received)
            else:
              recv(p.transport.socketFd, addr p.input[p.received],
                   csize_t(target - p.received), 0)
          if count < 0:
            if lastErrno() == EINTR:
              continue
            if lastErrno() in [EAGAIN, EWOULDBLOCK]:
              # Popup clients can make synchronous queries before drawing a
              # highlight. Keep their round trips within this request slice.
              if popup != nil and not popup.dirty and getMonoTime() < deadline:
                var fd = TPollfd(fd: p.transport.socketFd, events: POLLIN)
                if systemPosix.poll(addr fd, Tnfds(1), 1) > 0:
                  continue
              break
            return false
          if count == 0:
            return false
          p.received += count
          if p.received < target:
            continue
      receiveTo(header)
      var size = header
      if p.ready:
        size = p.input.u16(2) * 4
      else:
        if p.input[0] != byte('l') or p.input.u16(2) != 11:
          return false
        size = 12 + padded(p.input.u16(6)) + padded(p.input.u16(8))
      if size < header or size > maxRequest:
        return false
      receiveTo(size)
      if p.ready:
        p.serial = uint16((int(p.serial) + 1) and 65535)
        s.dispatch(p, scene, p.input.toOpenArray(0, size - 1))
      else:
        if scene.width <= 0 or scene.height <= 0 or scene.width > 65535 or scene.height > 65535:
          return false
        p.setup(scene)
      p.received = 0
      if p.transport.wantsWrite:
        p.transport.flush()
        if p.transport.wantsWrite:
          break
      # Publish the window tree after the burst. A menu repaint typically
      # queues several fills, copies and glyph requests together.
      if getMonoTime() >= deadline:
        break
  not p.failed

proc openX11*(number: int, renderer: Renderer): X11Server {.lameRaises.} =
  let lock = reserveDisplay(number)
  let endpoint = listenOnDisplay(number)
  let rootWindow = Window(drawable: Drawable(id: root, depth: 24), mapped: true,
                          colorMapId: colormap)
  result = X11Server(lock: lock, endpoint: endpoint, windows: @[rootWindow], atoms: @coreAtoms,
                     focus: 1, pointerWindow: root, serverGrab: -1)
  result.enableDri3(renderer)

proc disconnect(s: X11Server, scene: Scene, slot: int) =
  let p = s.peers[slot]
  if p == nil:
    return
  s.cancelPresents(p, 0)
  p.fences.setLen(0)
  for i in 0 ..< p.colorMaps.len:
    s.dropColormap(p.colorMaps[i])
  p.transport.close()
  while p.pictures.len > 0:
    s.releasePicture(p, p.pictures.high)
  while p.glyphSets.len > 0:
    s.releaseGlyphSet(p, p.glyphSets.high)
  for i in 0 ..< p.segments.len:
    p.segments[i].detach()
  s.peers[slot] = nil
  if s.serverGrab == slot:
    s.serverGrab = -1
  if s.pointerGrab.slot == slot:
    s.pointerGrab = InputGrab()
  if s.keyboardGrab.slot == slot:
    s.keyboardGrab = InputGrab()
  for i in countdown(s.passiveGrabs.high, 0):
    if s.passiveGrabs[i].slot == slot:
      s.passiveGrabs.delete(i)
  for wIndex in 0 ..< s.windows.len:
    let w = s.windows[wIndex]
    w.selections[slot] = 0
  for idIndex in 0 ..< p.saveSet.len:
    let id = p.saveSet[idIndex]
    let w = s.window(id)
    if w != nil:
      var parent = s.window(w.parent)
      while parent.xid != root and owner(parent.xid) == slot:
        parent = s.window(parent.parent)
      if parent.xid != w.parent:
        let xy = s.geometry(w)
        let parentXy = s.geometry(parent)
        s.reparent(scene, w, parent, xy.x - parentXy.x - w.border, xy.y - parentXy.y - w.border)
        s.setMapped(w, true)
  var owned: seq[uint32] = @[]
  for wIndex in 0 ..< s.windows.len:
    let w = s.windows[wIndex]
    if owner(w.xid) == slot:
      owned.add(w.xid)
  for id in owned:
    let w = s.window(id)
    if w != nil:
      s.destroy(scene, w)
  for i in countdown(s.pixmaps.high, 0):
    if owner(s.pixmaps[i].id) == slot:
      if p.retainPixmaps:
        s.pixmaps[i].temporary = true
      else:
        s.releasePixmap(s.pixmaps[i])
        s.pixmaps.delete(i)
  for i in countdown(s.selections.high, 0):
    if s.selections[i].slot == slot:
      s.selections.delete(i)
  for i in 0 ..< maxPeers:
    if s.peers[i] != nil:
      return
  s.freeTemporaryPixmaps()

proc close*(s: X11Server, scene: Scene) =
  if s != nil:
    for slot in 0 ..< maxPeers:
      s.disconnect(scene, slot)
    scene.remove(s.window(root).layer)
    s.endpoint.close()
    s.lock.close()
    if s.fenceLib != nil:
      discard dlclose(s.fenceLib)
      s.fenceLib = nil

proc pollInterests*(s: X11Server, polls: var seq[TPollfd]) =
  polls.add(TPollfd(fd: s.endpoint.fd, events: POLLIN))
  for pIndex in 0 ..< s.peers.len:
    let p = s.peers[pIndex]
    var interest = TPollfd(fd: -1)
    if p != nil:
      interest = TPollfd(fd: p.transport.socketFd,
                         events: (if s.serverGrab < 0 or s.serverGrab == p.slot: POLLIN else: 0.cshort))
      if p.transport.wantsWrite:
        interest.events = interest.events or POLLOUT
    polls.add(interest)

proc dispatchX11*(s: X11Server, scene: Scene, polls: openArray[TPollfd]): bool =
  ## False asks the display loop to back off accepting after fd exhaustion.
  s.pointerMoved = false
  let rootWindow = s.window(root)
  rootWindow.width = int(scene.width)
  rootWindow.height = int(scene.height)
  if rootWindow.layer != nil and
      (rootWindow.width != rootWindow.drawable.frame.width or
       rootWindow.height != rootWindow.drawable.frame.height):
    if s.sizeRoot(rootWindow):
      rootWindow.dirty = true
    else:
      scene.remove(rootWindow.layer)
  for i in 0 ..< maxPeers:
    let p = s.peers[i]
    let events = polls[1 + i].revents
    if p == nil or (events == 0 and not p.failed):
      continue
    let allowed = s.serverGrab < 0 or s.serverGrab == i
    let readable = (events and (POLLIN or POLLHUP)) != 0
    try:
      if p.failed or (events and (POLLERR or POLLNVAL)) != 0 or
          (not allowed and (events and POLLHUP) != 0) or
          not s.service(p, scene, allowed and readable):
        s.disconnect(scene, i)
    except LameError:
      s.disconnect(scene, i)
  s.servicePresents(scene)
  s.publish(scene)
  if (polls[0].revents and POLLIN) != 0:
    let fd = cint(accept(SocketHandle(s.endpoint.fd), nil, nil))
    if fd < 0:
      return lastErrno() != EMFILE and lastErrno() != ENFILE
    if sameUser(fd):
      for i in 0 ..< maxPeers:
        if s.freeClientSlot(i):
          try:
            s.peers[i] = Peer(slot: i, transport: newTransport(fd))
          except LameError:
            discard # newTransport takes ownership, including on failure.
          return true
    discard systemPosix.close(fd)
  true

func childAt(s: X11Server, w: Window, x, y: int): Window =
  for i in countdown(w.children.high, 0):
    let child = s.window(w.children[i])
    let width = child.width + 2 * child.border
    let height = child.height + 2 * child.border
    let dx = x - child.x
    let dy = y - child.y
    if child.mapped and dx >= 0 and dy >= 0 and dx < width and dy < height:
      return s.childAt(child, dx - child.border, dy - child.border)
  w

proc devicePacket(s: X11Server, w: Window, kind, detail: byte, child: uint32): Packet =
  result = default(Packet)
  result[0] = kind
  result[1] = detail
  result.put32(4, s.clock)
  result.put32(8, root)
  result.put32(12, w.xid)
  result.put32(16, child)
  let xy = s.geometry(w)
  result.put16(20, s.pointerX)
  result.put16(22, s.pointerY)
  result.put16(24, s.pointerX - xy.x)
  result.put16(26, s.pointerY - xy.y)
  result.put16(28, int(s.inputState))
  result[30] = 1

proc deliverDevice(s: X11Server, target: Window, kind, detail: byte, mask: uint32, keyboard: bool) =
  let grab = if keyboard: s.keyboardGrab else: s.pointerGrab
  var child = 0'u32
  var w = target
  var remaining = mask
  while w != nil and remaining != 0 and (grab.window == 0 or grab.ownerEvents):
    var delivered = false
    for i in 0 ..< w.selections.len:
      let selected = w.selections[i]
      if (selected and remaining) != 0 and (grab.window == 0 or grab.slot == i):
        s.peers[i].event(s.devicePacket(w, kind, detail, child))
        delivered = true
    if delivered:
      return
    remaining = remaining and not w.doNotPropagate
    child = w.xid
    w = s.window(w.parent)
  if grab.window != 0 and (uint32(grab.mask) and mask) != 0:
    let destination = s.window(grab.window)
    if destination != nil:
      s.peers[grab.slot].event(s.devicePacket(destination, kind, detail, 0))

proc crossing(s: X11Server, previous, next: Window) =
  if previous == next:
    return
  if previous != nil:
    var message = s.devicePacket(previous, 8, 3, 0)
    message[30] = 0
    message[31] = 3
    s.broadcast(previous, 32, message)
  if next != nil:
    var message = s.devicePacket(next, 7, 3, 0)
    message[30] = 0
    message[31] = 3
    s.broadcast(next, 16, message)

proc selectPointer(s: X11Server, scene: Scene): Window =
  if not s.pointerInside:
    return nil
  let hit = scene.hitTest(WireFixed(int32(s.pointerX * 256)), WireFixed(int32(s.pointerY * 256)))
  if hit == nil:
    return s.window(root)
  let rootWindow = s.window(root)
  for idIndex in 0 ..< rootWindow.children.len:
    let id = rootWindow.children[idIndex]
    let w = s.window(id)
    if w.layer == hit:
      return s.childAt(w, s.pointerX - w.x - w.border, s.pointerY - w.y - w.border)
  nil

func buttonNumber(code: uint32): int =
  case code
  of 0x110: 1
  of 0x112: 2
  of 0x111: 3
  of 0x113: 8
  of 0x114: 9
  else: 0

proc activateGrab(s: X11Server, target: Window, detail: byte, keyboard: bool) =
  var w = target
  while w != nil:
    for grabIndex in 0 ..< s.passiveGrabs.len:
      let grab = s.passiveGrabs[grabIndex]
      if grab.window == w.xid and grab.keyboard == keyboard and
          (grab.detail == 0 or grab.detail == detail) and
          (grab.modifiers == 0x8000 or grab.modifiers == (s.inputState and 255)):
        if keyboard:
          s.keyboardGrab = grab
        else:
          s.pointerGrab = grab
        return
    w = s.window(w.parent)

func windowForLayer(s: X11Server, layer: Layer): Window =
  if layer != nil:
    let rootWindow = s.window(root)
    for i in 0 ..< rootWindow.children.len:
      let w = s.window(rootWindow.children[i])
      if w.layer == layer:
        return w
  nil

proc dispatchPopupRedraw*(s: X11Server, scene: Scene) =
  if not s.pointerMoved:
    return
  s.pointerMoved = false
  let w = s.window(s.pointerWindow)
  if w == nil:
    return
  let popup = s.top(w)
  if not popup.overrideRedirect or popup.xid == root:
    return
  let slot = owner(popup.xid)
  let p = s.peers[slot]
  if p == nil or p.failed or (s.serverGrab >= 0 and s.serverGrab != slot):
    return
  try:
    if not s.service(p, scene, true, popup):
      s.disconnect(scene, slot)
  except LameError:
    s.disconnect(scene, slot)
  s.publish(scene)

proc routeX11Input*(s: X11Server, scene: Scene, event: InputEvent, keyboardLayer: Layer) =
  if scene.sessionLocked:
    s.xFocused = false
    s.inputState = 0
    s.keys = default(array[32, byte])
    s.pointerGrab = InputGrab()
    s.keyboardGrab = InputGrab()
    return
  case event.kind
  of pointerMotion, pointerEnter, pointerLeave:
    s.pointerInside = event.kind != pointerLeave
    if s.pointerInside:
      s.pointerX = int(int32(event.x) shr 8)
      s.pointerY = int(int32(event.y) shr 8)
      s.clock = event.motionTime
    let next = s.selectPointer(scene)
    s.crossing(s.window(s.pointerWindow), next)
    s.pointerWindow = if next == nil: 0'u32 else: next.xid
    s.pointerMoved = event.kind == pointerMotion
    if event.kind == pointerMotion:
      let baseMask = if (s.inputState and 0x1f00) != 0: 0x2040'u32 else: 64'u32
      let motionMask = baseMask or uint32(s.inputState and 0x1f00)
      s.deliverDevice(next, 6, 0, motionMask, false)
  of pointerButton:
    let button = buttonNumber(event.code)
    if button == 0:
      return
    s.clock = event.time
    let next = s.selectPointer(scene)
    s.crossing(s.window(s.pointerWindow), next)
    s.pointerWindow = if next == nil: 0'u32 else: next.xid
    let pressed = event.state != 0
    if pressed:
      s.xFocused = next != nil
      if next != nil and s.focus == 0:
        s.setFocus(1)
      if s.pointerGrab.window == 0:
        s.activateGrab(next, byte(button), false)
    let bit = if button <= 5: uint16(1 shl (button + 7)) else: 0'u16
    s.deliverDevice(next, (if pressed: 4'u8 else: 5'u8), byte(button),
                    (if pressed: 4'u32 else: 8'u32), false)
    s.inputState = if pressed: s.inputState or bit else: s.inputState and not bit
    if not pressed and s.pointerGrab.detail != 0 and (s.inputState and 0x1f00) == 0:
      s.pointerGrab = InputGrab()
  of pointerAxis:
    let amount = int32(event.value)
    if amount != 0:
      let target = s.selectPointer(scene)
      s.clock = event.axisTime
      let button = if event.axis == 0: (if amount < 0: 4'u8 else: 5'u8)
                   else: (if amount < 0: 6'u8 else: 7'u8)
      s.deliverDevice(target, 4, button, 4, false)
      s.deliverDevice(target, 5, button, 8, false)
  of keyboardKey:
    if event.code > 247:
      return
    s.clock = event.time
    let code = int(event.code) + 8
    let pressed = event.state != 0
    let selected = s.windowForLayer(keyboardLayer)
    if keyboardLayer != nil and selected == nil:
      s.xFocused = false
      s.keys = default(array[32, byte])
      s.keyboardGrab = InputGrab()
      return
    if s.xFocused or selected != nil:
      var target = s.window(if s.focus == 1: s.pointerWindow else: s.focus)
      if selected != nil and (target == nil or s.top(target) != selected):
        target = selected
      if pressed and s.keyboardGrab.window == 0:
        s.activateGrab(target, byte(code), true)
      s.deliverDevice(target, (if pressed: 2'u8 else: 3'u8), byte(code),
                      (if pressed: 1'u32 else: 2'u32), true)
      if not pressed and s.keyboardGrab.detail == byte(code):
        s.keyboardGrab = InputGrab()
      let mask = byte(1 shl (code mod 8))
      if pressed:
        s.keys[code div 8] = s.keys[code div 8] or mask
      else:
        s.keys[code div 8] = s.keys[code div 8] and not mask
  of keyboardModifiers:
    s.inputState = (s.inputState and 0xff00) or
      uint16((event.depressed or event.latched or event.locked) and 255)
  of keyboardLeave:
    s.xFocused = false
    s.keys = default(array[32, byte])
  else:
    return
  # Let clients react while the host renders. A blocked socket keeps its
  # remaining events queued for the normal writable notification.
  for i in 0 ..< s.peers.len:
    let p = s.peers[i]
    if p != nil and not p.failed:
      try:
        p.transport.flushInput()
      except LameError:
        p.failed = true
