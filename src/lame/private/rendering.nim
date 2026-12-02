## Backend operations for compositor-owned textures.

when defined(nimony):
  {.feature: "lenientnils".}

import ../shm
when not defined(nimony):
  import ./errors
include ./errorpragmas

type
  UploadImage* = proc(
    context: pointer, pixels: ptr uint32, width, height: int32
  ): pointer {.nimcall, raises: [].}
  UpdateImage* = proc(
    context, image: pointer, pixels: ptr uint32, x, y, width, height: int32
  ): bool {.nimcall, raises: [].}
  DeleteImage* = proc(context, image: pointer) {.nimcall, raises: [].}
  ReadImage* = proc(
    context, image: pointer, pixels: ptr uint32, width, height: int32
  ): cint {.nimcall, raises: [].}
  TextureRegion* = object
    ## A normalized rectangle in the transformed texture. Zero width selects
    ## ordinary buffer-scale sampling.
    x*, y*, width*, height*: float64

  DrawImage* = proc(
    context, image: pointer,
    x, y, width, height: int64,
    scale, transform: int32,
    source: TextureRegion,
    opacity: uint32,
  ) {.nimcall, raises: [].}

  DmaBufPlane* = object
    fd*: cint
    offset*, stride*: uint32

  DmaBufFormat* = object
    fourcc*: uint32
    modifier*: uint64
    planes*: cint

  ImportImage* = proc(
    context: pointer,
    width, height: int32,
    fourcc: uint32,
    modifier: uint64,
    planes: ptr DmaBufPlane,
    count: cint,
    flags: uint32,
  ): pointer {.nimcall, raises: [].}
  SnapshotImage* = proc(context, source: pointer, width, height: int32): pointer {.
    nimcall, raises: []
  .}

  DmaBufRenderer* = object
    formats*: seq[DmaBufFormat]
    device*: seq[byte]
    tableFd*: cint = -1
    tableSize*: uint32
    importImage*: ImportImage
    snapshot*: SnapshotImage
    # A non-nil fence retains the client buffer until fenceReady returns positive.
    snapshotFenced*: proc(
      context, source: pointer, width, height: int32, fence: var pointer
    ): pointer {.nimcall, raises: [].}
    fenceReady*: proc(context, fence: pointer): cint {.nimcall, raises: [].}
    destroyFence*: proc(context, fence: pointer) {.nimcall, raises: [].}

  Renderer* = object
    context*: pointer
    upload*: UploadImage
    update*: UpdateImage
    delete*: DeleteImage
    read*: ReadImage
    draw*: DrawImage
    dmaBuf*: DmaBufRenderer

  ImageState = object
    context, image: pointer
    delete: DeleteImage
    width, height: int32

  RenderImage* = ref ImageState

proc `=destroy`(state: ImageState) =
  if state.image != nil:
    state.delete(state.context, state.image)

proc `=wasMoved`(state: var ImageState) =
  state.image = nil

proc `=copy`(dest: var ImageState, src: ImageState) {.error.}
proc `=dup`(src: ImageState): ImageState {.error.}

func enabled*(renderer: Renderer): bool =
  renderer.context != nil

proc ownImage(renderer: Renderer, image: pointer, width, height: int32): RenderImage =
  if image == nil:
    return nil
  RenderImage(
    context: renderer.context,
    image: image,
    delete: renderer.delete,
    width: width,
    height: height,
  )

proc uploadFrame*(renderer: Renderer, frame: ShmFrame): RenderImage =
  let width = int32(frame.width)
  let height = int32(frame.height)
  let image = renderer.upload(renderer.context, addr frame.pixels[0], width, height)
  renderer.ownImage(image, width, height)

proc updateFrame*(
    renderer: Renderer, image: RenderImage, patch: ShmFrame, x, y: int32
): bool =
  renderer.update(
    renderer.context,
    image.image,
    addr patch.pixels[0],
    x,
    y,
    int32(patch.width),
    int32(patch.height),
  )

func dimensions*(image: RenderImage): tuple[width, height: int] =
  (int(image.width), int(image.height))

proc drawImage*(
    renderer: Renderer,
    image: RenderImage,
    x, y, width, height: int64,
    scale, transform: int32,
    source: TextureRegion,
    opacity: uint32,
) =
  renderer.draw(
    renderer.context, image.image, x, y, width, height, scale, transform, source,
    opacity,
  )

proc readFrame*(renderer: Renderer, image: RenderImage): ShmFrame {.lameRaises.} =
  let (width, height) = image.dimensions()
  var pixels = newSeq[uint32](width * height)
  if renderer.read(
    renderer.context, image.image, addr pixels[0], image.width, image.height
  ) < 0:
    failWire("unable to copy the GPU surface")
  ShmFrame(width: width, height: height, pixels: move(pixels))

proc importDmaBuf*(
    renderer: Renderer,
    width, height: int32,
    fourcc: uint32,
    modifier: uint64,
    planes: var array[4, DmaBufPlane],
    count: cint,
    flags: uint32,
): RenderImage =
  let image = renderer.dmaBuf.importImage(
    renderer.context, width, height, fourcc, modifier, addr planes[0], count, flags
  )
  renderer.ownImage(image, width, height)

proc snapshotFrame*(renderer: Renderer, source: RenderImage): RenderImage =
  let image = renderer.dmaBuf.snapshot(
    renderer.context, source.image, source.width, source.height
  )
  renderer.ownImage(image, source.width, source.height)

proc snapshotFencedFrame*(
    renderer: Renderer, source: RenderImage, fence: var pointer
): RenderImage =
  let image = renderer.dmaBuf.snapshotFenced(
    renderer.context, source.image, source.width, source.height, fence
  )
  renderer.ownImage(image, source.width, source.height)
