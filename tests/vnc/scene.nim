import lame/shm

const
  width* = 8'u32
  height* = 4'u32
  desktopWidth* = 800
  desktopHeight* = 400

proc backdrop*(): ShmFrame =
  result = ShmFrame(
    width: desktopWidth,
    height: desktopHeight,
    pixels: newSeq[uint32](desktopWidth * desktopHeight),
  )
  for pixel in result.pixels.mitems:
    pixel = 0xff55_6677'u32

proc fixtureFrame*(stage: int): ShmFrame =
  result = ShmFrame(
    width: int(width), height: int(height), pixels: newSeq[uint32](int(width * height))
  )
  for y in 0 ..< int(height):
    for x in 0 ..< int(width):
      let red =
        if x < int(width) div 2:
          0x24'u32
        else:
          case stage
          of 1: 0xcc'u32
          of 2: 0x78'u32
          else: 0x24'u32
      result.pixels[y * int(width) + x] =
        0xff00_0000'u32 or (red shl 16) or (uint32(0x20 + 0x20 * y) shl 8) or
        uint32(0x11 + 0x10 * x)
