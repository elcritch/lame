## Tile up to three root windows in each output's work area.

import std/os
when defined(nimony):
  import std/[cmdline, syncio]
  {.feature: "assumeSync".}
else:
  import lame/private/errors
import lame/[server, windowindex, windowmanager]
from lame/private/xdgshell import intersect
include ../src/lame/private/errorpragmas

type OutputWindows = object
  windows: array[3, ManagedWindow]
  count: int

proc fit(size: int64, maximum: int32): int64 =
  if maximum == 0:
    size
  else:
    min(size, int64(maximum))

func outputIndex(state: WindowManagerState, bounds: Rect): int =
  # Outputs are ordered primary first. Retain the first match on equal overlap.
  result = 0
  var largest = 0'i64
  for i in 0 ..< state.outputs.len:
    let overlap = intersect(bounds, state.outputs[i].bounds)
    # Logical output dimensions fit in int32, so the area fits in int64.
    let coverage = overlap.width * overlap.height
    if coverage > largest:
      result = i
      largest = coverage

proc tile(
    manager: WindowManagerClient, state: WindowManagerState, index: WindowIndex
) {.lameRaises.} =
  if state.locked or state.outputs.len == 0:
    return
  var groups = newSeq[OutputWindows](state.outputs.len)
  for window in index.values:
    if window.parentId != 0:
      continue
    let output = state.outputIndex(window.bounds)
    let count = groups[output].count
    if count < groups[output].windows.len:
      groups[output].windows[count] = window
      inc groups[output].count
  for output in 0 ..< state.outputs.len:
    let area = state.outputs[output].workArea
    if area.width < 1 or area.height < 1:
      continue
    let count = groups[output].count
    for i in 0 ..< count:
      let window = groups[output].windows[i]
      let offset = area.width * int64(i) div int64(count)
      let nextOffset = area.width * int64(i + 1) div int64(count)
      let width = fit(nextOffset - offset, window.maxWidth)
      let height = fit(area.height, window.maxHeight)
      if width < max(1, window.minWidth) or height < max(1, window.minHeight):
        continue
      let bounds = Rect(x: area.x + offset, y: area.y, width: width, height: height)
      if window.bounds != bounds and
          manager.place(state.revision, window.id, bounds) == placementStale:
        return

proc main() {.lameRaises.} =
  if paramCount() != 1:
    quit "Usage: lame-tiler absolute-window-manager-socket-path", 1
  let manager = connectWindowManager(paramStr(1))
  defer:
    manager.close()
  var index = default(WindowIndex)
  var revision = 0'u64
  while true:
    let state = manager.waitForOutputs(revision)
    index = index.indexedWindows(state)
    manager.tile(state, index)
    revision = state.revision

try:
  main()
except LameError as error:
  quit error.msg, 1
