## The core US keyboard map exposed to X11 clients (X keycode = evdev + 8).

func keySymbols*(keycode: int): tuple[plain, shifted: uint32] =
  let code = keycode - 8
  let (row, column) =
    if code in 2 .. 13: (0, code - 2)
    elif code in 16 .. 27: (1, code - 16)
    elif code in 30 .. 41: (2, code - 30)
    elif code in 43 .. 53: (3, code - 43)
    else: (-1, 0)
  if row >= 0:
    const plain = ["1234567890-=", "qwertyuiop[]", "asdfghjkl;'`", "\\zxcvbnm,./"]
    const shifted = ["!@#$%^&*()_+", "QWERTYUIOP{}", "ASDFGHJKL:\"~", "|ZXCVBNM<>?"]
    return (uint32(plain[row][column]), uint32(shifted[row][column]))
  let keysym = case code
    of 1: 0xff1b'u32 # Escape
    of 14: 0xff08'u32 # BackSpace
    of 15: 0xff09'u32 # Tab
    of 28: 0xff0d'u32 # Return
    of 29: 0xffe3'u32 # Control_L
    of 42: 0xffe1'u32 # Shift_L
    of 54: 0xffe2'u32 # Shift_R
    of 56: 0xffe9'u32 # Alt_L
    of 57: 0x20'u32
    of 58: 0xffe5'u32 # Caps_Lock
    of 59 .. 68: uint32(0xffbe + code - 59)
    of 69: 0xff7f'u32 # Num_Lock
    of 87, 88: uint32(0xffc8 + code - 87)
    of 96: 0xff8d'u32 # KP_Enter
    of 97: 0xffe4'u32 # Control_R
    of 100: 0xffea'u32 # Alt_R
    of 102: 0xff50'u32 # Home
    of 103: 0xff52'u32 # Up
    of 104: 0xff55'u32 # Page_Up
    of 105: 0xff51'u32 # Left
    of 106: 0xff53'u32 # Right
    of 107: 0xff57'u32 # End
    of 108: 0xff54'u32 # Down
    of 109: 0xff56'u32 # Page_Down
    of 110: 0xff63'u32 # Insert
    of 111: 0xffff'u32 # Delete
    of 125: 0xffeb'u32 # Super_L
    of 126: 0xffec'u32 # Super_R
    else: 0'u32
  (keysym, 0'u32)

const modifierKeycodes* = [
  50'u8, 62, # Shift
  66, 0,     # Lock
  37, 105,   # Control
  64, 108,   # Mod1 (Alt)
  77, 0,     # Mod2 (Num Lock)
  0, 0,
  133, 134,  # Mod4 (Super)
  0, 0,
]
