## Private LAME socket client and PNG encoder. Only the adapter needs libpng.
import std/[monotimes, nativesockets, net, os, posix, strutils, times]
import lame/shm
import ../../examples/kms/devprotocol

type PngImage {.importc: "png_image", header: "<png.h>", bycopy.} = object
  version, width, height, format: uint32

let pngVersion {.importc: "PNG_IMAGE_VERSION", header: "<png.h>".}: uint32
when cpuEndian == littleEndian:
  let pngFormat {.importc: "PNG_FORMAT_BGRA", header: "<png.h>".}: uint32
else:
  let pngFormat {.importc: "PNG_FORMAT_ARGB", header: "<png.h>".}: uint32

proc writePng(
  image: ptr PngImage, memory: pointer, size: var csize_t, convert: cint,
  pixels: pointer, stride: int32, colormap: pointer
): cint {.importc: "png_image_write_to_memory", header: "<png.h>".}

proc encodePng(header: ScreenshotHeader, pixels: string): string =
  var image: PngImage
  zeroMem(addr image, sizeof(image))
  image.version = pngVersion
  image.width = header[0]
  image.height = header[1]
  image.format = pngFormat
  var size: csize_t
  if writePng(addr image, nil, size, 0, unsafeAddr pixels[0], 0, nil) == 0:
    raise newException(IOError, "Cannot size PNG")
  result = newString(int(size))
  if writePng(addr image, addr result[0], size, 0, unsafeAddr pixels[0], 0, nil) == 0:
    raise newException(IOError, "Cannot encode PNG")
  result.setLen(int(size))

proc privatePath(path: string, directory = false): bool =
  var info: Stat
  if lstat(path.cstring, info) != 0 or info.st_uid != geteuid():
    return false
  let mode = info.st_mode and Mode(0o777)
  if directory:
    S_ISDIR(info.st_mode) and mode == Mode(0o700)
  else:
    S_ISSOCK(info.st_mode) and mode == Mode(0o600)

proc sessions*(): seq[int] =
  let directory = devDirectory(geteuid())
  if not privatePath(directory, directory = true):
    return
  for _, path in walkDir(directory):
    let (_, name, extension) = path.splitFile()
    if extension != ".sock" or name.len notin 1..10 or not name.allCharsInSet(Digits):
      continue
    let pid = parseBiggestInt(name)
    if pid in 1..int32.high and path == devSocketPath(geteuid(), int(pid)) and
        privatePath(path) and posix.kill(Pid(pid), 0) == 0:
      result.add int(pid)

proc screenshot*(pid, timeoutMs: int): tuple[width, height: int, png: string] =
  let path = devSocketPath(geteuid(), pid)
  if not privatePath(path.parentDir, directory = true) or not privatePath(path):
    raise newException(IOError, "No private LAME screenshot socket for PID " & $pid)
  let socket = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, nativesockets.IPPROTO_NONE,
    buffered = false)
  defer: socket.close()
  let started = getMonoTime()
  socket.getFd().setBlocking(false)
  socket.connectUnix(path)
  socket.send($ScreenshotCommand)
  var header: ScreenshotHeader
  if socket.recv(addr header[0], sizeof(header), timeoutMs) != sizeof(header):
    raise newException(IOError, "Incomplete screenshot header")
  if header[0] == 0 or header[1] == 0:
    raise newException(IOError, "Screen locked or primary display unavailable")
  if header[0] > MaxShmDimension or header[1] > MaxShmDimension or
      uint64(header[0]) * header[1] > MaxShmFrameBytes div sizeof(uint32):
    raise newException(IOError, "Invalid screenshot dimensions")
  let width = int(header[0])
  let height = int(header[1])
  var pixels = newString(width * height * sizeof(uint32))
  let remaining = timeoutMs - int((getMonoTime() - started).inMilliseconds)
  if remaining <= 0 or socket.recv(addr pixels[0], pixels.len, remaining) != pixels.len:
    raise newException(IOError, "Incomplete screenshot")
  (width, height, encodePng(header, pixels))
