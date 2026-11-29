version = "0.1.0"
author = "Jaremy Creechley"
description = "A Wayland display server in Nim"
srcDir = "src"

requires "nim >= 2.2.12"

when defined(macosx):
  # The local display test presents a frame in a native Cocoa window.
  requires "metalx >= 0.4.3"
  requires "siwin >= 1.1.2"
