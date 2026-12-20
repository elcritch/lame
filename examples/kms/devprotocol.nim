## Private local transport between standalone and the stdio MCP adapter.
## One 'S' request per connection. The native-endian header is followed by
## width * height XRGB8888 pixels. A zero-sized reply means unavailable.
const ScreenshotCommand* = 'S'
type ScreenshotHeader* = array[2, uint32]

proc devDirectory*(uid: cuint): string =
  "/tmp/lame-dev-" & $uid

proc devSocketPath*(uid: cuint, pid: int): string =
  devDirectory(uid) & "/" & $pid & ".sock"
