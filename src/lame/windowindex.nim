## Persistent window inventory for an external manager's layout policies.

import std/sets
import thetos/sortedmap
from ./server import ManagedWindow
from ./windowmanager import WindowManagerState

type WindowIndex* = SortedMap[uint64, ManagedWindow]

export sortedmap.values, sortedmap.get, sortedmap.len

proc indexedWindows*(previous: WindowIndex, state: WindowManagerState): WindowIndex =
  ## Returns the new inventory in stable ID order. Previous versions remain
  ## readable; unchanged windows share storage across revisions.
  if state.locked or state.windows.len == 0:
    return initSortedMap[uint64, ManagedWindow]()
  result = previous
  for window in state.windows:
    if previous.getOrDefault(window.id) != window:
      result[window.id] = window
  if result.len > state.windows.len:
    var present = initHashSet[uint64]()
    for window in state.windows:
      present.incl(window.id)
    for id in previous.keys:
      if id notin present:
        result.del(id)
