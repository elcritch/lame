## Single-threaded adapter for Neat VNC 1.x and AML 1.x.

when defined(nimony):
  {.feature: "lenientnils".}
  {.feature: "assumeSync".}
else:
  {.experimental: "views".}

import std/strutils
from lame/private/xdgshell import Rect
import lame/shm

type
  Aml {.importc: "struct aml", header: "<aml.h>".} = object
  Nvnc {.importc: "struct nvnc", header: "<neatvnc.h>".} = object
  NvncDisplay {.importc: "struct nvnc_display", header: "<neatvnc.h>".} = object
  NvncFrame {.importc: "struct nvnc_frame", header: "<neatvnc.h>".} = object
  VncClient* {.importc: "struct nvnc_client", header: "<neatvnc.h>".} = object
  VncButtonMask* {.importc: "enum nvnc_button_mask", header: "<neatvnc.h>".} =
    distinct cuint
  PixmanRegion {.importc: "pixman_region16_t", header: "<pixman.h>".} = object
  ClientCleanup* = proc(data: pointer) {.cdecl, raises: [].}
  KeyHandler* =
    proc(client: ptr VncClient, symbol: uint32, pressed: bool) {.cdecl, raises: [].}
  PointerHandler* = proc(client: ptr VncClient, x, y: uint16, buttons: VncButtonMask) {.
    cdecl, raises: []
  .}
  VncOutput* = object ## Owns the native output. Transfer it with `move`.
    loop: ptr Aml
    server: ptr Nvnc
    display: ptr NvncDisplay
    lastWidth, lastHeight: int

{.push header: "<aml.h>", cdecl, raises: [].}
proc newLoop(): nil ptr Aml {.importc: "aml_new".}
proc defaultLoop(): nil ptr Aml {.importc: "aml_get_default".}
proc setDefaultLoop(loop: nil ptr Aml) {.importc: "aml_set_default".}
proc loopFd(loop: ptr Aml): cint {.importc: "aml_loop_get_fd".}
proc pollLoop(loop: ptr Aml, timeout: int64): cint {.importc: "aml_poll".}
proc dispatchLoop(loop: ptr Aml) {.importc: "aml_dispatch".}
{.pop.}

{.push header: "<pixman.h>", cdecl, raises: [].}
proc initRect(
  region: ptr PixmanRegion, x, y: cint, width, height: cuint
) {.importc: "pixman_region_init_rect".}

proc finiRegion(region: ptr PixmanRegion) {.importc: "pixman_region_fini".}
{.pop.}

{.push header: "<neatvnc.h>", cdecl, raises: [].}
let normalStream {.importc: "NVNC_STREAM_NORMAL".}: cint
proc newServer(): nil ptr Nvnc {.importc: "nvnc_new".}
proc deleteServer(server: ptr Nvnc) {.importc: "nvnc_del".}
proc listenUnix(
  server: ptr Nvnc, path: cstring, stream: cint
): cint {.importc: "nvnc_listen_unix".}

proc setName(server: ptr Nvnc, name: cstring) {.importc: "nvnc_set_name".}
proc setServerData(
  server: ptr Nvnc, data: pointer, cleanup: ClientCleanup
) {.importc: "nvnc_set_userdata".}

proc getServerData(server: ptr Nvnc): pointer {.importc: "nvnc_get_userdata".}
proc clientServer(client: ptr VncClient): ptr Nvnc {.importc: "nvnc_client_get_server".}
proc firstClient(server: ptr Nvnc): nil ptr VncClient {.importc: "nvnc_client_first".}
proc closeClient(client: ptr VncClient) {.importc: "nvnc_client_close".}
proc setClientData(
  client: ptr VncClient, data: pointer, cleanup: ClientCleanup
) {.importc: "nvnc_client_set_userdata".}

proc setKeyHandler(
  server: ptr Nvnc, callback: KeyHandler
) {.importc: "nvnc_set_key_fn".}

proc setPointerHandler(
  server: ptr Nvnc, callback: PointerHandler
) {.importc: "nvnc_set_pointer_fn".}

proc newDisplay(x, y: uint16): nil ptr NvncDisplay {.importc: "nvnc_display_new".}
proc addDisplay(
  server: ptr Nvnc, display: ptr NvncDisplay
) {.importc: "nvnc_add_display".}

proc unrefDisplay(display: ptr NvncDisplay) {.importc: "nvnc_display_unref".}
proc newFrame(
  width, height: uint16, format: uint32, stride: uint16
): nil ptr NvncFrame {.importc: "nvnc_frame_new".}

proc getPixels(frame: ptr NvncFrame): pointer {.importc: "nvnc_frame_get_addr".}
proc setDamage(
  frame: ptr NvncFrame, region: ptr PixmanRegion
) {.importc: "nvnc_frame_set_damage".}

proc feedFrame(
  display: ptr NvncDisplay, frame: ptr NvncFrame
) {.importc: "nvnc_display_feed_frame".}

proc unrefFrame(frame: ptr NvncFrame) {.importc: "nvnc_frame_unref".}
{.pop.}

proc copyPixels(
  destination: pointer, source: ptr uint32, size: csize_t
): pointer {.importc: "memcpy", header: "<string.h>", cdecl, raises: [].}

proc clearPixels(
  destination: pointer, value: cint, size: csize_t
): pointer {.importc: "memset", header: "<string.h>", cdecl, raises: [].}

const xrgb8888 = 0x3432_5258'u32 # DRM fourcc XR24

var
  processLoop: nil ptr Aml
  loopInUse: bool

proc `=destroy`(output: VncOutput) =
  if output.server != nil:
    deleteServer(output.server)
  if output.display != nil:
    unrefDisplay(output.display)
  if output.loop != nil:
    loopInUse = false

proc `=wasMoved`(output: var VncOutput) =
  output.server = nil
  output.display = nil
  output.loop = nil
  output.lastWidth = 0
  output.lastHeight = 0

proc `=copy`(dest: var VncOutput, source: VncOutput) {.error.}
proc `=dup`(output: VncOutput): VncOutput {.error.}

proc close*(output: var VncOutput) =
  ## Disconnects clients before releasing the display. Keep
  ## callback context alive until this returns and call outside AML dispatch.
  let owned = move(output)
  discard owned

proc openOutput*(output: var VncOutput, name: cstring = "LAME VNC prototype"): bool =
  ## Neat VNC uses the process-wide AML default. Keep all calls on one thread.
  if output.loop != nil or loopInUse or defaultLoop() != processLoop:
    return false
  if processLoop == nil:
    processLoop = newLoop()
    if processLoop == nil:
      return false
    # A disconnected client's encoder can still schedule workers through the
    # default AML loop. Keep it alive for the process, including between servers.
    setDefaultLoop(processLoop)
  output.loop = processLoop
  loopInUse = true
  output.server = newServer()
  output.display = newDisplay(0, 0)
  if output.server == nil or output.display == nil:
    output.close()
    return false
  addDisplay(output.server, output.display)
  setName(output.server, name)
  true

proc listenPrivate*(output: VncOutput, path: string): bool =
  ## The caller provides a fresh path inside its private runtime directory.
  var address = path
  output.server != nil and path.startsWith("/") and
    listenUnix(output.server, address.toCString, normalStream) == 0

proc eventFd*(output: VncOutput): cint =
  if output.loop == nil:
    -1.cint
  else:
    loopFd(output.loop)

proc dispatch*(output: VncOutput) =
  if output.loop != nil and pollLoop(output.loop, 0) > 0:
    dispatchLoop(output.loop)

func isOpen*(output: VncOutput): bool =
  output.server != nil

proc hasViewers*(output: VncOutput): bool =
  output.isOpen() and firstClient(output.server) != nil

proc disconnectViewers*(output: VncOutput) =
  ## Close ready clients outside AML dispatch. Replace the cached framebuffer
  ## before the next dispatch to cover clients still in the handshake.
  if output.isOpen():
    while (let client = firstClient(output.server); client != nil):
      closeClient(client)

proc setInputHandlers*(
    output: VncOutput, context: pointer, key: KeyHandler, pointerEvent: PointerHandler
) =
  if output.server != nil:
    setServerData(output.server, context, nil)
    setKeyHandler(output.server, key)
    setPointerHandler(output.server, pointerEvent)

proc inputContext*(client: ptr VncClient): pointer =
  getServerData(clientServer(client))

proc onDisconnect*(client: ptr VncClient, context: pointer, callback: ClientCleanup) =
  setClientData(client, context, callback)

func validFrameSize*(width, height: int): bool =
  width > 0 and height > 0 and width <= int(high(int16)) and height <= int(high(int16)) and
    int64(width) * int64(height) <= int64(MaxShmFrameBytes div sizeof(uint32))

proc submitFrame(output: var VncOutput, frame: ptr NvncFrame, width, height: int) =
  feedFrame(output.display, frame)
  unrefFrame(frame)
  output.lastWidth = width
  output.lastHeight = height

proc publishBlack*(output: var VncOutput, width, height: int): bool =
  if output.display == nil or not validFrameSize(width, height):
    return false
  let frame = newFrame(uint16(width), uint16(height), xrgb8888, uint16(width))
  if frame == nil:
    return false
  discard clearPixels(getPixels(frame), 0, csize_t(width * height * sizeof(uint32)))
  output.submitFrame(frame, width, height)
  true

proc publish*(output: var VncOutput, snapshot: ShmFrame, damage = Rect()): bool =
  ## Copy into a Neat VNC allocation that it can hold through asynchronous
  ## encoding. LAME can discard or reuse its own snapshot after this call.
  let width = snapshot.width
  let height = snapshot.height
  if output.display == nil or not validFrameSize(width, height):
    return false
  let pixels = snapshot.packedPixels()
  if pixels.len == 0:
    return false
  # In Neat VNC 1.x, nvnc_frame_new takes the stride in pixels.
  let frame = newFrame(uint16(width), uint16(height), xrgb8888, uint16(width))
  if frame == nil:
    return false
  discard copyPixels(
    getPixels(frame), unsafeAddr pixels[0], csize_t(pixels.len * sizeof(uint32))
  )
  # First frames, size changes, and missing damage keep the default full
  # region. A fresh viewer's non-incremental request also gets the full frame.
  if width == output.lastWidth and height == output.lastHeight and damage.x >= 0 and
      damage.y >= 0 and damage.width > 0 and damage.height > 0 and
      damage.width <= int64(width) - damage.x and
      damage.height <= int64(height) - damage.y:
    var region = default(PixmanRegion)
    initRect(
      addr region,
      cint(damage.x),
      cint(damage.y),
      cuint(damage.width),
      cuint(damage.height),
    )
    setDamage(frame, addr region)
    finiRegion(addr region)
  output.submitFrame(frame, width, height)
  true
