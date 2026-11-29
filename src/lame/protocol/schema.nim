## Schema information shared by the offline scanner and the protocol dispatcher.

type
  ArgKind* = enum
    akInt = "int"
    akUint = "uint"
    akFixed = "fixed"
    akString = "string"
    akObject = "object"
    akNewId = "new_id"
    akArray = "array"
    akFd = "fd"

  ArgumentInfo* = object
    name*: string
    kind*: ArgKind
    nullable*: bool
    interfaceName*: string ## The XML interface, empty for an untyped object.
    enumName*: string ## Optional XML enum annotation on an integer.

  MessageInfo* = object
    name*: string
    opcode*: uint16
    since*: uint32
    isDestructor*: bool
    fdCount*: int
    args*: seq[ArgumentInfo] ## XML order. An untyped new_id has three wire values.

  InterfaceInfo* = object
    name*: string
    version*: uint32
    requests*, events*: seq[MessageInfo]
      ## Each direction has an independent opcode space.
