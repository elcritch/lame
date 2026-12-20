## Direct GLX window contexts. The client renders through DRI3 and submits
## buffers with Present. Included by x11.nim.

const
  glxOpcode = 134'u8
  glxErrorBase = 138'u8
  glxBadContext = glxErrorBase
  glxBadDrawable = glxErrorBase + 2
  glxBadFbConfig = glxErrorBase + 9
  glxBadWindow = glxErrorBase + 12
  glxConfig = 0x103'u32
  glxExtensions = "GLX_EXT_libglvnd"
  # A double-buffered XRGB8888 window with a 24-bit depth buffer and 8-bit stencil.
  glxAttributes = [
    (0x800b'u32, visual),    # GLX_VISUAL_ID
    (0x8013'u32, glxConfig), # GLX_FBCONFIG_ID
    (0x8010'u32, 1'u32),     # GLX_DRAWABLE_TYPE = GLX_WINDOW_BIT
    (0x8011'u32, 1'u32),     # GLX_RENDER_TYPE = GLX_RGBA_BIT
    (0x8012'u32, 1'u32),     # GLX_X_RENDERABLE
    (0x22'u32, 0x8002'u32),  # GLX_X_VISUAL_TYPE = GLX_TRUE_COLOR
    (0x20'u32, 0x8000'u32),  # GLX_CONFIG_CAVEAT = GLX_NONE
    (0x23'u32, 0x8000'u32),  # GLX_TRANSPARENT_TYPE = GLX_NONE
    (2'u32, 24'u32),         # GLX_BUFFER_SIZE
    (5'u32, 1'u32),          # GLX_DOUBLEBUFFER
    (8'u32, 8'u32),          # GLX_RED_SIZE
    (9'u32, 8'u32),          # GLX_GREEN_SIZE
    (10'u32, 8'u32),         # GLX_BLUE_SIZE
    (11'u32, 0'u32),         # GLX_ALPHA_SIZE
    (12'u32, 24'u32),        # GLX_DEPTH_SIZE
    (13'u32, 8'u32),         # GLX_STENCIL_SIZE
  ]

proc sendGlxString(p: Peer, value: string) {.lameRaises.} =
  var outp = p.packet(1)
  var bytes = newSeq[byte](value.len + 1)
  for i, ch in value:
    bytes[i] = byte(ch)
  outp.put32(12, uint32(bytes.len))
  p.reply(outp, bytes)

func glxWindow(s: X11Server, p: Peer, resource: uint32): Window =
  let index = p.glxWindowSlot(resource)
  if index >= 0:
    s.window(p.glxWindows[index].window)
  else:
    s.window(resource)

proc dispatchGlx(s: X11Server, p: Peer, data: openArray[byte]) {.lameRaises.} =
  template require(test: bool, code: byte, bad = 0'u32) =
    if not test:
      p.error(code, bad)
      return
  template id(): uint32 = data.u32(4)
  case data[1]
  of 3, 24: # CreateContext or CreateNewContext
    let modern = data[1] == 24
    require(data.len == (if modern: 28 else: 24), 16)
    require(s.available(p, id), 14, id)
    require(data.u32(12) == 0, 2, data.u32(12))
    if modern:
      require(data.u32(8) == glxConfig, glxBadFbConfig, data.u32(8))
      require(data.u32(16) == 0x8014, 2, data.u32(16)) # GLX_RGBA_TYPE
    else:
      require(data.u32(8) == visual, 2, data.u32(8))
    let share = data.u32(if modern: 20 else: 16)
    require(share == 0 or share in p.glxContexts, glxBadContext, share)
    require(data[if modern: 24 else: 20] == 1, 8)
    require(p.glxContexts.len < maxGraphics, 11)
    p.glxContexts.add(id)
  of 4: # DestroyContext
    require(data.len == 8, 16)
    let index = p.glxContexts.find(id)
    require(index >= 0, glxBadContext, id)
    p.glxContexts.delete(index)
  of 6: # IsDirect
    require(data.len == 8, 16)
    require(id in p.glxContexts, glxBadContext, id)
    var outp = p.packet(1)
    outp[8] = 1
    p.transport.enqueue(outp)
  of 7: # QueryVersion
    require(data.len == 12, 16)
    var outp = p.packet(1)
    outp.put32(8, 1)
    outp.put32(12, 4)
    p.transport.enqueue(outp)
  of 14: # GetVisualConfigs
    require(data.len == 8, 16)
    require(id == 0, 2, id)
    let fields = [visual, 4'u32, 1, 8, 8, 8, 0, 0, 0, 0, 0, 1, 0, 24, 24, 8, 0, 0]
    var extra = default(array[fields.len * 4, byte])
    for i, value in fields:
      extra.put32(i * 4, value)
    var outp = p.packet(1)
    outp.put32(8, 1)
    outp.put32(12, uint32(fields.len))
    p.reply(outp, extra)
  of 18, 19: # QueryExtensionsString and QueryServerString
    require(data.len == (if data[1] == 18: 8 else: 12), 16)
    require(id == 0, 2, id)
    let name = if data[1] == 18: 3'u32 else: data.u32(8)
    case name
    of 1: p.sendGlxString("LAME")
    of 2: p.sendGlxString("1.4")
    of 3: p.sendGlxString(glxExtensions)
    of 0x20f6: p.sendGlxString("mesa") # GLX_VENDOR_NAMES_EXT
    else: p.error(2, name)
  of 20: # ClientInfo
    require(data.len >= 16, 16)
    require(uint64(data.len - 16) == ((uint64(data.u32(12)) + 3) and not 3'u64), 16)
  of 21: # GetFBConfigs
    require(data.len == 8, 16)
    require(id == 0, 2, id)
    var extra = default(array[glxAttributes.len * 8, byte])
    for i, pair in glxAttributes:
      extra.put32(i * 8, pair[0])
      extra.put32(i * 8 + 4, pair[1])
    var outp = p.packet(1)
    outp.put32(8, 1)
    outp.put32(12, uint32(glxAttributes.len))
    p.reply(outp, extra)
  of 25: # QueryContext
    require(data.len == 8, 16)
    require(id in p.glxContexts, glxBadContext, id)
    var outp = p.packet(1)
    var extra = default(array[24, byte])
    outp.put32(8, 3)
    extra.put32(0, 0x8013) # GLX_FBCONFIG_ID
    extra.put32(4, glxConfig)
    extra.put32(8, 0x8011) # GLX_RENDER_TYPE
    extra.put32(12, 0x8014)
    extra.put32(16, 0x800c) # GLX_SCREEN, 0
    p.reply(outp, extra)
  of 29: # GetDrawableAttributes
    require(data.len == 8, 16)
    let w = s.glxWindow(p, id)
    require(w != nil and not w.inputOnly, glxBadDrawable, id)
    var outp = p.packet(1)
    var extra = default(array[24, byte])
    outp.put32(8, 3)
    extra.put32(0, 0x8013) # GLX_FBCONFIG_ID
    extra.put32(4, glxConfig)
    extra.put32(8, 0x801d) # GLX_WIDTH
    extra.put32(12, uint32(w.width))
    extra.put32(16, 0x801e) # GLX_HEIGHT
    extra.put32(20, uint32(w.height))
    p.reply(outp, extra)
  of 31: # CreateWindow
    require(data.len >= 24 and (data.len - 24) mod 8 == 0, 16)
    require(data.u32(20) == uint32((data.len - 24) div 8), 16)
    require(id == 0, 2, id)
    require(data.u32(8) == glxConfig, glxBadFbConfig, data.u32(8))
    let w = s.window(data.u32(12))
    require(w != nil and not w.inputOnly, 3, data.u32(12))
    let resource = data.u32(16)
    require(s.available(p, resource), 14, resource)
    require(p.glxWindows.len < maxGraphics, 11)
    p.glxWindows.add((resource, w.xid))
  of 32: # DestroyWindow
    require(data.len == 8, 16)
    let index = p.glxWindowSlot(id)
    require(index >= 0, glxBadWindow, id)
    p.glxWindows.delete(index)
  else:
    p.error(1)
