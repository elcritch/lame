## Draw the screenshot consent panel without opening a display connection.

import std/[math, options, os, posix, strutils, unicode]
import figdraw/common/[fontglyphs, fonttypes, fontutils]
import figdraw/extras/systemfonts
import pixie

const
  PanelMargin = 12
  ButtonWidth = 76
  ButtonTop = 78
  ButtonHeight = 29
  MinWidth = 260
  MinHeight = ButtonTop + ButtonHeight
  MaxPixels = 16 * 1024 * 1024 div 4
  MaxLabelRunes = 128
  Background = rgbx(0x1a, 0x21, 0x30, 255)
  Accent = rgbx(0x47, 0x8f, 0xf0, 255)
  ButtonBackground = rgbx(0x30, 0x3d, 0x52, 255)
  Light = rgbx(255, 255, 255, 255)
  Muted = rgbx(0xdb, 0xe3, 0xf0, 255)
  Replacement = Rune(0xfffd)

proc nextRune(text: string, offset: var int): Rune =
  let first = ord(text[offset])
  inc offset
  if first < 0x80:
    return Rune(first)
  let (continuations, lowest) =
    case first
    of 0xc2 .. 0xdf:
      (1, 0x80)
    of 0xe0 .. 0xef:
      (2, 0x800)
    of 0xf0 .. 0xf4:
      (3, 0x10000)
    else:
      return Replacement
  if continuations > text.len - offset:
    return Replacement
  var value = first and (0x7f shr (continuations + 1))
  for i in offset ..< offset + continuations:
    let b = ord(text[i])
    if b < 0x80 or b > 0xbf:
      return Replacement
    value = (value shl 6) or (b and 0x3f)
  if value < lowest or value > 0x10ffff or value in 0xd800 .. 0xdfff:
    return Replacement
  offset += continuations
  Rune(value)

proc cleanLabel(text: string): string =
  var offset = 0
  for i in 0 ..< MaxLabelRunes:
    if offset == text.len:
      break
    let rune = nextRune(text, offset)
    # Keep joiners used by shaping. Replace controls that can introduce a new
    # line, change bidirectional ordering, or conceal parts of the identity.
    case int(rune)
    of 0 .. 0x1f,
        0x7f .. 0x9f,
        0xad,
        0x600 .. 0x605,
        0x61c,
        0x6dd,
        0x70f,
        0x890 .. 0x891,
        0x8e2,
        0x180e,
        0x200b,
        0x200e .. 0x200f,
        0x2028 .. 0x202e,
        0x2060 .. 0x206f,
        0xfeff,
        0xfff9 .. 0xfffb,
        0x110bd,
        0x110cd,
        0x13430 .. 0x1343f,
        0x1bca0 .. 0x1bca3,
        0x1d173 .. 0x1d17a,
        0xe0000 .. 0xe007f:
      result.add('?')
    else:
      result.add(rune)
  if offset < text.len:
    result.add("…")
  result = unicode.strip(result)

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

proc fitLine(font: FigFont, text: string, width: int): GlyphArrangement =
  let box = rect(0, 0, float32(width), 0)
  template shape(s: string): GlyphArrangement =
    typesetForMeasurement(box, font, s, minContent = false, wrap = false)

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
    font: FigFont,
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

proc drawButton(image: Image, font: FigFont, label: string, x: int, color: ColorRGBX) =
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
  let body = installedFont(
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

  var fallbacks: seq[TypefaceId]
  var loaded = false
  setFontFallbackResolver(
    proc(request: FontFallbackRequest): seq[TypefaceId] =
      if not loaded:
        fallbacks = loadFallbacks()
        loaded = true
      fallbacks
  )
  defer:
    setFontFallbackResolver(nil)

  result = newImage(width, height)
  result.fill(Background)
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

proc main() =
  if paramCount() != 7:
    raise newException(
      ValueError,
      "expected width, height, title, instructions, requester and two buttons",
    )
  let width = parseInt(paramStr(1))
  let height = parseInt(paramStr(2))
  if width < MinWidth or height < MinHeight or width > MaxPixels div height:
    raise newException(ValueError, "invalid consent panel dimensions")
  # Reserve the pipe for pixels and send any library logging to stderr.
  let pixelOutput = dup(STDOUT_FILENO)
  if pixelOutput < 0:
    raise newException(IOError, "could not open consent panel output")
  defer:
    discard posix.close(pixelOutput)
  if dup2(STDERR_FILENO, STDOUT_FILENO) < 0:
    raise newException(IOError, "could not route consent panel diagnostics")
  let panel = render(
    width,
    height,
    cleanLabel(paramStr(3)),
    cleanLabel(paramStr(4)),
    cleanLabel(paramStr(5)),
    cleanLabel(paramStr(6)),
    cleanLabel(paramStr(7)),
  )
  writePixels(panel, pixelOutput)

when isMainModule:
  try:
    main()
  except CatchableError as error:
    quit("lame-screenshot-panel: " & error.msg, 1)
