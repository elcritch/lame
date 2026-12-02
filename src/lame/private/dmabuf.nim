## File descriptor ownership and layout checks for linux-dmabuf parameters.

when defined(nimony):
  {.feature: "lenientnils".}
  import ./posixcompat as systemPosix
else:
  import std/posix as systemPosix

import ./rendering

type
  ParamsState = object
    planes*: array[4, DmaBufPlane]
    modifiers*: array[4, uint64]
    mask*: uint32
    used*: bool

  DmaBufParams* = ref ParamsState

const
  implicitModifier* = 0x00ff_ffff_ffff_ffff'u64
  linearModifier* = 0'u64

proc `=destroy`(state: ParamsState) =
  for i in 0 ..< state.planes.len:
    if (state.mask and (1'u32 shl i)) != 0:
      discard systemPosix.close(state.planes[i].fd)

proc `=wasMoved`(state: var ParamsState) =
  state.mask = 0

proc `=copy`(dest: var ParamsState, src: ParamsState) {.error.}
proc `=dup`(src: ParamsState): ParamsState {.error.}

proc closePlanes*(params: DmaBufParams): int =
  result = 0
  for i in 0 ..< params.planes.len:
    if (params.mask and (1'u32 shl i)) != 0:
      discard systemPosix.close(params.planes[i].fd)
      inc result
  params.mask = 0

func planeCount*(renderer: DmaBufRenderer, fourcc: uint32, modifier: uint64): cint =
  for i in 0 ..< renderer.formats.len:
    let format = renderer.formats[i]
    if format.fourcc == fourcc and format.modifier == modifier:
      return format.planes
  0

func matchesPlanes*(params: DmaBufParams, count: cint): bool =
  count >= 1 and count <= params.planes.len and params.mask == ((1'u32 shl count) - 1)

proc validBounds*(
    plane: DmaBufPlane, width, height: int32, modifier: uint64, base: bool
): bool =
  if plane.offset > uint32(high(int32)) or plane.stride == 0 or
      plane.stride > uint32(high(int32)):
    return false
  let rowBytes = uint64(width) * sizeof(uint32).uint64
  if base and uint64(plane.stride) < rowBytes:
    return false
  let fullRows = base and (modifier == linearModifier or modifier == implicitModifier)
  var span = uint64(plane.stride)
  if fullRows:
    span = uint64(height - 1) * uint64(plane.stride) + rowBytes
  let endOffset = uint64(plane.offset) + span
  if endOffset > uint64(high(uint32)):
    return false
  var info = default(Stat)
  if fstat(plane.fd, info) != 0:
    return false
  # Some DMA-BUF implementations leave st_size zero; EGL then validates layout.
  info.st_size <= 0 or endOffset <= uint64(info.st_size)
