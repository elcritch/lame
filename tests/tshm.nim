when defined(nimony):
  include ./fixtures/nimonytest
  import ./fixtures/nimonyposix as posix
  include ./fixtures/nimonyfiles
else:
  {.pragma: untypedTemplate.}
  import std/unittest
  import std/posix
  import std/tempfiles

import std/[os]

import lame/shm
import lame/private/oscompat

template withBacking(fd, path, body: untyped) {.untypedTemplate.} =
  block:
    let (file, path) = createTempFile("lame-shm-", ".bin")
    defer:
      file.close()
      removeFile(path)
    let fd = getFileHandle(file)
    body

template expectShmError(expected: uint32, body: untyped) {.untypedTemplate.} =
  block:
    var caught = false
    try:
      body
    except ShmError as error:
      caught = true
      check error.code == expected
    check caught

proc writeAt(fd: cint, offset: Off, bytes: openArray[byte]) =
  assert pwrite(fd, addr bytes[0], bytes.len, offset) == bytes.len

suite "Wayland shared-memory buffers":
  test "unlinked file with an odd offset and padded rows outlives its pool object":
    var buffer: ShmBuffer
    withBacking(fd, path):
      removeFile(path)
      let bytes = [
        99'u8, 98, 97, 2'u8, 16, 68, 128, 3, 2, 1, 255, 99, 98, 97, 1'u8, 2, 3, 4, 8, 7,
        6, 255, 96, 95, 94,
      ]
      writeAt(fd, 0, bytes)
      let pool = initShmPool(fd, int32(bytes.len))
      buffer = pool.createBuffer(3, 2, 2, 11, ShmArgb8888)
    let frame = buffer.readFrame()
    check frame.width == 2 and frame.height == 2
    check frame.pixels ==
      @[0x80441002'u32, 0xff010203'u32, 0x04030201'u32, 0xff060708'u32]

  test "copies a packed region across padded rows and checks an empty read":
    withBacking(fd, path):
      writeAt(
        fd,
        0,
        [
          0'u8, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 99, 4, 0, 0, 0, 5, 0, 0, 0, 6, 0, 0,
          0, 99,
        ],
      )
      let pool = initShmPool(fd, 27)
      let buffer = pool.createBuffer(1, 3, 2, 13, ShmXrgb8888)
      let patch = buffer.readFrameRegion(1, 0, 2, 2)
      check patch.width == 2 and patch.height == 2
      check patch.pixels ==
        @[0xff000002'u32, 0xff000003'u32, 0xff000005'u32, 0xff000006'u32]
      expectShmError ShmInvalidStride:
        discard buffer.readFrameRegion(2, 0, 2, 2)
      buffer.checkShmBacking()
      require ftruncate(fd, 26) == 0
      expectShmError ShmInvalidFd:
        buffer.checkShmBacking()

  test "XRGB becomes opaque and later client writes preserve the previous frame":
    withBacking(fd, path):
      writeAt(fd, 0, [0x47'u8, 0x34, 0x24, 0x00, 0xef, 0xcd, 0xab, 0x55])
      require lseek(fd, 3, SEEK_SET) == 3
      let pool = initShmPool(fd, 8)
      let buffer = pool.createBuffer(0, 1, 2, 4, ShmXrgb8888)
      let original = buffer.readFrame()
      writeAt(fd, 0, [0x10'u8, 0x20, 0x30, 0x00])
      check buffer.readFrame().pixels == @[0xff302010'u32, 0xffabcdef'u32]
      check original.pixels == @[0xff243447'u32, 0xffabcdef'u32]
      check lseek(fd, 0, SEEK_CUR) == 3

  test "the last buffer releases the private close-on-exec descriptor":
    withBacking(fd, path):
      require ftruncate(fd, 4) == 0
      # dup and the pool both acquire the lowest free descriptor.
      let candidate = dup(fd)
      require candidate >= 0
      require posix.close(candidate) == 0
      block:
        var pool = initShmPool(fd, 4)
        let buffer = pool.createBuffer(0, 1, 1, 4, ShmArgb8888)
        pool = nil
        let flags = fcntl(candidate, F_GETFD)
        check flags >= 0 and (flags and FD_CLOEXEC) != 0
        check buffer.readFrame().pixels == @[0'u32]
      check fcntl(candidate, F_GETFD) == -1
      check lastErrno() == EBADF
      check fcntl(fd, F_GETFD) >= 0

  test "growth requires client storage and failed resizes preserve the accepted range":
    withBacking(fd, path):
      require ftruncate(fd, 8) == 0
      let pool = initShmPool(fd, 8)
      let first = pool.createBuffer(0, 2, 1, 8, ShmArgb8888)
      pool.resize(8)
      expectShmError ShmInvalidFd:
        pool.resize(12)
      check getFileSize(path) == 8
      require ftruncate(fd, 12) == 0
      expectShmError ShmInvalidStride:
        discard pool.createBuffer(8, 1, 1, 4, ShmArgb8888)
      pool.resize(12)
      expectShmError ShmInvalidFd:
        pool.resize(4)
      writeAt(fd, 8, [0x44'u8, 0x33, 0x22, 0xff])
      check pool.createBuffer(8, 1, 1, 4, ShmArgb8888).readFrame().pixels ==
        @[0xff223344'u32]
      check first.readFrame().pixels == @[0'u32, 0]

  test "truncating after buffer creation reports a protocol error when reading":
    withBacking(fd, path):
      require ftruncate(fd, 16) == 0
      let pool = initShmPool(fd, 16)
      let buffer = pool.createBuffer(0, 1, 2, 8, ShmArgb8888)
      let saved = buffer.readFrame()
      require ftruncate(fd, 10) == 0
      expectShmError ShmInvalidFd:
        discard buffer.readFrame()
      check saved.pixels == @[0'u32, 0]

  test "rejects unsuitable descriptors and impossible pool sizes":
    expectShmError ShmInvalidFd:
      discard initShmPool(-1, 4)
    withBacking(fd, path):
      expectShmError ShmInvalidStride:
        discard initShmPool(fd, 0)
      expectShmError ShmInvalidFd:
        discard initShmPool(fd, 1)
      require ftruncate(fd, 4) == 0
      var filename = path
      let writeOnly = posix.open(filename.cPath, O_WRONLY)
      require writeOnly >= 0
      defer:
        discard posix.close(writeOnly)
      expectShmError ShmInvalidFd:
        discard initShmPool(writeOnly, 4)
      let readOnly = posix.open(filename.cPath, O_RDONLY)
      require readOnly >= 0
      defer:
        discard posix.close(readOnly)
      check initShmPool(readOnly, 4)
        .createBuffer(0, 1, 1, 4, ShmArgb8888)
        .readFrame().pixels == @[0'u32]

  test "rejects invalid formats, signed layouts and missing row padding":
    withBacking(fd, path):
      require ftruncate(fd, 16) == 0
      let pool = initShmPool(fd, 16)
      expectShmError ShmInvalidFormat:
        discard pool.createBuffer(0, 1, 1, 4, 0x1234'u32)
      for layout in [
        [-1'i32, 1, 1, 4],
        [0'i32, 0, 1, 4],
        [0'i32, 1, -1, 4],
        [0'i32, 2, 1, 7],
        [1'i32, 1, 2, 8],
        [high(int32), 1, 1, 4],
        [0'i32, high(int32), high(int32), high(int32)],
      ]:
        expectShmError ShmInvalidStride:
          discard
            pool.createBuffer(layout[0], layout[1], layout[2], layout[3], ShmArgb8888)

  test "bounds the copy and row count even when the backing file covers the layout":
    withBacking(fd, path):
      const
        width = 8192'i32
        height = int32(MaxShmFrameBytes div (width * 4)) + 1
        bytes = width * height * 4
      require ftruncate(fd, Off(bytes)) == 0
      let pool = initShmPool(fd, bytes)
      expectShmError ShmInvalidStride:
        discard pool.createBuffer(0, width, height, width * 4, ShmArgb8888)
      expectShmError ShmInvalidStride:
        discard pool.createBuffer(0, 1, int32(MaxShmDimension + 1), 8, ShmArgb8888)
