import std/unittest
import darwin/app_kit/nsview
import darwin/core_graphics/cggeometry
import darwin/objc/runtime
import lame/shm
import metalx/[cametal, metal, objc_owned]
import siwin/platforms/cocoa/window
import vmath
import ../fixtures/localclient

type BlitEncoder = ptr object of NSObject

proc metalLayer(view: NSView): CAMetalLayer {.objc: "layer".}
proc setFramebufferOnly(
  layer: CAMetalLayer, enabled: bool
) {.objc: "setFramebufferOnly:".}

proc blitCommandEncoder(command: MTLCommandBuffer): BlitEncoder {.objc.}
proc endEncoding(encoder: BlitEncoder) {.objc.}
proc upload(
  encoder: BlitEncoder,
  source: MTLBuffer,
  offset, rowBytes, imageBytes: NSUInteger,
  size: MTLSize,
  destination: MTLTexture,
  slice, level: NSUInteger,
  origin: MTLOrigin,
) {.
  objc:
    "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:"
.}

proc download(
  encoder: BlitEncoder,
  source: MTLTexture,
  slice, level: NSUInteger,
  origin: MTLOrigin,
  size: MTLSize,
  destination: MTLBuffer,
  offset, rowBytes, imageBytes: NSUInteger,
) {.
  objc:
    "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:"
.}

proc presentFrame(frame: ShmFrame) =
  let device = fromRetained(MTLCreateSystemDefaultDevice())
  require not device.isNil
  let queue = fromRetained(device.borrow.newCommandQueue())
  require not queue.isNil

  let window =
    newMetalWindowCocoa(ivec2(240, 160), title = "Lame display test", resizable = false)
  defer:
    window.close()
  window.firstStep()
  let view = cast[NSView](window.nativeViewHandle())
  require view != nil
  let layer = view.metalLayer()
  require layer != nil
  layer.setDevice(device.borrow)
  layer.setPixelFormat(MTLPixelFormatBGRA8Unorm)
  layer.setFramebufferOnly(false)
  layer.setDrawableSize(
    CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height))
  )

  let drawable = layer.nextDrawable()
  require drawable != nil
  let size =
    MTLSize(width: NSUInteger(frame.width), height: NSUInteger(frame.height), depth: 1)
  require drawable.texture.width == size.width and drawable.texture.height == size.height
  let pixelBytes = frame.width * sizeof(uint32)
  let pitch = (pixelBytes + 255) and not 255
  let byteCount = NSUInteger(pitch * frame.height)
  let uploadBuffer =
    fromRetained(device.borrow.newBufferWithLength(byteCount, MTLResourceOptions(0)))
  let readback =
    fromRetained(device.borrow.newBufferWithLength(byteCount, MTLResourceOptions(0)))
  require not uploadBuffer.isNil and not readback.isNil
  let source = cast[ptr UncheckedArray[byte]](uploadBuffer.borrow.contents())
  for y in 0 ..< frame.height:
    copyMem(addr source[y * pitch], addr frame.pixels[y * frame.width], pixelBytes)

  let command = queue.borrow.commandBuffer()
  require command != nil
  let encoder = command.blitCommandEncoder()
  require encoder != nil
  encoder.upload(
    uploadBuffer.borrow,
    0,
    NSUInteger(pitch),
    byteCount,
    size,
    drawable.texture,
    0,
    0,
    MTLOrigin(),
  )
  encoder.download(
    drawable.texture,
    0,
    0,
    MTLOrigin(),
    size,
    readback.borrow,
    0,
    NSUInteger(pitch),
    byteCount,
  )
  encoder.endEncoding()
  command.presentDrawable(cast[MTLDrawable](drawable))
  command.commit()
  command.waitUntilCompleted()
  require command.error() == nil
  let actual = cast[ptr UncheckedArray[byte]](readback.borrow.contents())
  for y in 0 ..< frame.height:
    check equalMem(
      addr actual[y * pitch], addr frame.pixels[y * frame.width], pixelBytes
    )

suite "macOS display":
  test "Metal presents the Wayland client's committed pixels in a Siwin window":
    withAutoreleasePool:
      presentFrame(captureFixtureFrame())
