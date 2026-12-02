version = "0.1.0"
author = "Jaremy Creechley"
description = "A Wayland display server in Nim"
srcDir = "src"

requires "nim >= 2.2.12"
requires "https://github.com/elcritch/cborious #e4838f5b7fce585046f3d773df45d83e20b5072a"

when defined(macosx):
  # The local display test presents a frame in a native Cocoa window.
  requires "metalx >= 0.4.3"
  requires "siwin >= 1.1.2"
