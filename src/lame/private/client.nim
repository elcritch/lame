## Protocol objects and request dispatch for one client connection.

when defined(nimony):
  {.feature: "lenientnils".}

import std/[options, tables]
import ../[protocol, shm, transport, wire]
when not defined(nimony):
  import ./errors
include ./errorpragmas

type
  SurfaceCommit* = object
    ## A new attachment on a core surface. Object IDs are local to the client.
    ## An empty frame means that the client detached its buffer.
    clientId*: uint64
    surfaceId*: uint32
    x*, y*: int32
    frame*: Option[ShmFrame]

  CommitHandler* = proc(commit: SurfaceCommit) {.closure, raises: [].}

  Kind = enum
    display = "wl_display"
    registry = "wl_registry"
    callback = "wl_callback"
    output = "wl_output"
    compositor = "wl_compositor"
    surface = "wl_surface"
    region = "wl_region"
    shmGlobal = "wl_shm"
    shmPool = "wl_shm_pool"
    buffer = "wl_buffer"

  Resource = ref object
    id, version: uint32
    case kind: Kind
    of shmPool:
      pool: ShmPool
    of buffer:
      storage: ShmBuffer
    of surface:
      attaching: bool
      pendingBuffer: Resource
      x, y: int32
      frameCallbacks: seq[uint32]
    else:
      discard

  Client* = ref object
    id: uint64
    nextObject: uint32
    transport*: Transport
    objects: Table[uint32, Resource]
    bufferedWork*, closing*: bool
    eof: bool

when defined(nimony):
  type ProtocolError = ref object of LameError
    objectId, code: uint32

else:
  type ProtocolError = object of CatchableError
    objectId, code: uint32

const
  globals = [compositor, shmGlobal, output]
  maxObjects = 4096
  requestsPerStep = 32

proc fail(objectId, code: uint32, message: string) {.lameRaises, noreturn.} =
  when defined(nimony):
    raise ProtocolError(msg: message, objectId: objectId, code: code)
  else:
    let error = newException(ProtocolError, message)
    error.objectId = objectId
    error.code = code
    raise error

proc register(
    c: Client, id: uint32, kind: Kind, version = 1'u32
): Resource {.lameRaises.} =
  if id == 0 or id > c.nextObject or id >= 0xff00_0000'u32 or id in c.objects:
    fail(1, 0, "invalid new object ID " & $id)
  if c.objects.len >= maxObjects:
    fail(1, 2, "client object limit reached")
  result = Resource(id: id, kind: kind, version: version)
  c.objects[id] = result
  if id == c.nextObject:
    inc c.nextObject

proc newClient*(id: uint64, transport: Transport): Client {.lameRaises.} =
  result = Client(id: id, nextObject: 1, transport: transport)
  discard result.register(1, display)

proc lookup(c: Client, id: uint32): Resource {.lameRaises.} =
  result = c.objects.getOrDefault(id)
  if result == nil:
    fail(1, 0, "unknown object " & $id)

proc nullable(c: Client, id: uint32, kind: Kind): Resource {.lameRaises.} =
  result = nil
  if id != 0:
    result = c.objects.getOrDefault(id)
    if result == nil or result.kind != kind:
      fail(1, 1, "expected " & $kind & " for object " & $id)

proc send(c: Client, event: WireMessage) {.lameRaises, inline.} =
  c.transport.enqueue(event.bytes, event.fds)

when defined(nimony):
  {.pragma: untypedTemplate, untyped.}
else:
  {.pragma: untypedTemplate.}

template decode(
    packet: IncomingMessage, decoder: untyped
): untyped {.untypedTemplate.} =
  decoder(packet.bytes, packet.fds)

proc retire(c: Client, id: uint32) {.lameRaises.} =
  c.objects.del(id)
  c.send encodeWlDisplayDeleteId(1, id)

proc bindGlobal(
    c: Client, packet: IncomingMessage, resource: Resource, width, height: int32
) {.lameRaises.} =
  let request = decodeWlRegistryBind(packet.bytes, packet.fds)
  if request.name == 0 or request.name > uint32(globals.len):
    fail(resource.id, 0, "unknown registry global " & $request.name)
  let kind = globals[int(request.name) - 1]
  if request.id.interfaceName != $kind or request.id.version != 1:
    fail(resource.id, 0, "invalid interface or version for " & $kind)
  let id = request.id.id
  discard c.register(id, kind, request.id.version)
  case kind
  of output:
    c.send encodeWlOutputGeometry(id, 0, 0, 0, 0, 0, "Lame", "Virtual output", 0)
    c.send encodeWlOutputMode(id, 3, width, height, 60_000)
  of shmGlobal:
    c.send encodeWlShmFormat(id, ShmArgb8888)
    c.send encodeWlShmFormat(id, ShmXrgb8888)
  else:
    discard

proc commitAttachment(
    c: Client, resource: Resource, onCommit: CommitHandler
) {.lameRaises.} =
  if not resource.attaching:
    return
  let attached = resource.pendingBuffer
  var commit =
    SurfaceCommit(clientId: c.id, surfaceId: resource.id, x: resource.x, y: resource.y)
  if attached != nil:
    # A client may destroy a buffer after attach and reuse its numeric ID.
    let live = c.objects.getOrDefault(attached.id) == attached
    try:
      commit.frame = some(readFrame(attached.storage))
    except ShmError as err:
      if live:
        fail(attached.id, err.code, err.msg)
      fail(1, 3, "unable to read a destroyed buffer: " & err.msg)
    if live:
      c.send encodeWlBufferRelease(attached.id)
  resource.attaching = false
  resource.pendingBuffer = nil
  if onCommit != nil:
    onCommit(commit)

proc handleSurface(
    c: Client,
    resource: Resource,
    name: string,
    packet: IncomingMessage,
    onCommit: CommitHandler,
) {.lameRaises.} =
  case name
  of "attach":
    let req = packet.decode(decodeWlSurfaceAttach)
    resource.pendingBuffer = c.nullable(req.buffer, buffer)
    resource.x = req.x
    resource.y = req.y
    resource.attaching = true
  of "commit":
    discard packet.decode(decodeWlSurfaceCommit)
    c.commitAttachment(resource, onCommit)
  of "damage":
    # The CPU reader copies the entire new attachment.
    discard packet.decode(decodeWlSurfaceDamage)
  of "set_input_region":
    discard c.nullable(packet.decode(decodeWlSurfaceSetInputRegion).region, region)
  of "set_opaque_region":
    discard c.nullable(packet.decode(decodeWlSurfaceSetOpaqueRegion).region, region)
  of "frame":
    let id = packet.decode(decodeWlSurfaceFrame).callback
    discard c.register(id, callback)
    # Core surfaces have no shell role yet. A hidden surface receives no repaint.
    resource.frameCallbacks.add(id)
  of "destroy":
    discard packet.decode(decodeWlSurfaceDestroy)
    for i in 0 ..< resource.frameCallbacks.len:
      c.retire(resource.frameCallbacks[i])
    c.retire(resource.id)
  else:
    fail(resource.id, 1, "unsupported wl_surface request")

proc dispatch(
    c: Client,
    resource: Resource,
    name: string,
    packet: IncomingMessage,
    width, height: int32,
    onCommit: CommitHandler,
) {.lameRaises.} =
  case resource.kind
  of display:
    if name == "sync":
      let id = packet.decode(decodeWlDisplaySync).callback
      discard c.register(id, callback)
      c.send encodeWlCallbackDone(id, 0)
      c.retire(id)
    else:
      let id = packet.decode(decodeWlDisplayGetRegistry).registry
      discard c.register(id, registry)
      for index, kind in globals:
        c.send encodeWlRegistryGlobal(id, uint32(index + 1), $kind, 1)
  of registry:
    c.bindGlobal(packet, resource, width, height)
  of compositor:
    if name == "create_surface":
      discard c.register(packet.decode(decodeWlCompositorCreateSurface).id, surface)
    else:
      discard c.register(packet.decode(decodeWlCompositorCreateRegion).id, region)
  of surface:
    c.handleSurface(resource, name, packet, onCommit)
  of region:
    # There is no input device or occlusion culling in the headless backend.
    case name
    of "add":
      discard packet.decode(decodeWlRegionAdd)
    of "subtract":
      discard packet.decode(decodeWlRegionSubtract)
    else:
      discard packet.decode(decodeWlRegionDestroy)
      c.retire(resource.id)
  of shmGlobal:
    let req = packet.decode(decodeWlShmCreatePool)
    c.register(req.id, shmPool).pool = initShmPool(req.fd, req.size)
  of shmPool:
    case name
    of "create_buffer":
      let req = packet.decode(decodeWlShmPoolCreateBuffer)
      c.register(req.id, buffer).storage = resource.pool.createBuffer(
        req.offset, req.width, req.height, req.stride, req.format
      )
    of "resize":
      resource.pool.resize(packet.decode(decodeWlShmPoolResize).size)
    else:
      discard packet.decode(decodeWlShmPoolDestroy)
      c.retire(resource.id)
  of buffer:
    discard packet.decode(decodeWlBufferDestroy)
    c.retire(resource.id)
  of callback, output:
    fail(resource.id, 1, "no requests at the bound version of " & $resource.kind)

proc dispatchAvailable(
    c: Client, width, height: int32, onCommit: CommitHandler
) {.lameRaises.} =
  c.bufferedWork = false
  for i in 0 ..< requestsPerStep:
    let header = c.transport.peekHeader()
    if header.isNone:
      break
    let h = header.get
    let resource = c.lookup(h.objectId)
    let info = requestInfo($resource.kind, h.opcode)
    if info.isNone or info.get.since > resource.version:
      fail(1, 1, "unknown request at the bound version of " & $resource.kind)
    let message = c.transport.popMessage(info.get.fdCount)
    if message.isNone:
      break
    let packet = message.get
    try:
      c.dispatch(resource, info.get.name, packet, width, height, onCommit)
    except ShmError as err:
      fail(resource.id, err.code, err.msg)
    except WireError as err:
      fail(1, 1, err.msg)
    finally:
      packet.closeFds()
    if i == requestsPerStep - 1:
      c.bufferedWork = true
  if c.eof and not c.bufferedWork:
    c.closing = true

proc service*(
    c: Client, readable: bool, width, height: int32, onCommit: CommitHandler
): bool =
  ## A fatal client error is delivered on its own connection only.
  try:
    if not c.closing:
      try:
        if readable and not c.eof and not c.bufferedWork:
          c.eof = not c.transport.readAvailable()
        c.dispatchAvailable(width, height, onCommit)
      except ProtocolError as err:
        c.closing = true
        c.bufferedWork = false
        c.objects.clear()
        c.send encodeWlDisplayError(1, err.objectId, err.code, err.msg)
      except WireError as err:
        c.closing = true
        c.bufferedWork = false
        c.objects.clear()
        c.send encodeWlDisplayError(1, 1, 1, err.msg)
    c.transport.flush()
    result = not c.closing or c.transport.wantsWrite
  except LameError:
    result = false
