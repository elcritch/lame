## X11 core, RENDER and MIT-SHM request dispatch. Included by x11.nim so the
## dispatcher can use the server's private resource and drawing operations.

proc dispatch(s: X11Server, p: Peer, scene: Scene, data: openArray[byte]) {.lameRaises.} =
  template require(test: bool, code: byte, bad = 0'u32) =
    if not test:
      p.error(code, bad)
      return

  template id(): uint32 = data.u32(4)
  template windowRequest(size: int): Window =
    block:
      require(data.len == size, 16)
      let target = s.window(id)
      require(target != nil, 3, id)
      target
  template drawableAt(offset: int, withPixels = true): Drawable =
    block:
      let resource = data.u32(offset)
      let target = s.drawable(resource)
      require(target != nil, 9, resource)
      when withPixels:
        require(target.gpu == nil, 8, resource)
        if resource == root:
          require(s.sizeRoot(s.window(root)), 11)
      target
  template gcAt(offset: int): GraphicsContext =
    block:
      let resource = data.u32(offset)
      let index = p.gcSlot(resource)
      require(index >= 0, 13, resource)
      p.graphics[index]

  template backgroundAt(w: Window, offset: int, mask: uint32): Drawable =
    block:
      require(not w.inputOnly or (mask and 3) == 0, 8)
      let pixmapId = data.value(offset, mask, 1, 0)
      var tile: Drawable = nil
      if pixmapId > 1:
        tile = s.pixmap(pixmapId)
        require(tile != nil, 4, pixmapId)
        require(tile.gpu == nil and tile.depth == w.drawable.depth, 8, pixmapId)
      tile

  template windowColormap(inputOnly: bool, requested, inherited: uint32): uint32 =
    block:
      let resource = requested
      require(not inputOnly or resource == 0, 8)
      require(resource == 0 or s.colormapExists(resource), 12, resource)
      if inputOnly: 0'u32
      elif resource == 0: inherited
      else: resource

  case data[0]
  of 1: # CreateWindow
    require(data.len >= 32, 16)
    require(s.available(p, id), 14, id)
    require(s.windows.len < maxWindows, 11)
    let parent = s.window(data.u32(8))
    require(parent != nil, 3, data.u32(8))
    let width = data.u16(16)
    let height = data.u16(18)
    let border = data.u16(20)
    let class = data.u16(22)
    let inputOnly = class == 2 or (class == 0 and parent.inputOnly)
    require(width > 0 and height > 0, 2)
    require(class <= 2 and (inputOnly or not parent.inputOnly), 8)
    require((not inputOnly or (data[1] == 0 and border == 0)) and
      data[1] in [0'u8, 24] and data.u32(24) in [0'u32, visual], 8)
    require(roomForWindow(width, height, border), 11)
    let mask = data.u32(28)
    require(validValues(mask, 0x7fff, data.len, 32), 16)
    let mapId = windowColormap(inputOnly, data.value(32, mask, 8192, 0), parent.colorMapId)
    let d = Drawable(id: id, depth: if inputOnly: 0 else: 24)
    let w = Window(drawable: d, parent: parent.xid, x: data.s16(12), y: data.s16(14),
      width: width, height: height, border: border, colorMapId: mapId)
    w.inputOnly = inputOnly
    let tile = backgroundAt(w, 32, mask)
    w.setAttributes(data, 32, mask, p.slot)
    if not inputOnly:
      s.setBackground(w, mask, data.value(32, mask, 1, 0), data.value(32, mask, 2, 0), tile)
      if not s.newImage(d, width, height, opaque):
        s.releaseDrawable(w.tile)
        p.error(11)
        return
      s.paintNewArea(w, 0, 0)
    parent.children.add(id)
    s.windows.add(w)
    var message = default(Packet)
    message[0] = 16
    message.put32(4, parent.xid)
    message.put32(8, id)
    message.put16(12, w.x)
    message.put16(14, w.y)
    message.put16(16, width)
    message.put16(18, height)
    message.put16(20, border)
    message[22] = byte(w.overrideRedirect)
    s.broadcast(parent, substructureMask, message)
  of 2: # ChangeWindowAttributes
    require(data.len >= 12, 16)
    let w = s.window(id)
    require(w != nil, 3, id)
    let mask = data.u32(8)
    require(validValues(mask, 0x7fff, data.len, 12), 16)
    let events = data.value(12, mask, 2048, w.selections[p.slot])
    require(not w.exclusiveConflict(p.slot, events), 10)
    var mapId = w.colorMapId
    if (mask and 8192) != 0:
      let parent = s.window(w.parent)
      mapId = windowColormap(w.inputOnly, data.value(12, mask, 8192, 0),
        if parent == nil: colormap else: parent.colorMapId)
    let tile = backgroundAt(w, 12, mask)
    s.setBackground(w, mask, data.value(12, mask, 1, 0), data.value(12, mask, 2, 0), tile)
    w.setAttributes(data, 12, mask, p.slot)
    w.colorMapId = mapId
    if id != root:
      s.dirty(w)
  of 3: # GetWindowAttributes
    let w = windowRequest(8)
    var outp = p.packet(1)
    outp.put32(8, visual)
    outp.put16(12, if w.inputOnly: 2 else: 1)
    outp.put32(16, high(uint32))
    outp[25] = 1
    outp[26] = if not w.mapped: 0'u8 elif s.viewable(w): 2'u8 else: 1'u8
    outp[27] = byte(w.overrideRedirect)
    outp.put32(28, w.colorMapId)
    var mask = 0'u32
    for selectedIndex in 0 ..< w.selections.len:
      let selected = w.selections[selectedIndex]
      mask = mask or selected
    var extra = default(array[12, byte])
    extra.put32(0, mask)
    extra.put32(4, w.selections[p.slot])
    extra.put16(8, int(w.doNotPropagate and 65535))
    p.reply(outp, extra)
  of 4, 5: # DestroyWindow, DestroySubwindows
    let w = windowRequest(8)
    if data[0] == 5:
      while w.children.len > 0:
        s.destroy(scene, s.window(w.children[^1]))
    elif id != root:
      s.destroy(scene, w)
  of 6: # ChangeSaveSet
    let w = windowRequest(8)
    require(w.xid != root and owner(id) != p.slot, 8, id)
    require(data[1] <= 1, 2, uint32(data[1]))
    if data[1] == 0 and id notin p.saveSet:
      p.saveSet.add(id)
    elif data[1] == 1:
      for i in 0 ..< p.saveSet.len:
        let entry = p.saveSet[i]
        if entry == id:
          p.saveSet.delete(i)
          break
  of 7: # ReparentWindow
    let w = windowRequest(16)
    let parent = s.window(data.u32(8))
    require(parent != nil, 3, data.u32(8))
    require(id != root and (w.inputOnly or not parent.inputOnly), 8, id)
    var ancestor = parent
    while ancestor != nil:
      require(ancestor != w, 8, id)
      ancestor = s.window(ancestor.parent)
    s.reparent(scene, w, parent, data.s16(12), data.s16(14))
  of 8, 9, 10, 11: # MapWindow, MapSubwindows, UnmapWindow, UnmapSubwindows
    let w = windowRequest(8)
    let mapped = data[0] <= 9
    let targets = if data[0] mod 2 == 0: @[id] else: w.children
    for target in targets:
      let child = s.window(target)
      if target == root or child.mapped == mapped:
        continue
      let manager = if mapped: s.redirect(child, p) else: nil
      if manager != nil:
        var message = default(Packet)
        message[0] = 20
        message.put32(4, child.parent)
        message.put32(8, target)
        manager.event(message)
      else:
        s.setMapped(child, mapped)
  of 12: # ConfigureWindow
    require(data.len >= 12, 16)
    let w = s.window(id)
    require(w != nil, 3, id)
    let mask = uint32(data.u16(8))
    require(validValues(mask, 127, data.len, 12), 16)
    if id == root:
      return
    let x = cast[int16](uint16(data.value(12, mask, 1, cast[uint32](int32(w.x))) and 65535)).int
    let y = cast[int16](uint16(data.value(12, mask, 2, cast[uint32](int32(w.y))) and 65535)).int
    let width = int(data.value(12, mask, 4, uint32(w.width)) and 65535)
    let height = int(data.value(12, mask, 8, uint32(w.height)) and 65535)
    let border = int(data.value(12, mask, 16, uint32(w.border)) and 65535)
    let sibling = data.value(12, mask, 32, 0)
    let stack = data.value(12, mask, 64, 0)
    require(width > 0 and height > 0 and stack <= 4, 2)
    require(roomForWindow(width, height, border), 11)
    if sibling != 0:
      let other = s.window(sibling)
      require(other != nil, 3, sibling)
      require(other.parent == w.parent and other != w and (mask and 64) != 0, 8, sibling)
    var message = default(Packet)
    message.put32(12, sibling)
    message.put16(16, x)
    message.put16(18, y)
    message.put16(20, width)
    message.put16(22, height)
    message.put16(24, border)
    let manager = s.redirect(w, p)
    if manager != nil:
      message[0] = 23
      message[1] = byte(stack)
      message.put32(4, w.parent)
      message.put32(8, id)
      message.put16(26, int(mask))
      manager.event(message)
    else:
      let resized = w.width != width or w.height != height
      let oldWidth = w.width
      let oldHeight = w.height
      require(not resized or w.inputOnly or s.newImage(w.drawable, width, height, opaque), 11)
      w.x = x
      w.y = y
      w.width = width
      w.height = height
      w.border = border
      if resized and not w.inputOnly:
        s.paintNewArea(w, oldWidth, oldHeight)
      if (mask and 64) != 0:
        s.restack(scene, w, s.window(w.parent), sibling, stack in [1'u32, 3])
      s.dirty(w)
      message[0] = 22
      message[26] = byte(w.overrideRedirect)
      s.notifyStructure(w, message)
      s.configurePresent(w)
      if resized:
        s.expose(w)
  of 14: # GetGeometry
    require(data.len == 8, 16)
    let w = s.window(id)
    var outp = p.packet(1)
    outp.put32(8, root)
    if w != nil:
      outp[1] = w.drawable.depth
      outp.put16(12, w.x)
      outp.put16(14, w.y)
      outp.put16(16, w.width)
      outp.put16(18, w.height)
      outp.put16(20, w.border)
    else:
      let d = drawableAt(4, withPixels = false)
      outp[1] = d.depth
      outp.put16(16, d.frame.width)
      outp.put16(18, d.frame.height)
    p.transport.enqueue(outp)
  of 15: # QueryTree
    let w = windowRequest(8)
    var outp = p.packet(1)
    outp.put32(8, root)
    outp.put32(12, w.parent)
    outp.put16(16, w.children.len)
    var extra = newSeq[byte](w.children.len * 4)
    for i in 0 ..< w.children.len:
      let child = w.children[i]
      extra.put32(4 * i, child)
    p.reply(outp, extra)
  of 16: # InternAtom
    require(data.len >= 8 and 8 + padded(data.u16(4)) == data.len, 16)
    let name = data.fieldString(8, data.u16(4))
    var atom = 0'u32
    for i in 0 ..< s.atoms.len:
      let existing = s.atoms[i]
      if existing == name:
        atom = uint32(i + 1)
        break
    if atom == 0 and data[1] == 0:
      require(s.atoms.len < maxAtoms and name.len <= 255, 11)
      s.atoms.add(name)
      atom = uint32(s.atoms.len)
    var outp = p.packet(1)
    outp.put32(8, atom)
    p.transport.enqueue(outp)
  of 17: # GetAtomName
    require(data.len == 8, 16)
    require(s.atomExists(id), 5, id)
    let name = s.atoms[int(id) - 1]
    var outp = p.packet(1)
    outp.put16(8, name.len)
    var extra = newSeq[byte](name.len)
    for i, ch in name:
      extra[i] = byte(ch)
    p.reply(outp, extra)
  of 18: # ChangeProperty
    require(data.len >= 24, 16)
    let w = s.window(id)
    require(w != nil, 3, id)
    let atom = data.u32(8)
    let kind = data.u32(12)
    require(s.atomExists(atom), 5, atom)
    require(s.atomExists(kind), 5, kind)
    let format = data[16]
    let mode = data[1]
    require(format in [8'u8, 16, 32] and mode <= 2, 2)
    let count = int64(data.u32(20)) * int64(format div 8)
    require(count <= maxRequest and 24 + padded(int(count)) == data.len, 16)
    let index = w.propertySlot(atom)
    var previous = default(Property)
    if index >= 0:
      previous = w.properties[index]
      require(mode == 0 or (previous.kind == kind and previous.format == format), 8)
    else:
      require(w.properties.len < maxProperties, 11)
    let total = int(count) + (if mode == 0: 0 else: previous.bytes.len)
    require(total <= maxPropertyBytes - s.propertyBytes + previous.bytes.len, 11)
    var property = Property(atom: atom, kind: kind, format: format)
    if mode == 2:
      for b in previous.bytes:
        property.bytes.add(b)
    for i in 0 ..< int(count):
      property.bytes.add(data[24 + i])
    if mode == 1:
      for b in previous.bytes:
        property.bytes.add(b)
    s.propertyBytes += total - previous.bytes.len
    if index >= 0:
      w.properties[index] = move(property)
    else:
      w.properties.add(move(property))
    s.propertyEvent(w, atom, false)
  of 19: # DeleteProperty
    let w = windowRequest(12)
    let atom = data.u32(8)
    require(s.atomExists(atom), 5, atom)
    let index = w.propertySlot(atom)
    if index >= 0:
      s.deleteProperty(w, index)
  of 20: # GetProperty
    let w = windowRequest(24)
    let atom = data.u32(8)
    let requested = data.u32(12)
    require(s.atomExists(atom), 5, atom)
    require(requested == 0 or s.atomExists(requested), 5, requested)
    let index = w.propertySlot(atom)
    var outp = p.packet(1)
    if index < 0:
      p.transport.enqueue(outp)
    else:
      let property = w.properties[index]
      outp[1] = property.format
      outp.put32(8, property.kind)
      if requested != 0 and requested != property.kind:
        outp.put32(12, uint32(property.bytes.len))
        p.transport.enqueue(outp)
      else:
        let first = int64(data.u32(16)) * 4
        require(first <= property.bytes.len, 2, data.u32(16))
        let count = int(min(int64(data.u32(20)) * 4, int64(property.bytes.len) - first))
        let remaining = property.bytes.len - int(first) - count
        outp.put32(12, uint32(remaining))
        outp.put32(16, uint32(count div int(property.format div 8)))
        if count == 0:
          p.transport.enqueue(outp)
        else:
          p.reply(outp, property.bytes.toOpenArray(int(first), int(first) + count - 1))
        if remaining == 0 and data[1] != 0:
          s.deleteProperty(w, index)
  of 21: # ListProperties
    let w = windowRequest(8)
    var outp = p.packet(1)
    var extra = newSeq[byte](w.properties.len * 4)
    outp.put16(8, w.properties.len)
    for i in 0 ..< w.properties.len:
      let property = w.properties[i]
      extra.put32(i * 4, property.atom)
    p.reply(outp, extra)
  of 22: # SetSelectionOwner
    require(data.len == 16, 16)
    let atom = data.u32(8)
    require(s.atomExists(atom), 5, atom)
    require(id == 0 or s.window(id) != nil, 3, id)
    var index = s.selectWindow(atom)
    let time = if data.u32(12) == 0: s.clock else: data.u32(12)
    if index >= 0:
      let previous = s.selections[index]
      if cast[int32](time - previous.time) < 0:
        return
      if previous.window != 0 and previous.slot != p.slot:
        var message = default(Packet)
        message[0] = 29
        message.put32(4, time)
        message.put32(8, previous.window)
        message.put32(12, atom)
        s.peers[previous.slot].event(message)
    else:
      index = s.selections.len
      s.selections.add(default(Selection))
    s.selections[index] = Selection(atom: atom, window: id, time: time, slot: p.slot)
  of 23: # GetSelectionOwner
    require(data.len == 8, 16)
    require(s.atomExists(id), 5, id)
    let index = s.selectWindow(id)
    var outp = p.packet(1)
    if index >= 0:
      outp.put32(8, s.selections[index].window)
    p.transport.enqueue(outp)
  of 24: # ConvertSelection
    let w = windowRequest(24)
    let atom = data.u32(8)
    let target = data.u32(12)
    let property = data.u32(16)
    let time = data.u32(20)
    require(s.atomExists(atom), 5, atom)
    require(s.atomExists(target), 5, target)
    require(property == 0 or s.atomExists(property), 5, property)
    let index = s.selectWindow(atom)
    var message = default(Packet)
    message.put32(4, time)
    if index >= 0 and s.selections[index].window != 0:
      let selected = s.selections[index]
      message[0] = 30
      message.put32(8, selected.window)
      message.put32(12, w.xid)
      message.put32(16, atom)
      message.put32(20, target)
      message.put32(24, property)
      s.peers[selected.slot].event(message)
    else:
      message[0] = 31
      message.put32(8, w.xid)
      message.put32(12, atom)
      message.put32(16, target)
      p.event(message)
  of 25: # SendEvent
    require(data.len == 44, 16)
    let w = s.window(if id == 0: s.pointerWindow elif id == 1: s.focus else: id)
    require(w != nil, 3, id)
    let mask = data.u32(8)
    var message = default(Packet)
    for i in 0 ..< message.len:
      message[i] = data[12 + i]
    require(message[0] in 2'u8 .. 34'u8, 2, uint32(message[0]))
    message[0] = message[0] or 128
    if mask == 0:
      let slot = owner(w.xid)
      if slot >= 0:
        s.peers[slot].event(message)
    else:
      var target = w
      var remaining = mask
      while target != nil and remaining != 0:
        var delivered = false
        for i in 0 ..< target.selections.len:
          let selected = target.selections[i]
          if (selected and remaining) != 0:
            s.peers[i].event(message)
            delivered = true
        if delivered or data[1] == 0:
          break
        remaining = remaining and not target.doNotPropagate
        target = s.window(target.parent)
  of 26, 31: # GrabPointer, GrabKeyboard
    let keyboard = data[0] == 31
    let w = windowRequest(if keyboard: 16 else: 24)
    let previous = if keyboard: s.keyboardGrab else: s.pointerGrab
    var outp = p.packet(1)
    if not s.viewable(w):
      outp[1] = 3
    elif previous.window != 0 and previous.slot != p.slot:
      outp[1] = 1
    else:
      let grab = InputGrab(window: w.xid, slot: p.slot,
        mask: (if keyboard: 3'u16 else: uint16(data.u16(8))), ownerEvents: data[1] != 0)
      if keyboard:
        s.keyboardGrab = grab
      else:
        s.pointerGrab = grab
    p.transport.enqueue(outp)
  of 27, 32: # UngrabPointer, UngrabKeyboard
    require(data.len == 8, 16)
    if data[0] == 27 and s.pointerGrab.slot == p.slot:
      s.pointerGrab = InputGrab()
    if data[0] == 32 and s.keyboardGrab.slot == p.slot:
      s.keyboardGrab = InputGrab()
  of 28, 33: # GrabButton, GrabKey
    let keyboard = data[0] == 33
    let w = windowRequest(if keyboard: 16 else: 24)
    let detail = data[if keyboard: 10 else: 20]
    let mods = uint16(data.u16(if keyboard: 8 else: 22))
    let grab = InputGrab(window: w.xid, slot: p.slot, detail: detail, modifiers: mods,
      keyboard: keyboard, ownerEvents: data[1] != 0,
      mask: (if keyboard: 3'u16 else: uint16(data.u16(8))))
    for i in 0 ..< s.passiveGrabs.len:
      let existing = s.passiveGrabs[i]
      if existing.window == w.xid and existing.keyboard == keyboard and
          existing.detail == detail and existing.modifiers == mods:
        require(existing.slot == p.slot, 10)
        s.passiveGrabs[i] = grab
        return
    require(s.passiveGrabs.len < maxGraphics * maxPeers, 11)
    s.passiveGrabs.add(grab)
  of 29, 34: # UngrabButton, UngrabKey
    let w = windowRequest(12)
    let detail = data[1]
    let mods = uint16(data.u16(8))
    for i in countdown(s.passiveGrabs.high, 0):
      let grab = s.passiveGrabs[i]
      if grab.slot == p.slot and grab.window == w.xid and grab.keyboard == (data[0] == 34) and
          (detail == 0 or grab.detail == detail) and (mods == 0x8000 or grab.modifiers == mods):
        s.passiveGrabs.delete(i)
  of 30: # ChangeActivePointerGrab
    require(data.len == 16, 16)
    if s.pointerGrab.slot == p.slot:
      s.pointerGrab.mask = uint16(data.u16(12))
  of 35: # AllowEvents for asynchronous grabs.
    require(data.len == 8, 16)
  of 36, 37: # GrabServer, UngrabServer
    require(data.len == 4, 16)
    if data[0] == 36:
      s.serverGrab = p.slot
    elif s.serverGrab == p.slot:
      s.serverGrab = -1
  of 38: # QueryPointer
    let w = windowRequest(8)
    let xy = s.geometry(w)
    var outp = p.packet(1)
    outp[1] = 1
    outp.put32(8, root)
    var current = s.window(s.pointerWindow)
    while current != nil and current.parent != 0:
      if current.parent == w.xid:
        outp.put32(12, current.xid)
        break
      current = s.window(current.parent)
    outp.put16(16, s.pointerX)
    outp.put16(18, s.pointerY)
    outp.put16(20, s.pointerX - xy.x)
    outp.put16(22, s.pointerY - xy.y)
    outp.put16(24, int(s.inputState))
    p.transport.enqueue(outp)
  of 40: # TranslateCoordinates
    let w = windowRequest(16)
    let destination = s.window(data.u32(8))
    require(destination != nil, 3, data.u32(8))
    let src = s.geometry(w)
    let dst = s.geometry(destination)
    let x = src.x + data.s16(12) - dst.x
    let y = src.y + data.s16(14) - dst.y
    var outp = p.packet(1)
    outp[1] = 1
    for i in countdown(destination.children.high, 0):
      let child = s.window(destination.children[i])
      let bounds = child.outer()
      if child.mapped and int64(x) >= bounds.x and int64(y) >= bounds.y and
          int64(x) < bounds.x + bounds.width and int64(y) < bounds.y + bounds.height:
        outp.put32(8, child.xid)
        break
    outp.put16(12, x)
    outp.put16(14, y)
    p.transport.enqueue(outp)
  of 42: # SetInputFocus
    require(data.len == 12, 16)
    let w = s.window(id)
    require(id <= 1 or w != nil, 3, id)
    require(w == nil or s.viewable(w), 8, id)
    s.setFocus(id)
  of 43: # GetInputFocus
    require(data.len == 4, 16)
    var outp = p.packet(1)
    outp.put32(8, s.focus)
    p.transport.enqueue(outp)
  of 44: # QueryKeymap
    require(data.len == 4, 16)
    var outp = p.packet(1)
    for i in 0 ..< 24:
      outp[8 + i] = s.keys[i]
    p.reply(outp, s.keys.toOpenArray(24, 31))
  of 45: # OpenFont
    require(data.len >= 12 and data.len == 12 + padded(data.u16(8)), 16)
    require(s.available(p, id), 14, id)
    require(p.fonts.len < maxGraphics, 11)
    require(fontName(data.fieldString(12, data.u16(8))).len != 0, 15)
    p.fonts.add(id)
  of 46: # CloseFont
    require(data.len == 8, 16)
    for i in 0 ..< p.fonts.len:
      let font = p.fonts[i]
      if font == id:
        p.fonts.delete(i)
        return
    p.error(7, id)
  of 47: # QueryFont
    require(data.len == 8, 16)
    require(id in p.fonts or p.gcSlot(id) >= 0, 7, id)
    p.fontMetrics()
  of 48: # QueryTextExtents
    require(data.len >= 8, 16)
    require(id in p.fonts or p.gcSlot(id) >= 0, 7, id)
    let length = (data.len - 8) div 2 - int(data[1] != 0)
    require(length >= 0, 16)
    var outp = p.packet(1)
    outp.put16(8, glyphAscent)
    outp.put16(10, glyphDescent)
    outp.put16(12, glyphAscent)
    outp.put16(14, glyphDescent)
    outp.put32(16, uint32(length * glyphAdvance))
    outp.put32(24, uint32(length * glyphAdvance))
    p.transport.enqueue(outp)
  of 49, 50: # ListFonts, ListFontsWithInfo
    require(data.len >= 8 and data.len == 8 + padded(data.u16(6)), 16)
    let name = fontName(data.fieldString(8, data.u16(6)))
    let found = data.u16(4) != 0 and name.len != 0
    if data[0] == 49:
      var outp = p.packet(1)
      if found:
        outp.put16(8, 1)
        var extra = newSeq[byte](name.len + 1)
        extra[0] = byte(name.len)
        for i, ch in name:
          extra[i + 1] = byte(ch)
        p.reply(outp, extra)
      else:
        p.transport.enqueue(outp)
    else:
      if found:
        p.fontMetrics(name)
      p.reply(p.packet(1), default(array[28, byte]))
  of 52: # GetFontPath
    require(data.len == 4, 16)
    p.transport.enqueue(p.packet(1))
  of 53: # CreatePixmap
    require(data.len == 16, 16)
    require(s.available(p, id), 14, id)
    discard drawableAt(8, false)
    let width = data.u16(12)
    let height = data.u16(14)
    require(width > 0 and height > 0, 2)
    require(data[1] in pictureDepths, 2, uint32(data[1]))
    require(s.pixmaps.len < maxPixmaps, 11)
    let pixmap = Drawable(id: id, depth: data[1])
    require(s.newImage(pixmap, width, height, (if pixmap.depth == 24: opaque else: 0'u32)), 11)
    s.pixmaps.add(pixmap)
  of 54: # FreePixmap
    require(data.len == 8, 16)
    for i in 0 ..< s.pixmaps.len:
      let pixmap = s.pixmaps[i]
      if pixmap.id == id:
        s.releasePixmap(pixmap)
        s.pixmaps.delete(i)
        return
    p.error(4, id)
  of 55, 56: # CreateGC, ChangeGC
    let create = data[0] == 55
    let base = if create: 16 else: 12
    require(data.len >= base, 16)
    let mask = data.u32(base - 4)
    require(validValues(mask, 0x7fffff, data.len, base), 16)
    var index = -1
    var gc = GraphicsContext(id: id, foreground: opaque, background: opaque or 1,
                             planeMask: high(uint32), operation: 3)
    if create:
      require(s.available(p, id), 14, id)
      discard drawableAt(8, false)
      require(p.graphics.len < maxGraphics, 11)
    else:
      index = p.gcSlot(id)
      require(index >= 0, 13, id)
      gc = p.graphics[index]
    let op = data.value(base, mask, 1, uint32(gc.operation))
    require(op <= 15, 2, op)
    gc.operation = uint8(op)
    gc.planeMask = data.value(base, mask, 2, gc.planeMask)
    gc.foreground = data.value(base, mask, 4, gc.foreground) or opaque
    gc.background = data.value(base, mask, 8, gc.background) or opaque
    let fillRule = data.value(base, mask, 1'u32 shl 9, uint32(gc.windingFill))
    require(fillRule <= 1, 2, fillRule)
    gc.windingFill = fillRule == 1
    let exposures = data.value(base, mask, gcGraphicsExposures, uint32(gc.graphicsExposures))
    require(exposures <= 1, 2, exposures)
    gc.graphicsExposures = exposures == 1
    gc.font = data.value(base, mask, 1'u32 shl 14, gc.font)
    if (mask and gcClipX) != 0:
      gc.clip.x = cast[int16](uint16(data.value(base, mask, gcClipX, 0) and 65535)).int
    if (mask and gcClipY) != 0:
      gc.clip.y = cast[int16](uint16(data.value(base, mask, gcClipY, 0) and 65535)).int
    if (mask and gcClipMask) != 0:
      require(data.value(base, mask, gcClipMask, 0) == 0, 8)
      gc.clip.region = nil
    if index < 0:
      p.graphics.add(gc)
    else:
      p.graphics[index] = gc
  of 57: # CopyGC
    require(data.len == 16, 16)
    let src = gcAt(4)
    let index = p.gcSlot(data.u32(8))
    require(index >= 0, 13, data.u32(8))
    let mask = data.u32(12)
    if (mask and 1) != 0: p.graphics[index].operation = src.operation
    if (mask and 2) != 0: p.graphics[index].planeMask = src.planeMask
    if (mask and 4) != 0: p.graphics[index].foreground = src.foreground
    if (mask and 8) != 0: p.graphics[index].background = src.background
    if (mask and (1'u32 shl 9)) != 0: p.graphics[index].windingFill = src.windingFill
    if (mask and (1'u32 shl 14)) != 0: p.graphics[index].font = src.font
    if (mask and gcGraphicsExposures) != 0:
      p.graphics[index].graphicsExposures = src.graphicsExposures
    if (mask and gcClipX) != 0: p.graphics[index].clip.x = src.clip.x
    if (mask and gcClipY) != 0: p.graphics[index].clip.y = src.clip.y
    if (mask and gcClipMask) != 0: p.graphics[index].clip.region = src.clip.region
  of 59: # SetClipRectangles
    require(data.len >= 12 and (data.len - 12) mod 8 == 0, 16)
    require(data[1] <= 3, 2, uint32(data[1]))
    let index = p.gcSlot(id)
    require(index >= 0, 13, id)
    require((data.len - 12) div 8 <= maxClipRectangles, 11)
    p.graphics[index].clip = rectangleClip(data)
  of 60: # FreeGC
    require(data.len == 8, 16)
    let index = p.gcSlot(id)
    require(index >= 0, 13, id)
    p.graphics.delete(index)
  of 61: # ClearArea
    let w = windowRequest(16)
    require(not w.inputOnly, 8)
    if id == root:
      require(s.sizeRoot(w), 11)
    let x = data.s16(8)
    let y = data.s16(10)
    let width = if data.u16(12) == 0: max(0, w.width - x) else: data.u16(12)
    let height = if data.u16(14) == 0: max(0, w.height - y) else: data.u16(14)
    let d = w.drawable
    let area = intersect(Rect(width: int64(d.frame.width), height: int64(d.frame.height)),
                         Rect(x: int64(x), y: int64(y), width: int64(width), height: int64(height)))
    s.paintBackground(w, area)
    s.dirty(w)
    if data[1] != 0:
      s.expose(w)
  of 62, 63: # CopyArea, CopyPlane
    require(data.len == (if data[0] == 62: 28 else: 32), 16)
    let source = drawableAt(4)
    let dest = drawableAt(8)
    let gc = gcAt(12)
    require(data[0] == 63 or source.depth == dest.depth, 8)
    let sx = data.s16(16)
    let sy = data.s16(18)
    let dx = data.s16(20)
    let dy = data.s16(22)
    let plane = if data[0] == 63: data.u32(28) else: 0'u32
    if data[0] == 63:
      require(plane != 0 and (plane and (plane - 1)) == 0 and
        (source.depth == 32 or (plane shr source.depth) == 0), 2, plane)
    let requested = intersect(
      Rect(x: int64(dx), y: int64(dy), width: int64(data.u16(24)), height: int64(data.u16(26))),
      Rect(width: int64(dest.frame.width), height: int64(dest.frame.height)))
    let copied = intersect(requested, Rect(x: int64(dx - sx), y: int64(dy - sy),
      width: int64(source.frame.width), height: int64(source.frame.height)))
    if copied.width > 0 and copied.height > 0:
      let left = int(copied.x)
      let top = int(copied.y)
      let width = int(copied.width)
      let right = left + width
      let bottom = top + int(copied.height)
      var saved = newSeq[uint32](width * int(copied.height))
      for y in top ..< bottom:
        for x in left ..< right:
          let pixel = source.frame.pixels[(y + sy - dy) * source.frame.width + x + sx - dx]
          saved[(y - top) * width + x - left] =
            if plane == 0: pixel elif (pixel and plane) != 0: gc.foreground else: gc.background
      for y in top ..< bottom:
        for x in left ..< right:
          dest.putPixel(gc, x, y, saved[(y - top) * width + x - left])
    s.finishCopy(p, dest, gc, requested, copied, data[0])
  of 64, 65, 66, 67, 70: # PolyPoint, PolyLine, PolySegment, PolyRectangle, PolyFillRectangle
    require(data.len >= 12, 16)
    let d = drawableAt(4)
    let gc = gcAt(8)
    let opcode = data[0]
    let unit = if opcode in [64'u8, 65]: 4 else: 8
    require((data.len - 12) mod unit == 0, 16)
    let count = (data.len - 12) div unit
    require(count <= (if opcode == 70: 256 else: 1024), 11)
    var previousX, previousY = 0
    var work = 0'i64
    for i in 0 ..< count:
      let offset = 12 + i * unit
      let x = data.s16(offset) + (if unit == 4 and data[1] == 1: previousX else: 0)
      let y = data.s16(offset + 2) + (if unit == 4 and data[1] == 1: previousY else: 0)
      if opcode == 64:
        d.putPixel(gc, x, y, gc.foreground)
      elif opcode == 65:
        let length = max(abs(x - previousX), abs(y - previousY))
        work += int64(length)
        require(work <= maxDrawPixels, 11)
        if i > 0: d.drawLine(gc, previousX, previousY, x, y)
      elif opcode == 66:
        let x2 = data.s16(offset + 4)
        let y2 = data.s16(offset + 6)
        work += int64(max(abs(x - x2), abs(y - y2)))
        require(work <= maxDrawPixels, 11)
        d.drawLine(gc, x, y, x2, y2)
      elif opcode == 67:
        let w = data.u16(offset + 4)
        let h = data.u16(offset + 6)
        work += int64(2 * (w + h))
        require(work <= maxDrawPixels, 11)
        d.drawLine(gc, x, y, x + w, y)
        d.drawLine(gc, x + w, y, x + w, y + h)
        d.drawLine(gc, x + w, y + h, x, y + h)
        d.drawLine(gc, x, y + h, x, y)
      else:
        let area = intersect(Rect(width: int64(d.frame.width), height: int64(d.frame.height)),
          Rect(x: int64(x), y: int64(y), width: int64(data.u16(offset + 4)),
               height: int64(data.u16(offset + 6))))
        work += area.width * area.height
        require(work <= maxDrawPixels, 11)
        for row in int(area.y) ..< int(area.y + area.height):
          for col in int(area.x) ..< int(area.x + area.width):
            d.putPixel(gc, col, row, gc.foreground)
      previousX = x
      previousY = y
    s.dirty(s.window(id))
  of 69: # FillPoly
    require(data.len >= 16 and (data.len - 16) mod 4 == 0, 16)
    require(data[12] <= 2 and data[13] <= 1, 2)
    let d = drawableAt(4)
    let gc = gcAt(8)
    let count = (data.len - 16) div 4
    require(count <= 256, 11)
    var points = newSeq[PolygonPoint](count)
    var origin: PolygonPoint = (0, 0)
    for i in 0 ..< count:
      let offset = 16 + i * 4
      points[i] = (origin.x + data.s16(offset), origin.y + data.s16(offset + 2))
      if data[13] == 1:
        origin = points[i]
    d.fillPolygon(gc, points)
    s.dirty(s.window(id))
  of 72: # PutImage (bitmap and the advertised pixmap formats)
    require(data.len >= 24, 16)
    let d = drawableAt(4)
    let gc = gcAt(8)
    let bitmap = data[1] == 0
    let planar = data[1] == 1
    let packed = data[1] == 2 and d.depth == 1
    require(data[1] <= 2, 2, uint32(data[1]))
    require(data[21] == (if bitmap: 1'u8 else: d.depth), 8)
    require(if bitmap or planar: data[20] < 32 else: data[20] == 0, 8)
    let width = data.u16(12)
    let height = data.u16(14)
    let leftPad = int(data[20])
    let stride = if bitmap or planar: strideForDepth(width + leftPad, 1) else: strideForDepth(width, d.depth)
    let planes = if planar: int(d.depth) else: 1
    require(int64(stride) * height * planes == data.len - 24, 16)
    let dx = data.s16(16)
    let dy = data.s16(18)
    for y in max(0, -dy) ..< min(height, d.frame.height - dy):
      for x in max(0, -dx) ..< min(width, d.frame.width - dx):
        let row = 24 + y * stride
        let bit = x + leftPad
        let pixel =
          if planar:
            var value = 0'u32
            for plane in 0 ..< planes:
              let packedByte = data[row + plane * height * stride + bit div 8]
              value = (value shl 1) or uint32((packedByte shr (bit mod 8)) and 1)
            value
          elif bitmap or packed:
            let set = ((data[row + bit div 8] shr (bit mod 8)) and 1) != 0
            if packed: uint32(set) elif set: gc.foreground else: gc.background
          elif d.depth == 4:
            uint32((data[row + x div 2] shr (4 * (x mod 2))) and 15)
          elif d.depth == 8:
            uint32(data[row + x])
          else:
            data.u32(row + x * 4)
        d.putPixel(gc, dx + x, dy + y, pixel)
    s.dirty(s.window(id))
  of 73: # GetImage ZPixmap
    require(data.len == 20, 16)
    let d = drawableAt(4)
    let x = data.s16(8)
    let y = data.s16(10)
    let width = data.u16(12)
    let height = data.u16(14)
    require(data[1] == 2 and x >= 0 and y >= 0 and x + width <= d.frame.width and
      y + height <= d.frame.height, 8)
    let stride = strideForDepth(width, d.depth)
    require(int64(stride) * height <= 256 * 1024, 11)
    var outp = p.packet(1)
    outp[1] = d.depth
    if s.window(id) != nil:
      outp.put32(8, visual)
    var extra = newSeq[byte](stride * height)
    let mask = data.u32(16)
    for row in 0 ..< height:
      for col in 0 ..< width:
        let pixel = d.frame.pixels[(y + row) * d.frame.width + x + col] and mask
        if d.depth == 1:
          let offset = row * stride + col div 8
          extra[offset] = extra[offset] or (byte(pixel and 1) shl (col mod 8))
        elif d.depth == 4:
          let offset = row * stride + col div 2
          extra[offset] = extra[offset] or (byte(pixel and 15) shl (4 * (col mod 2)))
        elif d.depth == 8:
          extra[row * stride + col] = byte(pixel and 255)
        else:
          extra.put32(row * stride + col * 4, if d.depth == 24: pixel and 0xffffff else: pixel)
    p.reply(outp, extra)
  of 74, 75, 76, 77: # PolyText8/16, ImageText8/16
    require(data.len >= 16, 16)
    let d = drawableAt(4)
    let gc = gcAt(8)
    let base = data.s16(14)
    var x = data.s16(12)
    let wide = data[0] in [75'u8, 77]
    let unit = if wide: 2 else: 1
    let image = data[0] >= 76
    var offset = 16
    var drawn = 0
    template drawText(count: int) =
      require(offset + count * unit <= data.len, 16)
      drawn += count
      require(drawn <= 4096, 11)
      for i in 0 ..< count:
        let code = if wide: int(data[offset]) shl 8 or int(data[offset + 1]) else: int(data[offset])
        d.drawGlyph(gc, x, base, code, image)
        x += glyphAdvance
        offset += unit
    if image:
      require(data.len == 16 + padded(int(data[1]) * unit), 16)
      drawText(int(data[1]))
    else:
      while offset + 2 <= data.len:
        let count = int(data[offset])
        inc offset
        if count == 255:
          require(offset + 4 <= data.len, 16)
          offset += 4 # The server provides one bitmap typeface.
        else:
          x += int(cast[int8](data[offset]))
          inc offset
          drawText(count)
    s.dirty(s.window(id))
  of 78: # CreateColormap for the root's TrueColor visual
    require(data.len == 16, 16)
    require(s.available(p, id), 14, id)
    require(s.window(data.u32(8)) != nil, 3, data.u32(8))
    require(data.u32(12) == visual, 8, data.u32(12))
    require(data[1] == 0, 8) # AllocNone for TrueColor
    require(p.colorMaps.len < maxGraphics, 11)
    p.colorMaps.add(id)
  of 79: # FreeColormap
    require(data.len == 8, 16)
    require(s.colormapExists(id), 12, id)
    if id != colormap:
      let peer = s.peers[owner(id)]
      for i in 0 ..< peer.colorMaps.len:
        if peer.colorMaps[i] == id:
          peer.colorMaps.delete(i)
          s.dropColormap(id)
          break
  of 84: # AllocColor on TrueColor
    require(data.len == 16, 16)
    require(s.colormapExists(id), 12, id)
    var outp = p.packet(1)
    let red = data.u16(8) shr 8
    let green = data.u16(10) shr 8
    let blue = data.u16(12) shr 8
    outp.put16(8, red * 257)
    outp.put16(10, green * 257)
    outp.put16(12, blue * 257)
    outp.put32(16, uint32(red shl 16 or green shl 8 or blue))
    p.transport.enqueue(outp)
  of 85, 92: # AllocNamedColor, LookupColor
    require(data.len >= 12 and data.len == 12 + padded(data.u16(8)), 16)
    require(s.colormapExists(id), 12, id)
    let color = namedColor(data.fieldString(12, data.u16(8)))
    require(color >= 0, 15)
    var outp = p.packet(1)
    let start = if data[0] == 85: 12 else: 8
    if data[0] == 85:
      outp.put32(8, uint32(color))
    for i, shift in [16, 8, 0]:
      let value = ((color shr shift) and 255) * 257
      outp.put16(start + i * 2, value)
      outp.put16(start + 6 + i * 2, value)
    p.transport.enqueue(outp)
  of 88: # FreeColors on TrueColor is a no-op.
    require(data.len >= 12 and s.colormapExists(id), 12, id)
  of 91: # QueryColors
    require(data.len >= 8 and s.colormapExists(id), 12, id)
    let count = (data.len - 8) div 4
    var outp = p.packet(1)
    outp.put16(8, count)
    var extra = newSeq[byte](count * 8)
    for i in 0 ..< count:
      let pixel = data.u32(8 + i * 4)
      extra.put16(i * 8, int((pixel shr 16) and 255) * 257)
      extra.put16(i * 8 + 2, int((pixel shr 8) and 255) * 257)
      extra.put16(i * 8 + 4, int(pixel and 255) * 257)
    p.reply(outp, extra)
  of 93, 94: # CreateCursor, CreateGlyphCursor
    require(data.len == 32, 16)
    require(s.available(p, id), 14, id)
    require(p.cursors.len < maxGraphics, 11)
    if data[0] == 93:
      discard drawableAt(8)
    else:
      require(data.u32(8) in p.fonts, 7, data.u32(8))
    p.cursors.add(id)
  of 95: # FreeCursor
    require(data.len == 8, 16)
    for i in 0 ..< p.cursors.len:
      let cursor = p.cursors[i]
      if cursor == id:
        p.cursors.delete(i)
        return
    p.error(6, id)
  of 96: # RecolorCursor
    require(data.len == 20, 16)
    require(id in p.cursors, 6, id)
  of 97: # QueryBestSize
    require(data.len == 12, 16)
    discard drawableAt(4)
    var outp = p.packet(1)
    outp.put16(8, data.u16(8))
    outp.put16(10, data.u16(10))
    p.transport.enqueue(outp)
  of 98: # QueryExtension
    require(data.len >= 8 and data.len == 8 + padded(data.u16(4)), 16)
    var outp = p.packet(1)
    let name = data.fieldString(8, data.u16(4))
    if name == "MIT-SHM":
      outp[8] = 1
      outp[9] = shmOpcode
      outp[10] = shmCompletion
      outp[11] = badShmSeg
    elif name == "RENDER":
      outp[8] = 1
      outp[9] = renderOpcode
      outp[11] = badPictFormat
    elif s.drm:
      case name
      of "DRI3": outp[9] = dri3Opcode
      of "Present": outp[9] = presentOpcode
      of "SYNC":
        outp[9] = syncOpcode
        outp[11] = badFence - 2
      of "XFIXES":
        outp[9] = fixesOpcode
        outp[11] = badRegion
      of "GLX":
        outp[9] = glxOpcode
        outp[11] = glxErrorBase
      else: discard
      outp[8] = byte(outp[9] != 0)
    p.transport.enqueue(outp)
  of 99: # ListExtensions
    require(data.len == 4, 16)
    var outp = p.packet(1)
    let names = if s.drm: @["MIT-SHM", "RENDER", "DRI3", "Present", "SYNC", "XFIXES", "GLX"]
                else: @["MIT-SHM", "RENDER"]
    var tail: seq[byte] = @[]
    for name in names:
      tail.add(byte(name.len))
      for ch in name:
        tail.add(byte(ch))
    outp[1] = byte(names.len)
    p.reply(outp, tail)
  of dri3Opcode, presentOpcode, syncOpcode, fixesOpcode:
    require(s.drm, 1)
    s.dispatchGpu(p, scene, data)
  of glxOpcode:
    require(s.drm, 1)
    s.dispatchGlx(p, data)
  of 101: # GetKeyboardMapping
    require(data.len == 8, 16)
    let first = int(data[4])
    let count = int(data[5])
    require(first >= 8 and first + count <= 256, 2)
    var outp = p.packet(1)
    outp[1] = 2
    var extra = newSeq[byte](count * 8)
    for i in 0 ..< count:
      let keys = keySymbols(first + i)
      extra.put32(i * 8, keys.plain)
      extra.put32(i * 8 + 4, keys.shifted)
    p.reply(outp, extra)
  of 103: # GetKeyboardControl
    require(data.len == 4, 16)
    var outp = p.packet(1)
    outp[1] = 1
    outp[12] = 50
    outp[13] = 50
    outp.put16(14, 400)
    outp.put16(16, 100)
    var extra = default(array[20, byte])
    p.reply(outp, extra)
  of 106: # GetPointerControl
    require(data.len == 4, 16)
    var outp = p.packet(1)
    outp.put16(8, 2)
    outp.put16(10, 1)
    outp.put16(12, 4)
    p.transport.enqueue(outp)
  of 112: # SetCloseDownMode, RetainTemporary for background pixmaps.
    require(data.len == 4, 16)
    require(data[1] == 0 or data[1] == 2, 2, uint32(data[1]))
    p.retainPixmaps = data[1] == 2
  of 113: # KillClient(AllTemporary), used by Fluxbox background helpers.
    require(data.len == 8, 16)
    require(id == 0, 2, id)
    s.freeTemporaryPixmaps()
  of 117: # GetPointerMapping
    require(data.len == 4, 16)
    var outp = p.packet(1)
    outp[1] = 7
    p.reply(outp, [1'u8, 2, 3, 4, 5, 6, 7])
  of 119: # GetModifierMapping
    require(data.len == 4, 16)
    var outp = p.packet(1)
    outp[1] = 2
    p.reply(outp, modifierKeycodes)
  of renderOpcode: # RENDER direct pictures and compositing.
    template pictureAt(offset: int): Picture =
      block:
        let resource = data.u32(offset)
        let target = s.picture(resource)
        require(target != nil, badPicture, resource)
        target
    case data[1]
    of 0: # QueryVersion
      require(data.len == 12, 16)
      var outp = p.packet(1)
      outp.put32(12, min(data.u32(8), 4'u32))
      p.transport.enqueue(outp)
    of 1: # QueryPictFormats
      require(data.len == 4, 16)
      var outp = p.packet(1)
      outp.put32(8, uint32(pictureFormats.len))
      outp.put32(12, 1)
      outp.put32(16, uint32(pictureDepths.len))
      outp.put32(20, 1)
      p.reply(outp, formatData())
    of 2: # QueryPictIndexValues, direct formats have no indexed values.
      require(data.len == 8, 16)
      require(formatDepth(id) != 0, badPictFormat, id)
      p.transport.enqueue(p.packet(1))
    of 4, 5: # CreatePicture, ChangePicture
      let create = data[1] == 4
      let base = if create: 20 else: 12
      require(data.len >= base, 16)
      let mask = data.u32(base - 4)
      require(validValues(mask, 0x7fff, data.len, base), 16)
      # Supported options: repeat, clip reset, and graphics exposures.
      require((mask and not 0x1c1'u32) == 0, 8)
      require(data.value(base, mask, 64, 0) == 0, 8)
      var picture: Picture = nil
      if create:
        require(s.available(p, id), 14, id)
        require(p.pictures.len < maxGraphics, 11)
        let d = drawableAt(8)
        let format = data.u32(12)
        let depth = formatDepth(format)
        require(depth != 0, badPictFormat, format)
        require(depth == d.depth, 8, format)
        picture = Picture(id: id, drawable: d)
      else:
        picture = pictureAt(4)
      let repeat = data.value(base, mask, 1, uint32(picture.repeat))
      require(repeat <= 1, 2, repeat)
      picture.repeat = byte(repeat)
      if (mask and 64) != 0:
        picture.clip.region = nil
      if create:
        inc picture.drawable.retained
        p.pictures.add(picture)
    of 6: # SetPictureClipRectangles
      require(data.len >= 12 and (data.len - 12) mod 8 == 0, 16)
      let picture = pictureAt(4)
      require((data.len - 12) div 8 <= maxClipRectangles, 11)
      picture.clip = rectangleClip(data)
    of 7: # FreePicture
      require(data.len == 8, 16)
      let slot = owner(id)
      let picture = pictureAt(4)
      s.releasePicture(s.peers[slot], s.peers[slot].pictureSlot(picture.id))
    of 8: # Composite
      require(data.len == 36, 16)
      let op = data[4]
      require(op <= 13, badPictOp, uint32(op))
      let source = pictureAt(8)
      let mask: Picture = if data.u32(12) == 0: nil else: pictureAt(12)
      let dest = pictureAt(16)
      let d = dest.drawable
      require(d != nil, 8)
      let sx = data.s16(20)
      let sy = data.s16(22)
      let mx = data.s16(24)
      let my = data.s16(26)
      let dx = data.s16(28)
      let dy = data.s16(30)
      let left = max(0, -dx)
      let top = max(0, -dy)
      let right = min(data.u16(32), d.frame.width - dx)
      let bottom = min(data.u16(34), d.frame.height - dy)
      if right > left and bottom > top:
        let stride = right - left
        var pixels = newSeq[uint32](stride * (bottom - top))
        for y in top ..< bottom:
          for x in left ..< right:
            let color = samplePicture(source, sx + x, sy + y)
            pixels[(y - top) * stride + x - left] =
              if mask == nil: color else: alphaScale(color, samplePicture(mask, mx + x, my + y) shr 24)
        for y in top ..< bottom:
          for x in left ..< right:
            dest.blendPixel(dx + x, dy + y, pixels[(y - top) * stride + x - left], op)
        s.dirty(s.window(d.id))
    of 17, 18: # CreateGlyphSet, ReferenceGlyphSet
      require(data.len == 12, 16)
      require(s.available(p, id), 14, id)
      require(p.glyphSets.len < 32, 11)
      var store: GlyphStore = nil
      if data[1] == 17:
        let format = data.u32(8)
        let depth = formatDepth(format)
        require(depth in [1'u8, 4, 8, 32], badPictFormat, format)
        store = GlyphStore(depth: depth)
      else:
        store = s.glyphSet(data.u32(8))
        require(store != nil, 132, data.u32(8))
      inc store.refs
      p.glyphSets.add(GlyphSet(id: id, store: store))
    of 19: # FreeGlyphSet
      require(data.len == 8, 16)
      let slot = owner(id)
      require(s.glyphSet(id) != nil, 132, id)
      s.releaseGlyphSet(s.peers[slot], s.peers[slot].glyphSetSlot(id))
    of 20: # AddGlyphs
      require(data.len >= 12, 16)
      let store = s.glyphSet(id)
      require(store != nil, 132, id)
      let count = int64(data.u32(8))
      require(count <= 512 and 12 + count * 16 <= data.len, 16)
      var offset = 12 + int(count) * 16
      var pending: seq[Glyph] = @[]
      var bytes = 0
      for i in 0 ..< int(count):
        let info = 12 + int(count) * 4 + i * 12
        let width = data.u16(info)
        let height = data.u16(info + 2)
        require(width <= 256 and height <= 256, 11)
        let stride = strideForDepth(width, store.depth)
        require(offset + stride * height <= data.len, 16)
        bytes += width * height
        require(bytes <= 1024 * 1024 and bytes <= 8 * 1024 * 1024 - s.glyphBytes, 11)
        let glyph = Glyph(id: data.u32(12 + i * 4), width: width, height: height,
          x: data.s16(info + 4), y: data.s16(info + 6), advanceX: data.s16(info + 8),
          advanceY: data.s16(info + 10), alpha: newSeq[byte](width * height))
        for y in 0 ..< height:
          for x in 0 ..< width:
            let row = offset + y * stride
            glyph.alpha[y * width + x] = case store.depth
              of 1: ((data[row + x div 8] shr (x mod 8)) and 1) * 255
              of 4: ((data[row + x div 2] shr (4 * (x mod 2))) and 15) * 17
              of 8: data[row + x]
              else: data[row + 4 * x + 3]
        pending.add(glyph)
        offset += stride * height
      require(offset == data.len, 16)
      require(store.glyphs.len + pending.len <= 8192, 11)
      for glyph in pending:
        let i = store.glyphSlot(glyph.id)
        let previous = if i < 0: 0 else: store.glyphs[i].alpha.len
        if i < 0:
          store.glyphs.add(glyph)
        else:
          store.glyphs[i] = glyph
        store.bytes += glyph.alpha.len - previous
        s.glyphBytes += glyph.alpha.len - previous
    of 22: # FreeGlyphs
      require(data.len >= 8, 16)
      let store = s.glyphSet(id)
      require(store != nil, 132, id)
      for offset in countup(8, data.len - 4, 4):
        let glyph = data.u32(offset)
        let i = store.glyphSlot(glyph)
        require(i >= 0, 133, glyph)
        store.bytes -= store.glyphs[i].alpha.len
        s.glyphBytes -= store.glyphs[i].alpha.len
        store.glyphs.delete(i)
    of 23, 24, 25: # CompositeGlyphs8/16/32
      require(data.len >= 28, 16)
      let op = data[4]
      require(op <= 13, badPictOp, uint32(op))
      let source = pictureAt(8)
      let dest = pictureAt(12)
      let d = dest.drawable
      require(d != nil, 8)
      let format = data.u32(16)
      require(format == 0 or formatDepth(format) != 0, badPictFormat, format)
      var store = s.glyphSet(data.u32(20))
      require(store != nil, 132, data.u32(20))
      let unit = 1 shl (int(data[1]) - 23)
      var offset = 28
      var x, y = 0
      var firstX, firstY = 0
      var work = 0
      var placements: seq[GlyphPlacement] = @[]
      while offset < data.len:
        require(offset + 8 <= data.len, 16)
        let count = int(data[offset])
        x += data.s16(offset + 4)
        y += data.s16(offset + 6)
        if offset == 28:
          firstX = x
          firstY = y
        offset += 8
        if count == 255:
          require(offset + 4 <= data.len, 16)
          store = s.glyphSet(data.u32(offset))
          require(store != nil, 132, data.u32(offset))
          offset += 4
          continue
        require(offset + padded(count * unit) <= data.len, 16)
        for i in 0 ..< count:
          let entry = offset + i * unit
          let id = case unit
            of 1: uint32(data[entry])
            of 2: uint32(data.u16(entry))
            else: data.u32(entry)
          let index = store.glyphSlot(id)
          require(index >= 0, 133, id)
          let glyph = store.glyphs[index]
          work += glyph.alpha.len
          require(work <= maxDrawPixels and placements.len < 4096, 11)
          placements.add(GlyphPlacement(glyph: glyph, x: x - glyph.x, y: y - glyph.y))
          x += glyph.advanceX
          y += glyph.advanceY
        offset += padded(count * unit)
      let sourceX = data.s16(24) - firstX
      let sourceY = data.s16(26) - firstY
      var mask: seq[byte] = @[]
      if format != 0:
        mask = newSeq[byte](d.frame.width * d.frame.height)
      for placement in placements:
        let glyph = placement.glyph
        for row in max(0, -placement.y) ..< min(glyph.height, d.frame.height - placement.y):
          for col in max(0, -placement.x) ..< min(glyph.width, d.frame.width - placement.x):
            let dx = placement.x + col
            let dy = placement.y + row
            let alpha = glyph.alpha[row * glyph.width + col]
            if format != 0:
              let index = dy * d.frame.width + dx
              mask[index] = byte(min(255, int(mask[index]) + int(alpha)))
            elif alpha > 0:
              let color = samplePicture(source, sourceX + dx, sourceY + dy)
              dest.blendPixel(dx, dy, alphaScale(color, uint32(alpha)), op)
      if format != 0:
        for i, alpha in mask:
          if alpha != 0:
            let dx = i mod d.frame.width
            let dy = i div d.frame.width
            let color = samplePicture(source, sourceX + dx, sourceY + dy)
            dest.blendPixel(dx, dy, alphaScale(color, uint32(alpha)), op)
      s.dirty(s.window(d.id))
    of 26: # FillRectangles
      require(data.len >= 20 and (data.len - 20) mod 8 == 0, 16)
      let op = data[4]
      require(op <= 13, badPictOp, uint32(op))
      let dest = pictureAt(8)
      let d = dest.drawable
      require(d != nil, 8)
      let count = (data.len - 20) div 8
      require(count <= 256, 11)
      let color = renderColor(data, 12)
      var work = 0'i64
      for i in 0 ..< count:
        let offset = 20 + i * 8
        let bounds = intersect(Rect(width: int64(d.frame.width), height: int64(d.frame.height)),
          Rect(x: int64(data.s16(offset)), y: int64(data.s16(offset + 2)),
               width: int64(data.u16(offset + 4)), height: int64(data.u16(offset + 6))))
        work += bounds.width * bounds.height
        require(work <= maxDrawPixels, 11)
        for y in int(bounds.y) ..< int(bounds.y + bounds.height):
          for x in int(bounds.x) ..< int(bounds.x + bounds.width):
            dest.blendPixel(x, y, color, op)
      s.dirty(s.window(d.id))
    of 33: # CreateSolidFill
      require(data.len == 16, 16)
      require(s.available(p, id), 14, id)
      require(p.pictures.len < maxGraphics, 11)
      p.pictures.add(Picture(id: id, color: renderColor(data, 8)))
    else:
      p.error(1)
  of shmOpcode: # MIT-SHM 1.1
    case data[1]
    of 0: # QueryVersion
      require(data.len == 4, 16)
      var outp = p.packet(1)
      outp.put16(8, 1)
      outp.put16(10, 1)
      outp.put16(12, int(effectiveUid()) and 65535)
      outp.put16(14, int(effectiveGid()) and 65535)
      outp[16] = 2 # ZPixmap.
      p.transport.enqueue(outp)
    of 1: # Attach
      require(data.len == 16, 16)
      require(s.available(p, id), 14, id)
      require(p.segments.len < 16, 11)
      require(data[12] <= 1, 2, uint32(data[12]))
      var segment = default(X11Segment)
      require(attachSegment(segment, id, data.u32(8), data[12] != 0), 10)
      p.segments.add(segment)
    of 2: # Detach
      require(data.len == 8, 16)
      let slot = p.segmentSlot(id)
      require(slot >= 0, badShmSeg, id)
      p.segments[slot].detach()
      p.segments.delete(slot)
    of 3: # PutImage (depth-24 ZPixmap)
      require(data.len == 40, 16)
      let d = drawableAt(4)
      let gc = gcAt(8)
      let slot = p.segmentSlot(data.u32(32))
      require(slot >= 0, badShmSeg, data.u32(32))
      require(data[28] == 24 and d.depth == 24 and data[29] == 2, 8)
      let totalWidth = data.u16(12)
      let totalHeight = data.u16(14)
      let sx = data.u16(16)
      let sy = data.u16(18)
      let width = data.u16(20)
      let height = data.u16(22)
      let dx = data.s16(24)
      let dy = data.s16(26)
      let offset = data.u32(36)
      let segment = p.segments[slot]
      require(sx + width <= totalWidth and sy + height <= totalHeight and
        segment.contains(offset, int64(totalWidth) * totalHeight * 4), 2)
      for y in max(0, -dy) ..< min(height, d.frame.height - dy):
        for x in max(0, -dx) ..< min(width, d.frame.width - dx):
          let i = int(offset) + ((y + sy) * totalWidth + sx + x) * 4
          let pixel = uint32(segment.data[i]) or (uint32(segment.data[i + 1]) shl 8) or
            (uint32(segment.data[i + 2]) shl 16)
          d.putPixel(gc, dx + x, dy + y, pixel)
      s.dirty(s.window(id))
      if data[30] != 0:
        var message = default(Packet)
        message[0] = shmCompletion
        message.put32(4, id)
        message.put16(8, 3)
        message[10] = shmOpcode
        message.put32(12, segment.id)
        message.put32(16, offset)
        p.event(message)
    of 4: # GetImage (depth-24 ZPixmap)
      require(data.len == 32, 16)
      let d = drawableAt(4)
      let slot = p.segmentSlot(data.u32(24))
      require(slot >= 0, badShmSeg, data.u32(24))
      require(d.depth == 24 and data[20] == 2, 8)
      let segment = p.segments[slot]
      require(not segment.readOnly, 10)
      let x = data.s16(8)
      let y = data.s16(10)
      let width = data.u16(12)
      let height = data.u16(14)
      let offset = data.u32(28)
      let bytes = int64(width) * int64(height) * 4
      require(x >= 0 and y >= 0 and x + width <= d.frame.width and y + height <= d.frame.height, 8)
      require(segment.contains(offset, bytes), 2)
      let mask = data.u32(16) and 0xffffff
      for row in 0 ..< height:
        for col in 0 ..< width:
          let pixel = d.frame.pixels[(y + row) * d.frame.width + x + col] and mask
          let i = int(offset) + (row * width + col) * 4
          for component in 0 ..< 4:
            segment.data[i + component] = byte((pixel shr (component * 8)) and 255)
      var outp = p.packet(1)
      outp[1] = 24
      if s.window(id) != nil:
        outp.put32(8, visual)
      outp.put32(12, uint32(bytes))
      p.transport.enqueue(outp)
    else:
      p.error(1)
  of 127:
    discard
  else:
    p.error(1)
