when defined(nimony):
  include ../fixtures/nimonytest
else:
  import std/unittest

import lame/[server, windowcbor]

suite "Window management CBOR":
  test "an Atlas-installed codec round-trips the host window inventory":
    let windows = @[
      ManagedWindow(
        id: 71352,
        title: "Terminal 🖥",
        appId: "org.codeberg.dnkl.foot",
        bounds: Rect(x: -80, y: 0, width: 800, height: 400),
        minWidth: 40,
        minHeight: 16,
      )
    ]
    try:
      let encoded = encodeWindowInventory(windows)
      check encoded[0] == '\x81'
      check decodeWindowInventory(encoded) == windows
      check encodeWindowInventory(@[]) == "\x80"
      check decodeWindowInventory("\x80").len == 0
    except CborException as error:
      quit error.msg, 1

  test "wrong input type raises a catchable codec error":
    expect CborException:
      discard decodeWindowInventory("\xf5")
