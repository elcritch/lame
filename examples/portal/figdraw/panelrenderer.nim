## Nim 2 adapter for FigDraw's staged native ABI. Managed fonts, glyphs,
## labels and images stay on this side of the Nimony boundary.
import std/[math, options, os, posix, sequtils, unicode]
import binny/nimony_bindings
import figdraw/dynlib
from pixie/common import PixieError

const
  PanelMargin = 12
  ButtonWidth = 76
  ButtonTop = 78
  ButtonHeight = 29
  Background = rgbx(0x1a, 0x21, 0x30, 255)
  Accent = rgbx(0x47, 0x8f, 0xf0, 255)
  ButtonBackground = rgbx(0x30, 0x3d, 0x52, 255)
  Light = rgbx(255, 255, 255, 255)
  Muted = rgbx(0xdb, 0xe3, 0xf0, 255)

proc installedFont(names: openArray[string], size: float32): FigFont =
  for name in names:
    let face = findSystemTypeface([name])
    if face.isSome:
      try:
        return face.get.fontWithSize(size)
      except PixieError:
        discard
  raise newException(ValueError, "no readable system typeface for the consent panel")

proc loadFallbacks(): seq[TypefaceId] =
  for name in [
    "DejaVu Sans", "Noto Sans Arabic", "Noto Naskh Arabic", "Noto Sans Hebrew",
    "Noto Sans CJK SC", "Noto Sans CJK JP", "Noto Sans CJK KR", "Noto Sans Devanagari",
    "Noto Sans Thai", "FreeSans",
  ]:
    let face = findSystemTypeface([name])
    if face.isSome:
      try:
        result.add(loadTypeface(face.get.file))
      except PixieError:
        discard

proc fitLine(font: var FigFont, text: string, width: int): GlyphArrangement =
  let box = rect(0, 0, float32(width), 0)
  template shape(s: string): GlyphArrangement =
    typesetForMeasurement(box, font, s, minContent = false, wrap = false)

  result = shape(text)
  # HarfBuzz emits glyph zero (.notdef) when the selected face lacks a glyph.
  # Open the fallback faces only for a font that actually needs them.
  if font.fallbackTypefaceIds.len == 0 and
      result.arrangedGlyphs.anyIt(uint32(it.glyphId) == 0 and not it.isWhitespace):
    font.fallbackTypefaceIds = loadFallbacks()
    if font.fallbackTypefaceIds.len > 0:
      result = shape(text)
  if result.bounding.w <= float32(width):
    return
  var ends = @[0]
  while ends[^1] < text.len:
    let offset = ends[^1]
    ends.add(offset + graphemeLen(text, offset))
  result = shape("…")
  var low = 1
  var high = ends.len - 1
  while low <= high:
    let middle = (low + high) div 2
    let candidate = shape(text[0 ..< ends[middle]] & "…")
    if candidate.bounding.w <= float32(width):
      result = candidate
      low = middle + 1
    else:
      high = middle - 1

proc fillRect(image: Image, x, y, width, height: int, color: ColorRGBX) =
  for row in y ..< y + height:
    for column in x ..< x + width:
      image.data[row * image.width + column] = color

proc blendChannel(background, foreground: uint8, opacity: int): uint8 {.inline.} =
  uint8((int(foreground) * opacity + int(background) * (255 - opacity) + 127) div 255)

proc drawLine(
    image: Image,
    font: var FigFont,
    text: string,
    x, baseline, width: int,
    rows: Slice[int],
    foreground: ColorRGBX,
    centered = false,
) =
  if text.len == 0:
    return
  let layout = fitLine(font, text, width)
  if layout.fonts.len == 0:
    return
  let left =
    float32(x) + (if centered: (float32(width) - layout.bounding.w) / 2 else: 0)
  let top = float32(baseline) - layout.fonts[0].descentAdj
  for glyph in layout.glyphs():
    let pos = glyph.pos + glyph.imageOffset
    let preciseX = left + pos.x
    let pixelX = floor(preciseX)
    let variant = toGlyphVariantSubpixelStep(preciseX - pixelX)
    let mask =
      glyph.generateGlyph(subpixelVariant = variant, force = true, upload = false)
    if mask == nil:
      continue
    let dx = int(pixelX)
    let dy = int(round(top + pos.y - glyph.descent))
    for y in max(dy, rows.a) .. min(dy + mask.height - 1, rows.b):
      for column in max(dx, x) ..< min(dx + mask.width, x + width):
        let alpha = int(mask.data[(y - dy) * mask.width + column - dx].a)
        if alpha != 0:
          let index = y * image.width + column
          let dst = image.data[index]
          image.data[index] = rgbx(
            blendChannel(dst.r, foreground.r, alpha),
            blendChannel(dst.g, foreground.g, alpha),
            blendChannel(dst.b, foreground.b, alpha),
            255,
          )

proc drawButton(
    image: Image, font: var FigFont, label: string, x: int, color: ColorRGBX
) =
  image.fillRect(x, ButtonTop, ButtonWidth, ButtonHeight, color)
  image.drawLine(
    font,
    label,
    x + 4,
    ButtonTop + 19,
    ButtonWidth - 8,
    ButtonTop ..< ButtonTop + ButtonHeight,
    Light,
    centered = true,
  )

proc render(
    width, height: int, title, instructions, requester, primary, secondary: string
): Image =
  var body = installedFont(
    [
      "Noto Sans", "DejaVu Sans", "Liberation Sans", "FreeSans", "Ubuntu", "Arial",
      "Helvetica",
    ],
    12,
  )
  var heading = body
  heading.size = 17
  try:
    heading = installedFont(
      [
        "Noto Sans Bold", "DejaVu Sans Bold", "Liberation Sans Bold", "FreeSans Bold",
        "Ubuntu Bold", "Arial Bold", "Helvetica Bold",
      ],
      17,
    )
  except ValueError:
    discard

  result = newImage(width, height)
  result.fill(Background.rgba)
  result.fillRect(0, 0, width, 3, Accent)
  let textWidth = width - 2 * PanelMargin
  result.drawLine(heading, title, PanelMargin, 26, textWidth, 3 .. 32, Light)
  result.drawLine(body, instructions, PanelMargin, 47, textWidth, 33 .. 51, Muted)
  let attribution =
    if requester.len != 0:
      "Requested by " & requester
    else:
      "Requested by a host application"
  result.drawLine(body, attribution, PanelMargin, 65, textWidth, 52 .. 77, Muted)
  if primary.len != 0:
    result.drawButton(body, primary, PanelMargin, Accent)
  if secondary.len != 0:
    result.drawButton(body, secondary, 96, ButtonBackground)
  result.drawButton(body, "Cancel", width - 88, ButtonBackground)

proc writePixels(image: Image, fd: cint) =
  static:
    doAssert sizeof(ColorRGBX) == 4
  let data = cast[ptr UncheckedArray[uint8]](unsafeAddr image.data[0])
  let length = image.data.len * 4
  var offset = 0
  while offset < length:
    let count = posix.write(fd, addr data[offset], length - offset)
    if count > 0:
      offset += count
    elif count == 0 or osLastError() != OSErrorCode(EINTR):
      raise newException(IOError, "could not write consent panel pixels")

type PanelLabels = object
  text: array[5, string]

proc newLabels(): PanelLabels =
  default(PanelLabels)

proc appendRune(labels: var PanelLabels, slot: int, codepoint: int32) =
  labels.text[slot].add(Rune(codepoint))

proc paintPanel(labels: PanelLabels, width, height: int, fd: int32) =
  let panel = render(
    width,
    height,
    labels.text[0].strip(),
    labels.text[1].strip(),
    labels.text[2].strip(),
    labels.text[3].strip(),
    labels.text[4].strip(),
  )
  writePixels(panel, fd)

const
  panelBindings {.strdefine.} = "figdraw_panel.nim"
  panelLibrary {.strdefine.} = "liblame_figdraw_panel.so"

generateNimonyBindings(
  panelBindings, panelLibrary, "lamePanel", newLabels, appendRune, paintPanel
)
