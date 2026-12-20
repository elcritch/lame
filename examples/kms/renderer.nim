## Adapt the standalone GLES renderer to the compositor's texture operations.

when defined(nimony):
  {.feature: "lenientnils".}

import lame/private/rendering

type
  NativeRenderer* {.importc: "struct lame_renderer", header: "kms/renderer.h".} = object
  NativeImage {.importc: "struct lame_image", header: "kms/renderer.h".} = object

  NativeDmaBufFormat {.importc: "struct lame_dmabuf_format", header: "kms/renderer.h".} = object
    fourcc: uint32
    modifier: uint64
    planes: cint

  NativeDmaBufPlane {.importc: "struct lame_dmabuf_plane", header: "kms/renderer.h".} = object
    fd: cint
    offset, stride: uint32

{.push header: "kms/renderer.h", cdecl, raises: [].}
proc upload(
  renderer: ptr NativeRenderer, pixels: ptr uint32, width, height: int32
): nil ptr NativeImage {.importc: "lame_renderer_upload".}

proc update(
  renderer: ptr NativeRenderer,
  image: ptr NativeImage,
  pixels: ptr uint32,
  x, y, width, height: int32,
): cint {.importc: "lame_renderer_update".}

proc delete(
  renderer: ptr NativeRenderer, image: ptr NativeImage
) {.importc: "lame_renderer_delete".}

proc read(
  renderer: ptr NativeRenderer,
  image: ptr NativeImage,
  pixels: ptr uint32,
  width, height: int32,
): cint {.importc: "lame_renderer_read".}

proc drawSurface(
  renderer: ptr NativeRenderer,
  image: ptr NativeImage,
  x, y, width, height: int64,
  scale, transform: int32,
  opacity: uint32,
  sourceX, sourceY, sourceWidth, sourceHeight: cdouble,
) {.importc: "lame_renderer_draw_surface".}

proc formatAt(
  renderer: ptr NativeRenderer, index: cint, format: var NativeDmaBufFormat
): cint {.importc: "lame_renderer_dmabuf_format".}

proc deviceBytes(
  renderer: ptr NativeRenderer, bytes: ptr byte, capacity: cint
): cint {.importc: "lame_renderer_dmabuf_device".}

proc formatTable(
  renderer: ptr NativeRenderer, size: var uint32
): cint {.importc: "lame_renderer_dmabuf_table".}

proc importDmaBuf(
  renderer: ptr NativeRenderer,
  width, height: int32,
  fourcc: uint32,
  modifier: uint64,
  planes: ptr NativeDmaBufPlane,
  count: cint,
  flags: uint32,
): nil ptr NativeImage {.importc: "lame_renderer_import".}

proc snapshot(
  renderer: ptr NativeRenderer, image: ptr NativeImage, width, height: int32
): nil ptr NativeImage {.importc: "lame_renderer_snapshot".}

proc snapshotFenced(
  renderer: ptr NativeRenderer,
  image: ptr NativeImage,
  width, height: int32,
  fence: var pointer,
): nil ptr NativeImage {.importc: "lame_renderer_snapshot_fenced".}

proc nativeFenceReady(
  renderer: ptr NativeRenderer, fence: pointer
): cint {.importc: "lame_renderer_fence_ready".}

proc nativeDestroyFence(
  renderer: ptr NativeRenderer, fence: pointer
) {.importc: "lame_renderer_destroy_fence".}

{.pop.}

proc uploadImage(context: pointer, pixels: ptr uint32, width, height: int32): pointer =
  cast[pointer](upload(cast[ptr NativeRenderer](context), pixels, width, height))

proc updateImage(
    context, image: pointer, pixels: ptr uint32, x, y, width, height: int32
): bool =
  update(
    cast[ptr NativeRenderer](context),
    cast[ptr NativeImage](image),
    pixels,
    x,
    y,
    width,
    height,
  ) == 0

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
    context, image: pointer,
    x, y, width, height: int64,
    scale, transform: int32,
    source: TextureRegion,
    opacity: uint32,
) =
  drawSurface(
    cast[ptr NativeRenderer](context),
    cast[ptr NativeImage](image),
    x,
    y,
    width,
    height,
    scale,
    transform,
    opacity,
    source.x,
    source.y,
    source.width,
    source.height,
  )

proc importImage(
    context: pointer,
    width, height: int32,
    fourcc: uint32,
    modifier: uint64,
    planes: openArray[DmaBufPlane],
    flags: uint32,
): pointer =
  var native = default(array[4, NativeDmaBufPlane])
  for i in 0 ..< planes.len:
    native[i] = NativeDmaBufPlane(
      fd: planes[i].fd, offset: planes[i].offset, stride: planes[i].stride
    )
  cast[pointer](importDmaBuf(
    cast[ptr NativeRenderer](context),
    width,
    height,
    fourcc,
    modifier,
    addr native[0],
    cint(planes.len),
    flags,
  ))

proc snapshotImage(context, source: pointer, width, height: int32): pointer =
  cast[pointer](snapshot(
    cast[ptr NativeRenderer](context), cast[ptr NativeImage](source), width, height
  ))

proc snapshotFencedImage(
    context, source: pointer, width, height: int32, fence: var pointer
): pointer =
  cast[pointer](snapshotFenced(
    cast[ptr NativeRenderer](context),
    cast[ptr NativeImage](source),
    width,
    height,
    fence,
  ))

proc fenceReady(context, fence: pointer): cint =
  nativeFenceReady(cast[ptr NativeRenderer](context), fence)

proc destroyFence(context, fence: pointer) =
  nativeDestroyFence(cast[ptr NativeRenderer](context), fence)

proc dmaBufBackend(renderer: ptr NativeRenderer): DmaBufRenderer =
  proc openNode(context: pointer): cint =
    proc openRenderNode(renderer: ptr NativeRenderer): cint {.
      importc: "lame_renderer_open_node", header: "kms/renderer.h".}
    openRenderNode(cast[ptr NativeRenderer](context))

  result = DmaBufRenderer(
    openRenderNode: openNode,
    importPlanes: importImage,
    snapshot: snapshotImage,
    snapshotFenced: snapshotFencedImage,
    fenceReady: fenceReady,
    destroyFence: destroyFence,
  )
  var format = default(NativeDmaBufFormat)
  while renderer.formatAt(cint(result.formats.len), format) != 0:
    result.formats.add(
      DmaBufFormat(
        fourcc: format.fourcc, modifier: format.modifier, planes: format.planes
      )
    )
  result.tableFd = renderer.formatTable(result.tableSize)
  if result.tableFd >= 0:
    result.device = newSeq[byte](16)
    let size = renderer.deviceBytes(addr result.device[0], cint(result.device.len))
    result.device.setLen(int(size))
    if size == 0:
      result.tableFd = -1

proc backend*(renderer: ptr NativeRenderer): Renderer =
  Renderer(
    context: cast[pointer](renderer),
    upload: uploadImage,
    update: updateImage,
    delete: deleteImage,
    read: readImage,
    draw: drawImage,
    dmaBuf: renderer.dmaBufBackend(),
  )
