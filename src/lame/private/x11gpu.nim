## DRI3 buffer import and copy-mode Present for the standalone DRM renderer.
## Included by x11.nim.

const
  dri3Opcode = 130'u8
  presentOpcode = 131'u8
  syncOpcode = 132'u8
  fixesOpcode = 133'u8
  badFence = 136'u8
  badRegion = 137'u8
  xrgb8888 = 0x34325258'u32
  argb8888 = 0x34325241'u32
  maxPresents = 8

proc dlopen(name: cstring, flags: cint): pointer {.importc, header: "<dlfcn.h>".}
proc dlsym(lib: pointer, name: cstring): pointer {.importc, header: "<dlfcn.h>".}
proc dlclose(lib: pointer): cint {.importc, header: "<dlfcn.h>".}
let rtldLocal {.importc: "RTLD_LOCAL", header: "<dlfcn.h>".}: cint
let rtldNow {.importc: "RTLD_NOW", header: "<dlfcn.h>".}: cint

proc enableDri3(s: X11Server, renderer: Renderer) =
  if renderer.dmaBuf.openRenderNode == nil or renderer.dmaBuf.formats.len == 0 or
      renderer.dmaBuf.snapshot == nil or renderer.read == nil or
      (renderer.dmaBuf.importPlanes == nil and renderer.dmaBuf.importImage == nil):
    return
  let fd = renderer.dmaBuf.openRenderNode(renderer.context)
  if fd < 0:
    return
  discard systemPosix.close(fd)
  let lib = dlopen("libxshmfence.so.1", rtldLocal or rtldNow)
  if lib == nil:
    return
  s.mapFence = cast[FenceMap](dlsym(lib, "xshmfence_map_shm"))
  s.unmapFence = cast[FenceUnmap](dlsym(lib, "xshmfence_unmap_shm"))
  s.queryFence = cast[FenceOp](dlsym(lib, "xshmfence_query"))
  s.triggerFence = cast[FenceOp](dlsym(lib, "xshmfence_trigger"))
  s.resetFence = cast[FenceReset](dlsym(lib, "xshmfence_reset"))
  if s.mapFence == nil or s.unmapFence == nil or s.queryFence == nil or
      s.triggerFence == nil or s.resetFence == nil:
    discard dlclose(lib)
  else:
    s.fenceLib = lib
    s.drm = true

func u64(data: openArray[byte], i: int): uint64 =
  uint64(data.u32(i)) or (uint64(data.u32(i + 4)) shl 32)

proc put64(data: var openArray[byte], i: int, n: uint64) =
  data.put32(i, uint32(n and 0xffff_ffff'u64))
  data.put32(i + 4, uint32(n shr 32))

proc genericEvent(p: Peer, data: var openArray[byte], kind: int, eid, window: uint32) =
  data[0] = 35
  data[1] = presentOpcode
  data.put16(2, int(p.serial))
  data.put32(4, uint32((data.len - 32) div 4))
  data.put16(8, kind)
  data.put32(12, eid)
  data.put32(16, window)
  try:
    p.transport.enqueue(data)
  except LameError:
    p.failed = true

proc configurePresent(s: X11Server, w: Window) =
  if not s.drm:
    return
  for slot in 0 ..< s.peers.len:
    let p = s.peers[slot]
    if p == nil: continue
    for i in 0 ..< p.presentSelections.len:
      let selection = p.presentSelections[i]
      if selection.window == w.xid and (selection.mask and 1) != 0:
        var data = default(array[40, byte])
        data.put16(20, w.x)
        data.put16(22, w.y)
        data.put16(24, w.width)
        data.put16(26, w.height)
        data.put16(32, w.width)
        data.put16(34, w.height)
        p.genericEvent(data, 0, selection.id, w.xid)

proc presentTime(): tuple[ust, msc: uint64] =
  # Copy-mode Present uses a monotonic 60 Hz clock for the virtual X screen.
  let ust = uint64(getMonoTime().ticks div 1_000)
  (ust, (ust * 60) div 1_000_000)

func scheduledMsc(current, target, divisor, remainder: uint64): uint64 =
  if target > current:
    return target
  if divisor == 0:
    return current
  let phase = current mod divisor
  let ahead = if phase < remainder: remainder - phase else: divisor - phase + remainder
  if ahead > high(uint64) - current: high(uint64) else: current + ahead

proc copyPresent(s: X11Server, scene: Scene, request: PresentRequest): bool =
  let w = s.window(request.window)
  if w == nil:
    return false
  let source = request.pixmap
  var frame = source.frame
  if source.gpu != nil:
    try:
      frame = scene.renderer.readFrame(source.gpu)
    except LameError:
      # Some imported layouts can be sampled but cannot back a framebuffer.
      let copy = scene.renderer.snapshotFrame(source.gpu)
      if copy == nil:
        return false
      try:
        frame = scene.renderer.readFrame(copy)
      except LameError:
        return false
  let dest = w.drawable
  let bounds = intersect(
    Rect(x: request.x, y: request.y, width: frame.width, height: frame.height),
    Rect(width: dest.frame.width, height: dest.frame.height))
  let clip = Clip(region: request.update)
  for row in int(bounds.y) ..< int(bounds.y + bounds.height):
    for col in int(bounds.x) ..< int(bounds.x + bounds.width):
      if clip.allows(col, row):
        let pixel = frame.pixels[(row - request.y) * frame.width + col - request.x]
        dest.frame.pixels[row * dest.frame.width + col] = pixel or opaque
  s.dirty(w)
  true

proc completePresent(s: X11Server, request: PresentRequest, shown: bool,
                     ust, msc: uint64) =
  if request.idle != nil:
    discard s.triggerFence(request.idle.mapping)
  for slot in 0 ..< s.peers.len:
    let p = s.peers[slot]
    if p == nil: continue
    for i in 0 ..< p.presentSelections.len:
      let selection = p.presentSelections[i]
      if selection.window != request.window: continue
      if request.pixmap != nil and (selection.mask and 4) != 0:
        var data = default(Packet)
        data.put32(20, request.serial)
        data.put32(24, request.pixmapId)
        data.put32(28, request.idleId)
        p.genericEvent(data, 2, selection.id, request.window)
      if (selection.mask and 2) != 0:
        var data = default(array[40, byte])
        data[10] = if request.pixmap == nil: 1'u8 else: 0'u8 # NotifyMSC or Pixmap
        data[11] = if shown: 0'u8 else: 2'u8 # Copy or Skip
        data.put32(20, request.serial)
        data.put64(24, ust)
        data.put64(32, msc)
        p.genericEvent(data, 1, selection.id, request.window)
  s.releaseDrawable(request.pixmap)

proc cancelPresents(s: X11Server, p: Peer, window: uint32) =
  for i in countdown(p.presents.high, 0):
    let request = p.presents[i]
    if window == 0 or request.window == window:
      if request.idle != nil:
        discard s.triggerFence(request.idle.mapping)
      s.releaseDrawable(request.pixmap)
      p.presents.delete(i)
  for i in countdown(p.presentSelections.high, 0):
    if window == 0 or p.presentSelections[i].window == window:
      p.presentSelections.delete(i)

proc servicePresents(s: X11Server, scene: Scene) =
  if not s.drm:
    return
  let (ust, msc) = presentTime()
  for slot in 0 ..< s.peers.len:
    let p = s.peers[slot]
    if p == nil or p.failed: continue
    for i in 0 ..< p.presents.len:
      let request = p.presents[i]
      if request.target > msc or
          (request.wait != nil and s.queryFence(request.wait.mapping) == 0):
        continue
      let shown = request.pixmap == nil or s.copyPresent(scene, request)
      s.completePresent(request, shown, ust, msc)
      p.presents.delete(i)
      break

proc presentTimeout*(s: X11Server, timeout: int32): int32 =
  result = timeout
  if s.drm:
    let (_, msc) = presentTime()
    for slot in 0 ..< s.peers.len:
      let p = s.peers[slot]
      if p == nil: continue
      for i in 0 ..< p.presents.len:
        let request = p.presents[i]
        # Poll shared-memory acquire fences once the request is due. A
        # distant target MSC can sleep until close to its deadline.
        let delay =
          if request.target > msc:
            int32(min(request.target - msc - 1, 60'u64) * 1000 div 60 + 1)
          elif request.wait != nil and s.queryFence(request.wait.mapping) == 0:
            2'i32
          else:
            0'i32
        if result < 0 or delay < result:
          result = delay

proc dispatchGpu(s: X11Server, p: Peer, scene: Scene, data: openArray[byte]) {.lameRaises.} =
  template require(test: bool, code: byte, bad = 0'u32) =
    if not test:
      p.error(code, bad)
      return
  template id(): uint32 = data.u32(4)
  template checkWindow(windowId: uint32) =
    require(s.window(windowId) != nil, 3, windowId)
  template replyVersion(major, minor: uint32) =
    var outp = p.packet(1)
    let requested = (data.u32(4), data.u32(8))
    if requested[0] < major or (requested[0] == major and requested[1] < minor):
      outp.put32(8, requested[0])
      outp.put32(12, requested[1])
    else:
      outp.put32(8, major)
      outp.put32(12, minor)
    p.transport.enqueue(outp)
  case data[0]
  of dri3Opcode:
    case data[1]
    of 0:
      require(data.len == 12, 16)
      replyVersion(1, 2)
    of 1:
      require(data.len == 12, 16)
      require(s.drawable(id) != nil, 9, id)
      require(data.u32(8) == 0, 2, data.u32(8))
      let renderer = scene.renderer
      let fd = renderer.dmaBuf.openRenderNode(renderer.context)
      require(fd >= 0, 10)
      defer: discard systemPosix.close(fd)
      var outp = p.packet(1)
      outp[1] = 1
      p.transport.enqueue(outp, [fd])
    of 2, 7: # PixmapFromBuffer(s)
      let multi = data[1] == 7
      require(data.len == (if multi: 64 else: 24), 16)
      require(s.available(p, id), 14, id)
      require(s.drawable(data.u32(8)) != nil, 9, data.u32(8))
      let count = if multi: int(data[12]) else: 1
      require(count in 1 .. 4, 2)
      let storage = p.transport.receiveDescriptors(count)
      let fds = storage.fds
      let depth = data[if multi: 52 else: 22]
      require(depth in [24'u8, 32] and data[if multi: 53 else: 23] == 32, 8)
      let width = data.u16(16)
      let height = data.u16(18)
      require(width > 0 and height > 0 and width <= maxWindowSize and
              height <= maxWindowSize and width * height <= maxDrawPixels, 2)
      require(s.pixmaps.len < maxPixmaps, 11)
      let modifier = if multi: data.u64(56) else: implicitModifier
      let fourcc = if depth == 24: xrgb8888 else: argb8888
      let renderer = scene.renderer
      # Some drivers advertise only implicit import and export linear BOs
      # with a modifier. Let EGL validate their explicit linear layout.
      require(int(renderer.dmaBuf.planeCount(fourcc, modifier)) == count or
              (modifier == linearModifier and count == 1 and
               renderer.dmaBuf.planeCount(fourcc, implicitModifier) == 1), 8)
      var planes: seq[DmaBufPlane] = @[]
      for i in 0 ..< count:
        let stride = if multi: data.u32(20 + i * 8) else: uint32(data.u16(20))
        let offset = if multi: data.u32(24 + i * 8) else: 0'u32
        let plane = DmaBufPlane(fd: fds[i], offset: offset, stride: stride)
        require(plane.validBounds(int32(width), int32(height), modifier, i == 0), 2)
        if not multi and data.u32(12) != 0:
          let endByte = uint64(height - 1) * uint64(stride) + uint64(width * 4)
          require(endByte <= uint64(data.u32(12)), 2)
        planes.add(plane)
      let gpu = renderer.importDmaBuf(int32(width), int32(height), fourcc, modifier, planes, 0)
      require(gpu != nil, 8)
      s.pixmaps.add(Drawable(id: id, depth: depth, gpu: gpu,
        frame: ShmFrame(width: width, height: height),
        gpuStorage: storage, planes: move(planes), modifier: modifier))
    of 3, 8: # Buffer(s)FromPixmap
      require(data.len == 8, 16)
      let pixmap = s.pixmap(id)
      require(pixmap != nil, 4, id)
      require(pixmap.gpu != nil, 8, id)
      let count = pixmap.planes.len
      var outp = p.packet(1)
      outp[1] = byte(count)
      if data[1] == 3:
        let stride = pixmap.planes[0].stride
        require(count == 1 and pixmap.planes[0].offset == 0 and
                stride <= 65535 and pixmap.modifier == implicitModifier, 8)
        outp.put32(8, uint32(pixmap.frame.height) * stride)
        outp.put16(12, pixmap.frame.width)
        outp.put16(14, pixmap.frame.height)
        outp.put16(16, int(stride))
        outp[18] = pixmap.depth
        outp[19] = 32
        p.transport.enqueue(outp, pixmap.gpuStorage.fds)
      else:
        var reply = newSeq[byte](32 + count * 8)
        outp.put32(4, uint32(count * 2))
        outp.put16(8, pixmap.frame.width)
        outp.put16(10, pixmap.frame.height)
        outp.put64(16, pixmap.modifier)
        outp[24] = pixmap.depth
        outp[25] = 32
        copyMem(addr reply[0], addr outp[0], outp.len)
        for i in 0 ..< count:
          reply.put32(32 + i * 4, pixmap.planes[i].stride)
          reply.put32(32 + count * 4 + i * 4, pixmap.planes[i].offset)
        p.transport.enqueue(reply, pixmap.gpuStorage.fds)
    of 4: # FenceFromFD
      require(data.len == 16, 16)
      require(s.drawable(id) != nil, 9, id)
      let fence = data.u32(8)
      require(s.available(p, fence), 14, fence)
      let fds = p.transport.receiveDescriptors(1)
      defer: fds.closeFds()
      require(p.fences.len < maxGraphics, 11)
      var status = default(Stat)
      let fd = fds.fds[0]
      require(fstat(fd, status) == 0 and status.st_size >= 4, 8)
      let mapping = s.mapFence(fd)
      require(mapping != nil, 8)
      if data[12] != 0:
        discard s.triggerFence(mapping)
      else:
        s.resetFence(mapping)
      p.fences.add((fence, SharedFence(mapping: mapping, unmap: s.unmapFence)))
    of 6: # GetSupportedModifiers
      require(data.len == 12, 16)
      checkWindow(id)
      var tail: seq[byte] = @[]
      if data[9] == 32 and data[8] in [24'u8, 32]:
        let fourcc = if data[8] == 24: xrgb8888 else: argb8888
        for i in 0 ..< scene.renderer.dmaBuf.formats.len:
          let format = scene.renderer.dmaBuf.formats[i]
          if format.fourcc == fourcc and format.modifier != implicitModifier:
            let pos = tail.len
            tail.setLen(pos + 8)
            tail.put64(pos, format.modifier)
      var outp = p.packet(1)
      outp.put32(12, uint32(tail.len div 8))
      p.reply(outp, tail)
    else:
      p.error(1)
  of presentOpcode:
    case data[1]
    of 0:
      require(data.len == 12, 16)
      replyVersion(1, 2)
    of 1, 2: # Pixmap or NotifyMSC
      let isPixmap = data[1] == 1
      require(data.len == (if isPixmap: 72 else: 40), 16)
      checkWindow(id)
      require(not s.window(id).inputOnly, 8, id)
      require(p.presents.len < maxPresents, 11)
      let offset = if isPixmap: 48 else: 16
      let divisor = data.u64(offset + 8)
      let remainder = data.u64(offset + 16)
      require((divisor == 0 and remainder == 0) or remainder < divisor, 2)
      let (_, msc) = presentTime()
      var request = PresentRequest(window: id, serial: data.u32(8),
        target: scheduledMsc(msc, data.u64(offset), divisor, remainder))
      if isPixmap:
        let pixmap = s.pixmap(data.u32(8))
        require(pixmap != nil, 4, data.u32(8))
        require(pixmap.depth == s.window(id).drawable.depth, 8, data.u32(8))
        require(data.u32(16) == 0 and data.u32(28) == 0, 8) # no valid region or CRTC
        require((data.u32(40) and not 15'u32) == 0, 2)
        let region = data.u32(20)
        if region != 0:
          let index = p.regionSlot(region)
          require(index >= 0, badRegion, region)
          request.update = p.regions[index].region
        let waitId = data.u32(32)
        if waitId != 0:
          let index = p.fenceSlot(waitId)
          require(index >= 0, badFence, waitId)
          request.wait = p.fences[index].fence
        request.idleId = data.u32(36)
        if request.idleId != 0:
          let index = p.fenceSlot(request.idleId)
          require(index >= 0, badFence, request.idleId)
          request.idle = p.fences[index].fence
        request.pixmapId = data.u32(8)
        request.serial = data.u32(12)
        request.x = data.s16(24)
        request.y = data.s16(26)
        request.pixmap = pixmap
        inc pixmap.retained
      p.presents.add(request)
    of 3: # SelectInput
      require(data.len == 16, 16)
      let window = data.u32(8)
      checkWindow(window)
      let mask = data.u32(12)
      require((mask and not 7'u32) == 0, 2, mask)
      let index = p.presentSlot(id)
      if index >= 0:
        require(p.presentSelections[index].window == window, 8)
        if mask == 0: p.presentSelections.delete(index)
        else: p.presentSelections[index].mask = mask
      elif mask != 0:
        require(s.available(p, id), 14, id)
        require(p.presentSelections.len < maxGraphics, 11)
        p.presentSelections.add(PresentSelection(id: id, window: window, mask: mask))
    of 4: # QueryCapabilities
      require(data.len == 8, 16)
      checkWindow(id)
      var outp = p.packet(1)
      outp.put32(8, 2) # Fence
      p.transport.enqueue(outp)
    else:
      p.error(1)
  of syncOpcode:
    case data[1]
    of 0: # Initialize (byte-sized version)
      require(data.len == 8, 16)
      var outp = p.packet(1)
      outp[8] = 3
      outp[9] = 1
      p.transport.enqueue(outp)
    of 15, 16, 17, 18:
      require(data.len == 8, 16)
      let i = p.fenceSlot(id)
      require(i >= 0, badFence, id)
      let mapping = p.fences[i].fence.mapping
      case data[1]
      of 15: discard s.triggerFence(mapping)
      of 16: s.resetFence(mapping)
      of 17: p.fences.delete(i)
      else:
        var outp = p.packet(1)
        outp[8] = byte(s.queryFence(mapping) != 0)
        p.transport.enqueue(outp)
    else: p.error(1)
  of fixesOpcode:
    case data[1]
    of 0:
      require(data.len == 12, 16)
      replyVersion(2, 0)
    of 5, 11: # CreateRegion and SetRegion
      require(data.len >= 8 and (data.len - 8) mod 8 == 0 and
              data.len <= 8 + maxClipRectangles * 8, 16)
      let i = p.regionSlot(id)
      if data[1] == 5:
        require(s.available(p, id), 14, id)
        require(p.regions.len < maxGraphics, 11)
      else:
        require(i >= 0, badRegion, id)
      let region = ClipRegion()
      for start in countup(8, data.len - 8, 8):
        region.rectangles.add(Rect(x: data.s16(start), y: data.s16(start + 2),
          width: data.u16(start + 4), height: data.u16(start + 6)))
      if i < 0: p.regions.add(GpuRegion(id: id, region: region))
      else: p.regions[i].region = region
    of 10:
      require(data.len == 8, 16)
      let i = p.regionSlot(id)
      require(i >= 0, badRegion, id)
      p.regions.delete(i)
    else: p.error(1)
  else: p.error(1)
