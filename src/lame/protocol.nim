## Server-side bindings for the Wayland core and stable xdg-shell protocols.
## Decoders validate one complete request and its borrowed file descriptors.
## Event encoders return a WireMessage ready to queue on a connection.

import std/options
import ./wire
import ./protocol/schema
include ./private/errorpragmas

export schema, WireMessage, WireFixed, DynamicNewId

include ./protocol/generated

func requestInfo*(interfaceName: string, opcode: uint16): Option[MessageInfo] =
  ## Looks up a request by its target interface and protocol opcode.
  let i = interfaceIndex(interfaceName)
  if i >= 0 and int(opcode) < interfaces[i].requests.len:
    return some(interfaces[i].requests[int(opcode)])
  default(Option[MessageInfo])

func eventInfo*(interfaceName: string, opcode: uint16): Option[MessageInfo] =
  ## Looks up an event by its sender interface and protocol opcode.
  let i = interfaceIndex(interfaceName)
  if i >= 0 and int(opcode) < interfaces[i].events.len:
    return some(interfaces[i].events[int(opcode)])
  default(Option[MessageInfo])
