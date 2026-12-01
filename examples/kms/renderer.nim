## Adapt the standalone GLES renderer to the compositor's texture operations.

when defined(nimony):
  {.feature: "lenientnils".}

import lame/private/rendering

type
  NativeRenderer* {.importc: "struct lame_renderer", header: "kms/renderer.h".} = object
  NativeImage {.importc: "struct lame_image", header: "kms/renderer.h".} = object

{.push header: "kms/renderer.h", cdecl, raises: [].}
proc upload(
  renderer: ptr NativeRenderer, pixels: ptr uint32, width, height: int32
): nil ptr NativeImage {.importc: "lame_renderer_upload".}

proc delete(
  renderer: ptr NativeRenderer, image: ptr NativeImage
) {.importc: "lame_renderer_delete".}

proc read(
  renderer: ptr NativeRenderer,
  image: ptr NativeImage,
  pixels: ptr uint32,
  width, height: int32,
): cint {.importc: "lame_renderer_read".}

proc draw(
  renderer: ptr NativeRenderer,
  image: ptr NativeImage,
  x, y: int64,
  width, height, scale, transform: int32,
) {.importc: "lame_renderer_draw".}

{.pop.}

proc uploadImage(context: pointer, pixels: ptr uint32, width, height: int32): pointer =
  cast[pointer](upload(cast[ptr NativeRenderer](context), pixels, width, height))

proc deleteImage(context, image: pointer) =
  delete(cast[ptr NativeRenderer](context), cast[ptr NativeImage](image))

proc readImage(
    context, image: pointer, pixels: ptr uint32, width, height: int32
): cint =
  read(
    cast[ptr NativeRenderer](context),
    cast[ptr NativeImage](image),
    pixels,
    width,
    height,
  )

proc drawImage(
    context, image: pointer, x, y: int64, width, height, scale, transform: int32
) =
  draw(
    cast[ptr NativeRenderer](context),
    cast[ptr NativeImage](image),
    x,
    y,
    width,
    height,
    scale,
    transform,
  )

proc backend*(renderer: ptr NativeRenderer): Renderer =
  Renderer(
    context: cast[pointer](renderer),
    upload: uploadImage,
    delete: deleteImage,
    read: readImage,
    draw: drawImage,
  )
