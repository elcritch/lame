import std/unittest
import darwin/app_kit/nsview
import darwin/objc/runtime
import metalx/[cametal, metal, objc_owned]
import siwin/platforms/cocoa/window
import vmath

proc metalLayer(view: NSView): CAMetalLayer {.objc: "layer".}

proc presentFrame() =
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
  layer.setDrawableSize(view.convertRectToBacking(view.bounds()).size)

  let drawable = layer.nextDrawable()
  require drawable != nil
  let pass = MTLRenderPassDescriptor.renderPassDescriptor()
  let color = pass.colorAttachments().objectAtIndexedSubscript(0)
  color.setTexture(drawable.texture())
  color.setLoadAction(MTLLoadActionClear)
  color.setStoreAction(MTLStoreActionStore)
  color.setClearColor(MTLClearColor(red: 0.14, green: 0.20, blue: 0.28, alpha: 1.0))

  let command = queue.borrow.commandBuffer()
  require command != nil
  let encoder = command.renderCommandEncoderWithDescriptor(pass)
  require encoder != nil
  encoder.endEncoding()
  command.presentDrawable(cast[MTLDrawable](drawable))
  command.commit()
  command.waitUntilCompleted()
  check command.error() == nil

suite "macOS display":
  test "Metal presents a frame in a Siwin window":
    withAutoreleasePool:
      presentFrame()
