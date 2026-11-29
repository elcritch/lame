# Lame

Lame is the start of a Wayland display server written in Nim. The protocol library currently reads Wayland message headers from partial socket data. A separate macOS smoke test opens a Siwin window, clears a drawable through MetalX, submits it for presentation, and waits for the command buffer to complete.

## Local development

Install Nim 2.2.12 or later and Atlas. On macOS, the display test also needs the Apple command-line tools and a logged-in graphical session with a Metal device.

```sh
atlas install
nim test
nim testLocal
```

`nim test` runs the protocol tests. `nim testLocal` briefly opens and closes the test window. Use `nim testAll` to exercise the protocol tests under ARC, ORC, and atomicArc. To reproduce the pinned macOS dependency versions, run `atlas rep atlas.lock`.

The project plan covers client interoperability, shared-memory buffers, and the Nim code available for each milestone. [Implementation plan](PLAN.md)
