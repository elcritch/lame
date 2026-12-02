## A level-triggered descriptor that wakes the compositor for RFB socket I/O.

import lame/private/posixcompat

when defined(linux):
  type EpollEvent {.importc: "struct epoll_event", header: "<sys/epoll.h>".} = object
    events: uint32

  {.push header: "<sys/epoll.h>".}
  let
    EPOLL_CLOEXEC {.importc.}: cint
    EPOLL_CTL_ADD {.importc.}: cint
    EPOLL_CTL_MOD {.importc.}: cint
    EPOLLIN {.importc.}: uint32
    EPOLLOUT {.importc.}: uint32

  proc epoll_create1(flags: cint): cint {.importc.}
  proc epoll_ctl(queue, operation, fd: cint, event: ptr EpollEvent): cint {.importc.}
  proc epoll_wait(
    queue: cint, events: ptr EpollEvent, count, timeout: cint
  ): cint {.importc.}

  {.pop.}

  proc openEvents*(): cint =
    epoll_create1(EPOLL_CLOEXEC)

  proc watch*(queue, fd: cint, write, added: bool): bool =
    var event = EpollEvent(events: EPOLLIN)
    if write:
      event.events = event.events or EPOLLOUT
    epoll_ctl(queue, (if added: EPOLL_CTL_MOD else: EPOLL_CTL_ADD), fd, addr event) == 0

  proc drain*(queue: cint) =
    var events = default(array[32, EpollEvent])
    discard epoll_wait(queue, addr events[0], cint(events.len), 0)

else:
  type KEvent {.importc: "struct kevent", header: "<sys/event.h>".} = object

  {.push header: "<sys/event.h>".}
  let
    EVFILT_READ {.importc.}: cshort
    EVFILT_WRITE {.importc.}: cshort
    EV_ADD {.importc.}: cushort
    EV_DELETE {.importc.}: cushort

  proc kqueue(): cint {.importc.}
  proc initEvent(
    event: ptr KEvent,
    fd: uint,
    filter: cshort,
    flags: cushort,
    fflags: cuint,
    data: int,
    userData: nil pointer,
  ) {.importc: "EV_SET".}

  proc kevent(
    queue: cint,
    changes: nil ptr KEvent,
    changesLen: cint,
    events: nil ptr KEvent,
    eventCount: cint,
    timeout: nil pointer,
  ): cint {.importc.}

  {.pop.}

  from std/posix/posix import Timespec

  proc openEvents*(): cint =
    result = kqueue()
    if result >= 0 and fcntl(result, F_SETFD, FD_CLOEXEC) < 0:
      discard close(result)
      result = -1

  proc watch*(queue, fd: cint, write, added: bool): bool =
    var change = default(KEvent)
    if not added:
      initEvent(addr change, uint(fd), EVFILT_READ, EV_ADD, 0, 0, nil)
      if kevent(queue, addr change, 1, nil, 0, nil) < 0:
        return false
      if not write:
        return true
    let flags = if write: EV_ADD else: EV_DELETE
    initEvent(addr change, uint(fd), EVFILT_WRITE, flags, 0, 0, nil)
    kevent(queue, addr change, 1, nil, 0, nil) == 0

  proc drain*(queue: cint) =
    var events = default(array[32, KEvent])
    var timeout = default(Timespec)
    discard kevent(queue, nil, 0, addr events[0], cint(events.len), addr timeout)
