## Wayland messages start with two native-endian 32-bit words.

import std/options

type MessageHeader* = object
  objectId*: uint32
  opcode*: uint16
  size*: uint16 ## Total length, including the header.

const HeaderSize* = 8

func peekHeader*(bytes: openArray[byte]): Option[MessageHeader] =
  ## Returns a header as soon as eight bytes are available, even if the payload
  ## is still arriving. Raises ValueError for an invalid message length.
  if bytes.len < HeaderSize:
    return none(MessageHeader)

  var words: array[2, uint32]
  copyMem(addr words[0], addr bytes[0], HeaderSize)
  let size = uint16(words[1] shr 16)
  if size < HeaderSize or size mod 4 != 0:
    raise newException(ValueError, "invalid Wayland message length: " & $size)

  some(
    MessageHeader(objectId: words[0], opcode: uint16(words[1] and 0xffff), size: size)
  )
