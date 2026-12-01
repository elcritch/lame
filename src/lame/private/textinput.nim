## State shared by the downstream text-input server and the upstream host client.

when defined(nimony):
  {.feature: "lenientnils".}

import std/options
include ./errorpragmas

type
  TextSurrounding* = object
    text*: string
    cursor*, anchor*: int32

  TextContent* = object
    hint*, purpose*: uint32

  TextRectangle* = object
    x*, y*, width*, height*: int32

  TextInputFields* = object
    surrounding*: Option[TextSurrounding]
    content*: Option[TextContent]
    rectangle*: Option[TextRectangle]
    changeCause*: uint32

  TextInputUpdate* = object
    ## Generation zero represents a seat with no enabled text input.
    generation*: uint64
    serial*: uint32
    fields*: TextInputFields

  TextInputBatch* = object
    ## One upstream edit transaction, addressed to a downstream generation.
    generation*: uint64
    serial*: uint32
    hasPreedit*, hasCommit*, hasDelete*: bool
    preedit*, committed*: Option[string]
    cursorBegin*, cursorEnd*: int32
    beforeLength*, afterLength*: uint32

  TextInputHandler* = proc(batch: TextInputBatch) {.closure, lameRaises.}

  TextInputAction* = enum
    textInputUnchanged
    textInputEnable
    textInputDisable

  TextInputObject* = ref object
    clientId*: uint64
    id*, firstSerial*: uint32
    update*: TextInputUpdate
    pending*: TextInputFields
    action*: TextInputAction

func nextTextInputSerial*(serial: uint32): uint32 =
  if serial == high(uint32):
    0'u32
  else:
    serial + 1'u32

func scaleExtent(
    position, extent: int32, source, destination: int
): tuple[start, size: int32] =
  let start = int64(position) * int64(destination)
  let finish = (int64(position) + int64(extent)) * int64(destination)
  let divisor = int64(source)
  let floor = (start - (if start < 0: divisor - 1 else: 0)) div divisor
  let ceil = (finish + (if finish >= 0: divisor - 1 else: 0)) div divisor
  (
    int32(clamp(floor, int64(low(int32)), int64(high(int32)))),
    if extent > 0:
      int32(clamp(ceil - floor, 0'i64, int64(high(int32))))
    else:
      0'i32,
  )

func scaleRectangle*(
    rectangle: TextRectangle, fromWidth, fromHeight, toWidth, toHeight: int
): TextRectangle =
  let x = scaleExtent(rectangle.x, rectangle.width, fromWidth, toWidth)
  let y = scaleExtent(rectangle.y, rectangle.height, fromHeight, toHeight)
  TextRectangle(x: x.start, y: y.start, width: x.size, height: y.size)

func containsSerial*(input: TextInputObject, serial: uint32): bool =
  const period = 1'u64 shl 32
  let start = uint64(input.firstSerial)
  let span = (uint64(input.update.serial) + period - start) mod period
  (uint64(serial) + period - start) mod period <= span

type
  TextCommit = tuple[upstream, downstream: uint32, generation: uint64]

  TextInputSerials* = object
    upstream: uint32
    # Keep a bounded history for done events referring to older field updates.
    entries: array[64, TextCommit]

proc record*(serials: var TextInputSerials, update: TextInputUpdate) =
  serials.upstream = nextTextInputSerial(serials.upstream)
  serials.entries[int(serials.upstream mod 64'u32)] =
    (serials.upstream, update.serial, update.generation)

proc forgetPending*(serials: var TextInputSerials) =
  serials.entries = default(typeof(serials.entries))

func resolve*(
    serials: TextInputSerials, serial: uint32, batch: var TextInputBatch
): bool =
  let entry = serials.entries[int(serial mod 64'u32)]
  if entry.upstream == serial and entry.generation != 0:
    batch.generation = entry.generation
    batch.serial = entry.downstream
    return true
  false
