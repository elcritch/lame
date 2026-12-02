## Launch an explicitly trusted helper with a private Wayland connection.

{.compile("waylandhelper.c", "-Wall -Wextra").}
{.passC: "-Iexamples".}

import std/oserrors
from std/posix/posix import Pid
import lame/private/oscompat
include ../src/lame/private/errorpragmas

type
  CChar {.importc: "char", nodecl.} = char
  HelperArg = nil ptr CChar

  WaylandHelper* = object
    pid: Pid

proc `=copy`(target: var WaylandHelper, source: WaylandHelper) {.error.}
proc `=dup`(helper: WaylandHelper): WaylandHelper {.error.}

{.push header: "waylandhelper.h", cdecl.}
proc spawnNative(
  argv: ptr HelperArg, display: cstring, fd: var cint, pid: var Pid
): cint {.importc: "lame_spawn_wayland_helper".}

proc reapNative(
  pid: Pid, success: var cint
): cint {.importc: "lame_reap_wayland_helper".}

proc stopNative(pid: Pid): cint {.importc: "lame_stop_wayland_helper".}
{.pop.}

proc launch*(
    helper: var WaylandHelper, executable, display: string, arguments: openArray[string]
): cint {.lameRaises.} =
  ## Returns an owned socket to attach to the display before serving requests.
  if helper.pid != 0 or executable.len == 0 or executable[0] != '/' or '\0' in executable or
      '\0' in display:
    failWire("start a new Wayland helper with an absolute executable path")
  var
    name = executable
    displayPath = display
    args = newSeq[string](arguments.len)
    argv = newSeq[HelperArg](arguments.len + 2)
  argv[0] = cast[HelperArg](name.toCString)
  for i in 0 ..< arguments.len:
    if '\0' in arguments[i]:
      failWire("invalid Wayland helper argument")
    args[i] = arguments[i]
    argv[i + 1] = cast[HelperArg](args[i].toCString)
  result = -1
  let status = spawnNative(addr argv[0], displayPath.toCString, result, helper.pid)
  if status != 0:
    failOs(OSErrorCode(status), "launch " & executable)

func running*(helper: WaylandHelper): bool =
  ## True while this handle owns a child that has yet to be reaped.
  helper.pid != 0

proc reap*(helper: var WaylandHelper, succeeded: var bool): bool {.lameRaises.} =
  ## True once, when an active helper has exited. Reports a zero exit status.
  succeeded = false
  if helper.pid == 0:
    return false
  var success = 0.cint
  let status = reapNative(helper.pid, success)
  if status < 0:
    failOs(OSErrorCode(-status), "reap Wayland helper")
  result = status == 1
  if result:
    helper.pid = 0
    succeeded = success != 0

proc reap*(helper: var WaylandHelper): bool {.lameRaises.} =
  ## True once, when an active helper has exited.
  var succeeded = false
  helper.reap(succeeded)

proc terminate*(helper: var WaylandHelper) =
  ## Stop and reap the child if it has not already been reaped.
  if helper.pid != 0 and stopNative(helper.pid) == 0:
    helper.pid = 0
