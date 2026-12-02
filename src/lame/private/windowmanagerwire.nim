## Versioned CBOR values for the private window manager socket.

import cborious
from ../server import ManagedOutput, ManagedWindow, OutputId, Rect
from ../windowcbor import encodeWindowInventory

export CborException

type
  WindowManagerState* = object
    revision*: uint64
    locked*: bool
    workArea*: Rect
    outputs*: seq[ManagedOutput]
    windows*: seq[ManagedWindow]

  PlacementStatus* = enum
    placementAccepted
    placementStale
    placementUnavailable
    placementLocked

  ManagerCommandKind* = enum
    requestState
    requestPlacement
    waitForState
    requestOutputState
    waitForOutputState

  ManagerCommand* = object
    kind*: ManagerCommandKind
    revision*, id*: uint64
    bounds*: Rect

const
  Version = 1'u64
  StateOpcode = 0'u64
  PlacementOpcode = 1'u64
  WaitOpcode = 2'u64
  OutputStateOpcode = 3'u64
  OutputWaitOpcode = 4'u64
  MaxManagerRequest* = 128
  MaxManagerResponse* = 4 * 1024 * 1024
  MaxOutputBytes = 80 # One array header, a uint32 ID, and two int64 rectangles.
  WindowOverhead = 256

when defined(nimony):
  {.pragma: wmCodecRaises, raises: CborException.}
else:
  {.pragma: wmCodecRaises.}

proc readArray(s: CborStream): int {.wmCodecRaises.} =
  let (major, ai) = s.readInitial()
  if major != CborMajor.Array:
    failCbor(CborException, "expected a window manager protocol array")
  s.readLength(ai)

proc readUint(s: CborStream): uint64 {.wmCodecRaises.} =
  let (major, ai) = s.readInitial()
  if major != CborMajor.Unsigned:
    failCbor(CborException, "expected an unsigned window manager integer")
  s.readAddInfo(ai)

proc readVersion(s: CborStream) {.wmCodecRaises.} =
  if s.readUint() != Version:
    failCbor(CborException, "unsupported window manager protocol version")

proc readBounds(s: CborStream): Rect {.wmCodecRaises.} =
  if s.readArray() != 4:
    failCbor(CborException, "expected four window coordinates")
  result = Rect()
  s.cborUnpack(result.x)
  s.cborUnpack(result.y)
  s.cborUnpack(result.width)
  s.cborUnpack(result.height)

proc packBounds(s: CborStream, rect: Rect) {.wmCodecRaises.} =
  s.cborPack([rect.x, rect.y, rect.width, rect.height])

proc requireEnd(s: CborStream) {.wmCodecRaises.} =
  if not cborIO(s.atEnd()):
    failCbor(CborException, "trailing window manager protocol data")

proc writePrefix(s: CborStream, count, opcode: uint64) {.wmCodecRaises.} =
  s.cborPackInt(count, CborMajor.Array)
  s.cborPack(Version)
  s.cborPack(opcode)

proc encodeStateRequest*(): string {.wmCodecRaises.} =
  let s = CborStream.init()
  s.writePrefix(2, StateOpcode)
  move s.data

proc encodeWaitRequest*(revision: uint64): string {.wmCodecRaises.} =
  let s = CborStream.init()
  s.writePrefix(3, WaitOpcode)
  s.cborPack(revision)
  move s.data

proc encodeOutputStateRequest*(): string {.wmCodecRaises.} =
  let s = CborStream.init()
  s.writePrefix(2, OutputStateOpcode)
  move s.data

proc encodeOutputWaitRequest*(revision: uint64): string {.wmCodecRaises.} =
  let s = CborStream.init()
  s.writePrefix(3, OutputWaitOpcode)
  s.cborPack(revision)
  move s.data

proc encodePlacementRequest*(
    revision, id: uint64, bounds: Rect
): string {.wmCodecRaises.} =
  let s = CborStream.init()
  s.writePrefix(5, PlacementOpcode)
  s.cborPack(revision)
  s.cborPack(id)
  s.packBounds(bounds)
  move s.data

proc decodeManagerCommand*(data: sink string): ManagerCommand {.wmCodecRaises.} =
  result = ManagerCommand()
  let s = CborStream.init(data)
  let count = s.readArray()
  s.readVersion()
  let opcode = s.readUint()
  if opcode == PlacementOpcode and count == 5:
    result.kind = requestPlacement
    result.revision = s.readUint()
    result.id = s.readUint()
    result.bounds = s.readBounds()
  elif opcode == WaitOpcode and count == 3:
    result.kind = waitForState
    result.revision = s.readUint()
  elif opcode == OutputStateOpcode and count == 2:
    result.kind = requestOutputState
  elif opcode == OutputWaitOpcode and count == 3:
    result.kind = waitForOutputState
    result.revision = s.readUint()
  elif opcode != StateOpcode or count != 2:
    failCbor(CborException, "invalid window manager command")
  s.requireEnd()

proc encodeManagerState*(
    state: WindowManagerState, revision: uint64, includeOutputs: bool
): string {.wmCodecRaises.} =
  # Reserve a conservative upper bound for each window's map and bounds.
  var remaining = MaxManagerResponse - 64
  if includeOutputs:
    if state.outputs.len > remaining div MaxOutputBytes:
      failCbor(CborException, "output inventory exceeds the response limit")
    remaining -= MaxOutputBytes * state.outputs.len
  for window in state.windows:
    remaining -= WindowOverhead + window.title.len + window.appId.len
    if remaining < 0:
      failCbor(CborException, "window inventory exceeds the response limit")
  let s = CborStream.init()
  s.writePrefix(6, if includeOutputs: OutputStateOpcode else: StateOpcode)
  s.cborPack(revision)
  s.cborPack(state.locked)
  if includeOutputs:
    s.cborPackInt(uint64(state.outputs.len), CborMajor.Array)
    for output in state.outputs:
      s.cborPackInt(3, CborMajor.Array)
      s.cborPack(output.id)
      s.packBounds(output.bounds)
      s.packBounds(output.workArea)
  else:
    s.packBounds(state.workArea)
  s.data.add(encodeWindowInventory(state.windows))
  move s.data

proc encodeManagerState*(
    state: WindowManagerState, includeOutputs = false
): string {.wmCodecRaises.} =
  encodeManagerState(state, state.revision, includeOutputs)

func validOutputAxis(origin, span, start, size: int64): bool =
  origin >= low(int32) and origin <= high(int32) and span > 0 and span <= high(int32) and
    start >= origin and start <= origin + span and size >= 0 and
    size <= origin + span - start

proc readOutputs(s: CborStream): seq[ManagedOutput] {.wmCodecRaises.} =
  let count = s.readArray()
  if count > MaxManagerResponse div MaxOutputBytes:
    failCbor(CborException, "too many outputs in manager state")
  result = @[]
  for i in 0 ..< count:
    if s.readArray() != 3:
      failCbor(CborException, "invalid window manager output")
    let id = s.readUint()
    if id == 0 or id > uint64(high(OutputId)):
      failCbor(CborException, "invalid window manager output ID")
    let bounds = s.readBounds()
    let workArea = s.readBounds()
    if not validOutputAxis(bounds.x, bounds.width, workArea.x, workArea.width) or
        not validOutputAxis(bounds.y, bounds.height, workArea.y, workArea.height):
      failCbor(CborException, "invalid window manager output geometry")
    result.add(ManagedOutput(id: OutputId(id), bounds: bounds, workArea: workArea))

proc decodeManagerState*(
    data: sink string, includeOutputs = false
): WindowManagerState {.wmCodecRaises.} =
  result = WindowManagerState()
  let s = CborStream.init(data)
  if s.readArray() != 6:
    failCbor(CborException, "invalid window manager state")
  s.readVersion()
  if s.readUint() != (if includeOutputs: OutputStateOpcode else: StateOpcode):
    failCbor(CborException, "expected window manager state")
  result.revision = s.readUint()
  s.cborUnpack(result.locked)
  if includeOutputs:
    result.outputs = s.readOutputs()
    if result.outputs.len != 0:
      result.workArea = result.outputs[0].workArea
  else:
    result.workArea = s.readBounds()
  let start = cborIO(s.getPosition())
  let count = s.readArray()
  if count > MaxManagerResponse div WindowOverhead:
    failCbor(CborException, "too many windows in manager state")
  cborIO(s.setPosition(start))
  result.windows = s.unpack(seq[ManagedWindow])
  s.requireEnd()

proc encodePlacementStatus*(status: PlacementStatus): string {.wmCodecRaises.} =
  let s = CborStream.init()
  s.writePrefix(3, PlacementOpcode)
  s.cborPack(uint64(ord(status)))
  move s.data

proc decodePlacementStatus*(data: sink string): PlacementStatus {.wmCodecRaises.} =
  let s = CborStream.init(data)
  if s.readArray() != 3:
    failCbor(CborException, "invalid window placement response")
  s.readVersion()
  if s.readUint() != PlacementOpcode:
    failCbor(CborException, "expected window placement status")
  let status = s.readUint()
  if status > uint64(ord(high(PlacementStatus))):
    failCbor(CborException, "invalid window placement status")
  s.requireEnd()
  PlacementStatus(status)
