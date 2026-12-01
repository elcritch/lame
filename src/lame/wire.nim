## Native-endian Wayland messages and their out-of-band descriptors.

import std/[options, unicode]
when not defined(nimony):
  import ./private/errors
include ./private/errorpragmas

type
  MessageHeader* = object
    objectId*: uint32
    opcode*: uint16
    size*: uint16 ## Total length, including the header.

  WireMessage* = object
    ## One complete message. Descriptors are borrowed from the caller.
    bytes*: seq[byte]
    fds*: seq[cint]

  WireFixed* = distinct int32 ## Signed Wayland 24.8 fixed-point representation.

  DynamicNewId* = object ## An untyped new_id carries these three values on the wire.
    interfaceName*: string
    version*: uint32
    id*: uint32

const
  HeaderSize* = 8
  MaxMessageSize* = int(high(uint16)) and not 3

func peekHeader*(bytes: openArray[byte]): Option[MessageHeader] {.lameRaises.} =
  ## Returns a header as soon as eight bytes are available, even if the payload
  ## is still arriving. Raises ValueError for an invalid message length.
  if bytes.len < HeaderSize:
    return default(Option[MessageHeader])

  var words: array[2, uint32] = [0'u32, 0'u32]
  copyMem(addr words[0], addr bytes[0], HeaderSize)
  let size = uint16(words[1] shr 16)
  if int(size) < HeaderSize or size mod 4 != 0:
    failWire("invalid Wayland message length: " & $size)

  some(
    MessageHeader(objectId: words[0], opcode: uint16(words[1] and 0xffff), size: size)
  )

proc startRequest*(
    bytes: openArray[byte], fds: openArray[cint], opcode: uint16, fdCount: int
): int {.lameRaises.} =
  ## Checks the exact frame and its borrowed descriptor slice. Returns the
  ## byte offset of the first argument. Malformed input raises ValueError.
  let header = peekHeader(bytes)
  if header.isNone or int(header.get.size) != bytes.len:
    failWire("expected one complete Wayland request")
  if header.get.objectId == 0 or header.get.opcode != opcode:
    failWire("unexpected Wayland request header")
  if fds.len != fdCount:
    failWire("wrong number of Wayland file descriptors")
  for fd in fds:
    if fd < 0:
      failWire("invalid Wayland file descriptor")
  HeaderSize

proc finishRequest*(bytes: openArray[byte], pos: int) {.lameRaises.} =
  if pos != bytes.len:
    failWire("unexpected trailing Wayland arguments")

proc readUint*(bytes: openArray[byte], pos: var int): uint32 {.lameRaises.} =
  if pos < 0 or pos > bytes.len - 4:
    failWire("truncated Wayland argument")
  result = 0
  copyMem(addr result, addr bytes[pos], sizeof(result))
  inc(pos, 4)

proc readObjectId*(
    bytes: openArray[byte], pos: var int, nullable = false
): uint32 {.lameRaises.} =
  result = readUint(bytes, pos)
  if result == 0 and not nullable:
    failWire("null Wayland object ID")

proc paddedSize(length: int): int {.inline.} =
  # Callers bound length by the largest representable frame first.
  (length + 3) and not 3

proc readLength(bytes: openArray[byte], pos: var int): int {.lameRaises.} =
  let length = readUint(bytes, pos)
  if length > uint32(MaxMessageSize) or paddedSize(int(length)) > bytes.len - pos:
    failWire("Wayland argument length exceeds the frame")
  int(length)

proc validateString(value: string) {.lameRaises.} =
  if value.validateUtf8 != -1:
    failWire("invalid UTF-8 in Wayland string")
  # Nim 2.2's UTF-8 validator checks byte structure. Check Unicode scalar
  # values and their shortest encoding as well.
  var encodedSize = 0
  for rune in value.runes:
    let code = int32(rune)
    if code == 0 or code in 0xd800'i32 .. 0xdfff'i32 or code > 0x10ffff:
      failWire("invalid character in Wayland string")
    encodedSize += rune.size
  if encodedSize != value.len:
    failWire("overlong UTF-8 in Wayland string")

proc readNullableString*(
    bytes: openArray[byte], pos: var int
): Option[string] {.lameRaises.} =
  let length = readLength(bytes, pos)
  if length == 0:
    return default(Option[string])
  if bytes[pos + length - 1] != 0:
    failWire("unterminated Wayland string")
  var value = newString(length - 1)
  for i in 0 ..< value.len:
    value[i] = char(bytes[pos + i])
  validateString(value)
  inc(pos, paddedSize(length))
  some(value)

proc readString*(bytes: openArray[byte], pos: var int): string {.lameRaises.} =
  let value = readNullableString(bytes, pos)
  if value.isNone:
    failWire("null Wayland string")
  value.get

proc readArray*(bytes: openArray[byte], pos: var int): seq[byte] {.lameRaises.} =
  let length = readLength(bytes, pos)
  result = newSeq[byte](length)
  if length > 0:
    copyMem(addr result[0], addr bytes[pos], length)
  inc(pos, paddedSize(length))

proc readDynamicNewId*(
    bytes: openArray[byte], pos: var int
): DynamicNewId {.lameRaises.} =
  let interfaceName = readString(bytes, pos)
  let version = readUint(bytes, pos)
  result = DynamicNewId(
    interfaceName: interfaceName, version: version, id: readObjectId(bytes, pos)
  )

proc initWireMessage*(objectId: uint32, opcode: uint16): WireMessage {.lameRaises.} =
  ## Starts an outgoing message. Append its arguments and call finishMessage.
  if objectId == 0:
    failWire("null Wayland sender")
  result = WireMessage(bytes: newSeq[byte](HeaderSize))
  copyMem(addr result.bytes[0], addr objectId, sizeof(objectId))
  let word = uint32(opcode)
  copyMem(addr result.bytes[4], addr word, sizeof(word))

proc grow(msg: var WireMessage, count: int): int {.lameRaises.} =
  result = msg.bytes.len
  if result < HeaderSize or count > MaxMessageSize - result:
    failWire("Wayland message exceeds its size limit")
  msg.bytes.setLen(result + count)

proc addUint*(msg: var WireMessage, value: uint32) {.lameRaises.} =
  let pos = msg.grow(4)
  copyMem(addr msg.bytes[pos], addr value, sizeof(value))

proc addObjectId*(
    msg: var WireMessage, value: uint32, nullable = false
) {.lameRaises.} =
  if value == 0 and not nullable:
    failWire("null Wayland object ID")
  msg.addUint(value)

proc addString*(msg: var WireMessage, value: string) {.lameRaises.} =
  if value.len > MaxMessageSize - 1:
    failWire("Wayland string exceeds the frame size")
  validateString(value)
  let length = value.len + 1
  let pos = msg.grow(4 + paddedSize(length))
  let word = uint32(length)
  copyMem(addr msg.bytes[pos], addr word, sizeof(word))
  for i, character in value:
    msg.bytes[pos + 4 + i] = byte(character)
  # setLen initialized the terminator and padding to zero.

proc addNullableString*(msg: var WireMessage, value: Option[string]) {.lameRaises.} =
  if value.isSome:
    msg.addString(value.get)
  else:
    msg.addUint(0)

proc addArray*(msg: var WireMessage, value: openArray[byte]) {.lameRaises.} =
  if value.len > MaxMessageSize:
    failWire("Wayland array exceeds the frame size")
  let pos = msg.grow(4 + paddedSize(value.len))
  let length = uint32(value.len)
  copyMem(addr msg.bytes[pos], addr length, sizeof(length))
  if value.len > 0:
    copyMem(addr msg.bytes[pos + 4], addr value[0], value.len)

proc addFd*(msg: var WireMessage, fd: cint) {.lameRaises.} =
  if fd < 0:
    failWire("invalid Wayland file descriptor")
  msg.fds.add(fd)

proc finishMessage*(msg: var WireMessage) {.lameRaises.} =
  ## Writes the final length into the header. Descriptor arguments use no bytes.
  let size = msg.bytes.len
  if size < HeaderSize or size > MaxMessageSize or size mod 4 != 0:
    failWire("invalid Wayland message length")
  var word = 0'u32
  copyMem(addr word, addr msg.bytes[4], sizeof(word))
  word = (uint32(size) shl 16) or (word and 0xffff)
  copyMem(addr msg.bytes[4], addr word, sizeof(word))
