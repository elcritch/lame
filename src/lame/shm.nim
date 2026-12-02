## Copy pixels between Wayland shared-memory buffers and compositor-owned frames.
## Pools borrow the supplied file descriptor and retain their own duplicate.

when defined(nimony):
  {.feature: "lenientnils".}
else:
  {.experimental: "views".}
  {.pragma: establishesBorrow.}
  {.pragma: readonlyView.}

import std/oserrors
when defined(nimony):
  import ./private/posixcompat as systemPosix
else:
  import std/posix as systemPosix
include ./private/errorpragmas
import ./private/oscompat

when defined(nimony):
  const swapPixelBytes = defined(bigEndian)
else:
  const swapPixelBytes = cpuEndian == bigEndian

when swapPixelBytes:
  import std/endians

const
  ShmArgb8888* = 0'u32
  ShmXrgb8888* = 1'u32
  ShmInvalidFormat* = 0'u32
  ShmInvalidStride* = 1'u32
  ShmInvalidFd* = 2'u32
  MaxShmDimension* = 16_384 ## Maximum width or height accepted by the CPU reader.
  MaxShmFrameBytes* = 128 * 1024 * 1024 ## Maximum bytes copied for one frame.

when defined(nimony):
  type ShmError* = ref object of WireError
    code*: uint32 ## Wayland wl_shm error code.

else:
  type ShmError* = object of ValueError
    code*: uint32 ## Wayland wl_shm error code.

type
  PoolState = object
    fd: cint = -1
    size: int32

  ShmPool* = ref PoolState ## A pool and all its buffers share one descriptor.

  ShmBuffer* = ref object
    ## Layout within a retained pool. The client may reuse the bytes after release.
    pool: ShmPool
    offset, width, height, stride: int32
    format: uint32

  ShmFrame* = object
    ## Packed, top-down pixels in host uint32 values with premultiplied ARGB.
    width*, height*: int
    pixels*: seq[uint32]

func lastPackedPixel(frame: ShmFrame): int =
  if frame.width <= 0 or frame.height <= 0 or
      frame.width > frame.pixels.len div frame.height or
      frame.width * frame.height != frame.pixels.len:
    return -1
  frame.pixels.high

func packedPixels*(
    frame: ShmFrame
): openArray[uint32] {.establishesBorrow, readonlyView.} =
  ## Borrow the pixels of a nonempty frame whose row stride equals its width.
  ## An inconsistent layout yields an empty view.
  result = frame.pixels.toOpenArray(0, frame.lastPackedPixel())

proc `=destroy`(pool: PoolState) =
  if pool.fd >= 0:
    discard systemPosix.close(pool.fd)

proc `=wasMoved`(pool: var PoolState) =
  pool.fd = -1
  pool.size = 0

proc `=copy`(dest: var PoolState, src: PoolState) {.error.}
proc `=dup`(src: PoolState): PoolState {.error.}

proc fail(code: uint32, message: string) {.lameRaises, noreturn, noinline.} =
  when defined(nimony):
    raise ShmError(msg: message, code: code)
  else:
    let error = newException(ShmError, message)
    error.code = code
    raise error

template retryInterrupted(call: untyped): untyped =
  block:
    var rc = call
    while rc < 0 and lastErrno() == EINTR:
      rc = call
    rc

proc checkBacking(fd: cint, size: int32) {.lameRaises.} =
  var info = default(Stat)
  if retryInterrupted(fstat(fd, info)) < 0:
    fail(ShmInvalidFd, "unable to inspect shared memory: " & osErrorMsg(osLastError()))
  if not S_ISREG(info.st_mode) or info.st_size < Off(size):
    fail(ShmInvalidFd, "shared memory needs a regular file covering the pool")

proc readExactly(
    fd: cint, destination: pointer, count: int, offset: Off
) {.lameRaises.} =
  let bytes = cast[ptr UncheckedArray[byte]](destination)
  var done = 0
  while done < count:
    let n =
      retryInterrupted(pread(fd, addr bytes[done], count - done, offset + Off(done)))
    if n < 0:
      fail(
        ShmInvalidFd,
        "unable to read shared-memory pixels: " & osErrorMsg(osLastError()),
      )
    if n == 0:
      fail(ShmInvalidFd, "unexpected end of shared-memory buffer")
    done += n

proc initShmPool*(fd: cint, size: int32): ShmPool {.lameRaises.} =
  ## Borrows a readable file descriptor and retains a close-on-exec duplicate.
  ## Raises ShmError if the descriptor or declared size is unsuitable.
  if size <= 0:
    fail(ShmInvalidStride, "shared-memory pool size must be positive")
  checkBacking(fd, size)
  # Exercise the access method while the request still identifies the pool.
  # A descriptor can pass fstat while disallowing positional reads.
  var firstByte = 0'u8
  readExactly(fd, addr firstByte, 1, 0)
  new(result)
  result.fd = duplicateFd(fd)
  if result.fd < 0:
    fail(
      ShmInvalidFd,
      "unable to duplicate shared-memory descriptor: " & osErrorMsg(osLastError()),
    )
  result.size = size

proc resize*(pool: ShmPool, size: int32) {.lameRaises.} =
  ## Extends the pool after the client has grown the file. A failed resize
  ## leaves the previously accepted size in effect.
  if pool == nil or size < pool.size:
    fail(ShmInvalidFd, "shared-memory pool must exist and can only grow")
  checkBacking(pool.fd, size)
  pool.size = size

proc createBuffer*(
    pool: ShmPool, offset, width, height, stride: int32, format: uint32
): ShmBuffer {.lameRaises.} =
  ## Checks the client-specified layout, including final row padding. Retains
  ## the pool so the protocol pool object may be destroyed immediately.
  if pool == nil:
    fail(ShmInvalidFd, "missing shared-memory pool")
  if format != ShmArgb8888 and format != ShmXrgb8888:
    fail(ShmInvalidFormat, "unsupported shared-memory pixel format")
  if offset < 0 or width <= 0 or height <= 0 or
      int64(stride) < int64(width) * sizeof(uint32):
    fail(ShmInvalidStride, "invalid shared-memory buffer dimensions or stride")
  if width > MaxShmDimension or height > MaxShmDimension or
      int64(width) * height > MaxShmFrameBytes div sizeof(uint32):
    fail(ShmInvalidStride, "shared-memory buffer exceeds the frame size limit")
  if int64(offset) + int64(stride) * height > pool.size:
    fail(ShmInvalidStride, "shared-memory buffer extends past the pool")
  result = ShmBuffer(
    pool: pool,
    offset: offset,
    width: width,
    height: height,
    stride: stride,
    format: format,
  )

func bufferDimensions*(buffer: ShmBuffer): tuple[width, height: int] =
  ## Reports the pixel dimensions of an existing shared-memory buffer.
  (int(buffer.width), int(buffer.height))

func pixelFormat*(buffer: ShmBuffer): uint32 =
  buffer.format

proc checkShmBacking*(buffer: ShmBuffer) {.lameRaises.} =
  ## Validates the pool even when the compositor needs no new pixels.
  if buffer == nil or buffer.pool == nil:
    fail(ShmInvalidFd, "missing shared-memory buffer")
  checkBacking(buffer.pool.fd, buffer.pool.size)

proc readFrameRegion*(
    buffer: ShmBuffer, x, y, width, height: int
): ShmFrame {.lameRaises.} =
  ## Copies a nonempty buffer-coordinate rectangle into packed host-order pixels.
  buffer.checkShmBacking()
  if x < 0 or y < 0 or width <= 0 or height <= 0 or x > int(buffer.width) - width or
      y > int(buffer.height) - height:
    fail(ShmInvalidStride, "shared-memory read extends past the buffer")
  let rowBytes = width * sizeof(uint32)
  let offset = Off(buffer.offset) + Off(y) * Off(buffer.stride) + Off(x) * 4
  var pixels = newSeqUninit[uint32](width * height)
  if rowBytes == buffer.stride:
    readExactly(buffer.pool.fd, addr pixels[0], rowBytes * height, offset)
  else:
    for row in 0 ..< height:
      let rowOffset = offset + Off(row) * Off(buffer.stride)
      readExactly(buffer.pool.fd, addr pixels[row * width], rowBytes, rowOffset)
  # Both wl_shm formats store little-endian pixels in shared memory.
  when swapPixelBytes:
    for pixel in pixels.mitems:
      let raw = pixel
      littleEndian32(addr pixel, addr raw)
  if buffer.format == ShmXrgb8888:
    for pixel in pixels.mitems:
      pixel = pixel or 0xff000000'u32
  ShmFrame(width: width, height: height, pixels: pixels)

proc readFrame*(buffer: ShmBuffer): ShmFrame {.lameRaises.} =
  ## Copies the current pixel contents without changing the descriptor's seek
  ## offset. A truncated file raises ShmError. Reuse of the client buffer
  ## leaves frames already returned to the compositor intact.
  if buffer == nil:
    fail(ShmInvalidFd, "missing shared-memory buffer")
  buffer.readFrameRegion(0, 0, int(buffer.width), int(buffer.height))

proc writeExactly(fd: cint, source: pointer, count: int, offset: Off) {.lameRaises.} =
  let bytes = cast[ptr UncheckedArray[byte]](source)
  var done = 0
  while done < count:
    let n =
      retryInterrupted(pwrite(fd, addr bytes[done], count - done, offset + Off(done)))
    if n <= 0:
      fail(ShmInvalidFd, "unable to write shared-memory pixels")
    done += n

proc writeFrame*(buffer: ShmBuffer, frame: ShmFrame) {.lameRaises.} =
  ## Copies a captured frame into a checked destination. Row padding is untouched.
  if buffer == nil or buffer.pool == nil:
    fail(ShmInvalidFd, "missing capture buffer")
  let width = int(buffer.width)
  let height = int(buffer.height)
  let pixels = frame.packedPixels()
  if frame.width != width or frame.height != height or pixels.len == 0:
    fail(ShmInvalidStride, "capture frame dimensions differ from destination")
  let fd = buffer.pool.fd
  checkBacking(fd, buffer.pool.size)
  let flags = retryInterrupted(fcntl(fd, F_GETFL))
  if flags < 0 or (flags and O_ACCMODE) != O_RDWR or (flags and O_APPEND) != 0:
    fail(ShmInvalidFd, "capture needs a writable, non-append shared-memory file")
  let rowBytes = width * sizeof(uint32)
  when swapPixelBytes:
    var row = newSeqUninit[uint32](width)
    for y in 0 ..< height:
      for x in 0 ..< width:
        littleEndian32(addr row[x], unsafeAddr pixels[y * width + x])
      let offset = Off(buffer.offset) + Off(y) * Off(buffer.stride)
      writeExactly(fd, addr row[0], rowBytes, offset)
  else:
    if rowBytes == buffer.stride:
      writeExactly(fd, unsafeAddr pixels[0], rowBytes * height, Off(buffer.offset))
    else:
      for y in 0 ..< height:
        let offset = Off(buffer.offset) + Off(y) * Off(buffer.stride)
        writeExactly(fd, unsafeAddr pixels[y * width], rowBytes, offset)
