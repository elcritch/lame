## Same-user System V segments for the MIT-SHM 1.1 image transfer requests.

when defined(nimony):
  {.feature: "lenientnils".}

const
  maxSegmentBytes = 64 * 1024 * 1024
  shmOpcode* = 128'u8
  shmCompletion* = 64'u8
  badShmSeg* = 128'u8

type
  IpcPermission {.importc: "struct ipc_perm", header: "<sys/shm.h>".} = object
    uid, cuid: cuint

  ShmInfo {.importc: "struct shmid_ds", header: "<sys/shm.h>".} = object
    permission {.importc: "shm_perm".}: IpcPermission
    size {.importc: "shm_segsz".}: csize_t

  X11Segment* = object
    id*: uint32
    size*: int
    data*: ptr UncheckedArray[byte]
    readOnly*: bool

let
  IpcStat {.importc: "IPC_STAT", header: "<sys/shm.h>".}: cint
  ShmReadOnly {.importc: "SHM_RDONLY", header: "<sys/shm.h>".}: cint

{.push header: "<sys/shm.h>", cdecl, raises: [].}
proc shmctl(id, cmd: cint, info: var ShmInfo): cint {.importc.}
proc shmat(id: cint, where: pointer, flags: cint): pointer {.importc.}
proc shmdt(where: pointer): cint {.importc.}
{.pop.}

proc effectiveUid*(): cuint {.importc: "geteuid", header: "<unistd.h>", raises: [].}
proc effectiveGid*(): cuint {.importc: "getegid", header: "<unistd.h>", raises: [].}

proc attachSegment*(segment: var X11Segment, id, shmid: uint32, readOnly: bool): bool =
  if shmid > uint32(high(cint)):
    return false
  var info = default(ShmInfo)
  let um = effectiveUid()
  if shmctl(cint(shmid), IpcStat, info) != 0 or info.permission.uid != um or
      info.permission.cuid != um or info.size == 0 or info.size > csize_t(maxSegmentBytes):
    return false
  let mapping = shmat(cint(shmid), nil, if readOnly: ShmReadOnly else: 0.cint)
  if mapping == nil or mapping == cast[pointer](high(uint)):
    return false
  segment = X11Segment(id: id, size: int(info.size), readOnly: readOnly,
                       data: cast[ptr UncheckedArray[byte]](mapping))
  true

proc detach*(segment: X11Segment) =
  if segment.data != nil:
    discard shmdt(cast[pointer](segment.data))

func contains*(segment: X11Segment, offset: uint32, size: int64): bool =
  offset mod 4 == 0 and int64(offset) + size <= int64(segment.size)
