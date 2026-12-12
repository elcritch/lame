## A host-owned consent overlay for Screenshot and ScreenCast requests.

{.feature: "lenientnils".}
{.compile("screenshotui.c", "-Wall -Wextra").}
{.passC: "-Iexamples/portal".}

import std/sequtils
import lame/[server, shm, wire]
import lame/private/rendering
include ../../src/lame/private/errorpragmas

type
  PanelRender {.importc: "LameScreenshotPanel", header: "screenshotui.h", nodecl.} = object

  ScreenshotPhase = enum
    hidden
    choose
    region
    window
    review
    castReview

  ScreenshotControl = enum
    noControl
    primary
    secondary
    cancel

  ScreenshotSelector* = object
    display: DisplayServer
    source: ScreenshotOutput
    geometry: OutputGeometry
    phase: ScreenshotPhase
    panel: ShmFrame
    helper, requester: string
    panelRender: nil ptr PanelRender
    panelBounds, area: Rect
    selected, pressedWindow: ScreenshotWindow
    pressedControl: ScreenshotControl
    pressed: bool
    pressedConsentKey: uint32
    originX, originY: int64
    revision*, prompt*, presented: uint64
    accepted*, rejected*: bool
    texturePrompt: uint64
    panelTexture, outlineTexture: RenderImage

const
  ScreenTarget* = 1'u32
  WindowTarget* = 2'u32
  AreaTarget* = 4'u32
  KeyEscape = 1'u32
  KeyEnter = 28'u32
  KeyKeypadEnter = 96'u32
  ButtonLeft = 0x110'u32
  ButtonRight = 0x111'u32
  Outline = 0xff4c9dff'u32

{.push header: "screenshotui.h", cdecl, raises: [].}
proc defaultPanelHelper(): cstring {.importc: "lame_screenshot_default_panel_helper".}
proc sanitizeRequester(appId: cstring): cstring {.importc: "lame_screenshot_requester".}
proc startPanel(
  helper: cstring,
  width, height: cint,
  title, instructions, requester, first, second: cstring,
): nil ptr PanelRender {.importc: "lame_screenshot_panel_start".}

proc pollPanel(
  render: ptr PanelRender, pixels: ptr uint32
): cint {.importc: "lame_screenshot_panel_poll".}

proc stopPanel(render: nil ptr PanelRender) {.importc: "lame_screenshot_panel_stop".}

proc writePng*(
  path: cstring, pixels: ptr uint32, width, height: cint
): cint {.importc: "lame_screenshot_write_png".}

{.pop.}

proc freeString(text: cstring) {.importc: "g_free", header: "<glib.h>".}

proc siblingPanelHelper*(): string =
  result = ""
  let path = defaultPanelHelper()
  if path != nil:
    result = path.fromCString
    freeString(path)

func active*(selector: ScreenshotSelector): bool =
  selector.phase != hidden

func screenCast*(selector: ScreenshotSelector): bool =
  selector.phase == castReview

func ready*(selector: ScreenshotSelector): bool =
  ## The current prompt has validated pixels and may be submitted for presentation.
  selector.active() and selector.panelRender == nil and not selector.rejected

proc show(selector: var ScreenshotSelector, phase: ScreenshotPhase) =
  selector.phase = phase
  inc selector.revision
  selector.prompt = selector.revision
  let labels: tuple[title, instructions, first, second: cstring] =
    case phase
    of choose:
      (
        "Share a screenshot?", "Choose what the application may capture.", "Region",
        "Window",
      )
    of region:
      ("Select a region", "Drag across the area you want to share.", "", "")
    of window:
      ("Select a window", "Click the window you want to share.", "", "")
    of review:
      (
        "Share this screenshot?", "Capture shares the highlighted selection.",
        "Capture", "",
      )
    of castReview:
      ("Share your screen?", "The application can see this display live.", "Allow", "")
    of hidden:
      return
  selector.panelRender = startPanel(
    selector.helper.toCString,
    cint(selector.panel.width),
    cint(selector.panel.height),
    labels.title,
    labels.instructions,
    selector.requester.toCString,
    labels.first,
    labels.second,
  )
  if selector.panelRender == nil:
    selector.rejected = true

proc begin*(
    selector: var ScreenshotSelector,
    display: DisplayServer,
    target: uint32,
    appId: cstring,
    panelHelper: string,
    screenCast = false,
): bool =
  let source = display.screenshotOutput()
  let geometry = display.outputGeometry()
  let width = int(geometry.modeWidth)
  let height = int(geometry.modeHeight)
  if appId == nil or selector.active() or width < 320 or height < 180 or
      not display.screenshotAvailable(source) or not display.grabHostInput():
    return false
  selector.display = display
  selector.source = source
  selector.geometry = geometry
  selector.accepted = false
  selector.rejected = false
  selector.helper = panelHelper
  let requester = sanitizeRequester(appId)
  selector.requester = requester.fromCString
  freeString(requester)
  let panelWidth = min(420, width - 24)
  const PanelHeight = 119
  selector.panelBounds = Rect(
    x: (width - panelWidth) div 2,
    y: height - PanelHeight - 12,
    width: panelWidth,
    height: PanelHeight,
  )
  selector.panel = ShmFrame(
    width: panelWidth,
    height: PanelHeight,
    pixels: newSeq[uint32](panelWidth * PanelHeight),
  )
  case target
  of ScreenTarget:
    selector.area = Rect(width: width, height: height)
    selector.show(if screenCast: castReview else: review)
  of AreaTarget:
    selector.show(region)
  of WindowTarget:
    selector.show(window)
  else:
    selector.show(choose)
  true

proc beginScreenCast*(
    selector: var ScreenshotSelector,
    display: DisplayServer,
    appId: cstring,
    panelHelper: string,
): bool =
  selector.begin(display, ScreenTarget, appId, panelHelper, screenCast = true)

proc dismiss*(selector: var ScreenshotSelector) =
  if selector.active():
    stopPanel(selector.panelRender)
    selector.display.releaseHostInput()
    selector.panelTexture.close()
    selector.outlineTexture.close()
    let revision = selector.revision + 1
    selector = ScreenshotSelector(revision: revision)

proc valid*(selector: ScreenshotSelector, display: DisplayServer): bool =
  selector.display == display and display.hostInputGrabbed() and
    display.screenshotAvailable(selector.source)

proc markPresented*(selector: var ScreenshotSelector, revision: uint64) =
  if selector.ready() and selector.prompt == revision:
    selector.presented = revision

func contains(bounds: Rect, x, y: int64): bool =
  x >= bounds.x and y >= bounds.y and x < bounds.x + bounds.width and
    y < bounds.y + bounds.height

func controlAt(selector: ScreenshotSelector, x, y: int64): ScreenshotControl =
  if y < selector.panelBounds.y + 78 or y >= selector.panelBounds.y + 107:
    return noControl
  let localX = x - selector.panelBounds.x
  let width = selector.panelBounds.width
  if localX >= width - 88 and localX < width - 12:
    return cancel
  if localX >= 12 and localX < 88 and selector.phase in {choose, review, castReview}:
    return primary
  if localX >= 96 and localX < 172 and selector.phase == choose:
    return secondary
  noControl

proc selectArea(selector: var ScreenshotSelector, area: Rect) =
  if selector.area != area:
    selector.area = area
    inc selector.revision

func draggedArea(selector: ScreenshotSelector, x, y: int64): Rect =
  Rect(
    x: min(x, selector.originX),
    y: min(y, selector.originY),
    width: max(x, selector.originX) - min(x, selector.originX) + 1,
    height: max(y, selector.originY) - min(y, selector.originY) + 1,
  )

proc refresh*(selector: var ScreenshotSelector) =
  let render = selector.panelRender
  if render != nil:
    let state = pollPanel(render, addr selector.panel.pixels[0])
    if state == 0:
      return
    stopPanel(render)
    selector.panelRender = nil
    if state < 0:
      selector.rejected = true
      return
    inc selector.revision
  let display = selector.display
  if selector.phase == review and selector.selected.area.width > 0 and
      not display.stillVisible(selector.source, selector.selected):
    selector.rejected = true
  elif selector.phase == window:
    let pointer = display.pointerState()
    let (px, py) = selector.geometry.physicalPointer(pointer.x, pointer.y)
    if selector.panelBounds.contains(px shr 8, py shr 8):
      selector.selectArea(Rect())
    else:
      let candidate = display.screenshotWindowAt(selector.source, pointer.x, pointer.y)
      selector.selectArea(candidate.area)

proc observe*(selector: var ScreenshotSelector, event: InputEvent) =
  if not selector.active() or selector.accepted or selector.rejected:
    return
  if event.kind == keyboardKey:
    if event.code == KeyEscape and event.state == 1:
      selector.rejected = true
    elif selector.ready() and selector.presented == selector.prompt:
      if selector.phase == review and event.code == KeyEnter and event.state == 1:
        selector.accepted = true
      elif selector.screenCast() and
          (event.code == KeyEnter or event.code == KeyKeypadEnter):
        if event.state == 1:
          selector.pressedConsentKey = event.code
        elif event.state == 0 and selector.pressedConsentKey == event.code:
          selector.accepted = true
    return
  if event.kind notin {pointerMotion, pointerButton} or not selector.ready() or
      selector.presented != selector.prompt:
    return
  let display = selector.display
  let pointer = display.pointerState()
  # Only the primary monitor shows the consent panel. Coordinates on another
  # monitor must not be clamped onto the edge of a selection.
  let lx = int32(pointer.x) shr 8
  let ly = int32(pointer.y) shr 8
  if lx < 0 or ly < 0 or lx >= selector.geometry.logicalWidth or
      ly >= selector.geometry.logicalHeight:
    if event.kind == pointerButton:
      selector.pressed = false
      selector.pressedControl = noControl
    return
  let (px, py) = selector.geometry.physicalPointer(pointer.x, pointer.y)
  let x = int64(px) shr 8
  let y = int64(py) shr 8
  if event.kind == pointerMotion:
    if selector.phase == region and selector.pressed:
      selector.selectArea(selector.draggedArea(x, y))
    return
  if event.code == ButtonRight and event.state == 1:
    selector.rejected = true
    return
  if event.code != ButtonLeft:
    return
  let control = selector.controlAt(x, y)
  let onPanel = selector.panelBounds.contains(x, y)
  if event.state == 1:
    selector.pressedControl = control
    selector.pressed = not onPanel
    selector.originX = x
    selector.originY = y
    if selector.phase == window and selector.pressed:
      selector.pressedWindow =
        display.screenshotWindowAt(selector.source, pointer.x, pointer.y)
    return
  if event.state != 0:
    return
  let pressed = selector.pressed
  let pressedControl = selector.pressedControl
  selector.pressed = false
  selector.pressedControl = noControl
  if control == pressedControl and control != noControl:
    if control == cancel:
      selector.rejected = true
    elif selector.phase in {review, castReview}:
      selector.accepted = true
    elif control == primary:
      selector.show(region)
    else:
      selector.show(window)
  elif pressed and selector.phase == region:
    let area = selector.draggedArea(x, y)
    if area.width > 1 or area.height > 1:
      selector.selectArea(area)
      selector.show(review)
  elif pressed and not onPanel and selector.phase == window:
    let candidate = display.screenshotWindowAt(selector.source, pointer.x, pointer.y)
    if candidate.area.width > 0 and candidate.sameWindow(selector.pressedWindow):
      selector.selected = candidate
      selector.selectArea(candidate.area)
      selector.show(review)

proc capture*(selector: ScreenshotSelector): ShmFrame {.lameRaises.} =
  if selector.screenCast():
    return ShmFrame()
  selector.display.composeScreenshot(selector.source, selector.area, selector.selected)

iterator outline(selector: ScreenshotSelector): Rect =
  let area = selector.area
  if area.width > 0 and area.height > 0:
    let w = min(2'i64, area.width)
    let h = min(2'i64, area.height)
    yield Rect(x: area.x, y: area.y, width: area.width, height: h)
    yield Rect(x: area.x, y: area.y + area.height - h, width: area.width, height: h)
    yield Rect(x: area.x, y: area.y, width: w, height: area.height)
    yield Rect(x: area.x + area.width - w, y: area.y, width: w, height: area.height)

proc paint*(selector: ScreenshotSelector, frame: var ShmFrame) =
  if not selector.ready():
    return
  for bounds in selector.outline():
    for y in int(bounds.y) ..< int(bounds.y + bounds.height):
      for x in int(bounds.x) ..< int(bounds.x + bounds.width):
        frame.pixels[y * frame.width + x] = Outline
  let width = selector.panel.width
  let x = int(selector.panelBounds.x)
  let y = int(selector.panelBounds.y)
  for row in 0 ..< selector.panel.height:
    let start = (y + row) * frame.width + x
    for column in 0 ..< width:
      frame.pixels[start + column] = selector.panel.pixels[row * width + column]

proc draw*(selector: var ScreenshotSelector, renderer: Renderer): bool =
  if not selector.ready():
    return false
  if selector.outlineTexture == nil:
    selector.outlineTexture =
      renderer.uploadFrame(ShmFrame(width: 1, height: 1, pixels: @[Outline]))
  if selector.texturePrompt != selector.prompt:
    selector.panelTexture.close()
    selector.panelTexture = renderer.uploadFrame(selector.panel)
    selector.texturePrompt = selector.prompt
  if selector.panelTexture == nil or selector.outlineTexture == nil:
    selector.rejected = true
    return false
  for bounds in selector.outline():
    renderer.drawImage(
      selector.outlineTexture,
      bounds.x,
      bounds.y,
      bounds.width,
      bounds.height,
      1,
      0,
      TextureRegion(),
      high(uint32),
    )
  let panel = selector.panelBounds
  renderer.drawImage(
    selector.panelTexture,
    panel.x,
    panel.y,
    panel.width,
    panel.height,
    1,
    0,
    TextureRegion(),
    high(uint32),
  )
  true
