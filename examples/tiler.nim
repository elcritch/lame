## Tile up to two root windows in the primary output's work area.

import std/os
when defined(nimony):
  import std/[cmdline, syncio]
  {.feature: "assumeSync".}
else:
  import lame/private/errors
import lame/[server, windowmanager]
include ../src/lame/private/errorpragmas

proc fit(size: int64, maximum: int32): int64 =
  if maximum == 0:
    size
  else:
    min(size, int64(maximum))

proc tile(manager: WindowManagerClient, state: WindowManagerState) {.lameRaises.} =
  let area = state.workArea
  if state.locked or area.width < 1 or area.height < 1:
    return
  var windows = default(array[2, ManagedWindow])
  for window in state.windows:
    if window.parentId != 0:
      continue
    if windows[0].id == 0 or window.id < windows[0].id:
      windows[1] = windows[0]
      windows[0] = window
    elif windows[1].id == 0 or window.id < windows[1].id:
      windows[1] = window
  let split =
    if windows[1].id != 0:
      area.width div 2
    else:
      area.width
  for i in 0 ..< windows.len:
    let window = windows[i]
    if window.id == 0:
      break
    let offset = if i == 0: 0'i64 else: split
    let width = fit((if i == 0: split else: area.width - split), window.maxWidth)
    let height = fit(area.height, window.maxHeight)
    if width < max(1, window.minWidth) or height < max(1, window.minHeight):
      continue
    let bounds = Rect(x: area.x + offset, y: area.y, width: width, height: height)
    if window.bounds != bounds and
        manager.place(state.revision, window.id, bounds) == placementStale:
      break

proc main() {.lameRaises.} =
  if paramCount() != 1:
    quit "Usage: lame-tiler absolute-window-manager-socket-path", 1
  let manager = connectWindowManager(paramStr(1))
  defer:
    manager.close()
  var lastRevision = 0'u64
  while true:
    let state = manager.snapshot()
    if lastRevision != state.revision:
      manager.tile(state)
      lastRevision = state.revision
    sleep(100)

try:
  main()
except LameError as error:
  quit error.msg, 1
