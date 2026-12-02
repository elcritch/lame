## Tile up to three root windows in the primary output's work area.

import std/os
when defined(nimony):
  import std/[cmdline, syncio]
  {.feature: "assumeSync".}
else:
  import lame/private/errors
import lame/[server, windowindex, windowmanager]
include ../src/lame/private/errorpragmas

proc fit(size: int64, maximum: int32): int64 =
  if maximum == 0:
    size
  else:
    min(size, int64(maximum))

proc tile(
    manager: WindowManagerClient, state: WindowManagerState, index: WindowIndex
) {.lameRaises.} =
  let area = state.workArea
  if state.locked or area.width < 1 or area.height < 1:
    return
  var windows = default(array[3, ManagedWindow])
  var count = 0
  for window in index.values:
    if window.parentId == 0:
      windows[count] = window
      inc count
      if count == windows.len:
        break
  for i in 0 ..< count:
    let window = windows[i]
    let offset = area.width * int64(i) div int64(count)
    let nextOffset = area.width * int64(i + 1) div int64(count)
    let width = fit(nextOffset - offset, window.maxWidth)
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
  var index = default(WindowIndex)
  var revision = 0'u64
  while true:
    let state = manager.waitForChange(revision)
    index = index.indexedWindows(state)
    manager.tile(state, index)
    revision = state.revision

try:
  main()
except LameError as error:
  quit error.msg, 1
