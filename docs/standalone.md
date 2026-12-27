# LAME on a DRM/KMS display

The standalone example runs on Linux and FreeBSD. It drives displays on one
DRM card and uses libseat to open the card and input devices.

## Build and start

Install Nimony, `pkg-config`, and the development files for the libraries
listed below. Run the build from the repository root.

```sh
mkdir -p build
nimony c -d:release --path:src --nimcache:build/nimony-kms-cache \
  --passC:"$(pkg-config --cflags libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)" \
  --passL:"$(pkg-config --libs libseat libdrm libinput xkbcommon gbm egl glesv2 xcursor)" \
  -o:build/lame-standalone examples/standalone.nim
```

To build without libXcursor (and so without any X11 library), add
`-d:lameNoXcursor` and leave `xcursor` out of both `pkg-config` lists. LAME
then reads the Xcursor theme files itself, searching `XCURSOR_PATH` (or
`~/.local/share/icons`, `~/.icons`, `/usr/share/icons` and `/usr/share/pixmaps`)
and following each theme's `Inherits` line, as libXcursor does. Without a
theme it draws a built-in arrow.

Start LAME from a seat that can acquire the DRM card. Substitute your own
card and evdev device paths. Give each mouse and keyboard its own `--input`
argument. Set `LIBSEAT_BACKEND=seatd` if you use seatd.

```sh
build/lame-standalone --drm /dev/dri/card0 \
  --input /dev/input/eventN --input /dev/input/eventM
```

Start clients with the `WAYLAND_DISPLAY` value that LAME prints, usually
`$XDG_RUNTIME_DIR/lame-standalone`. Pass `--socket` with an absolute path in
a private runtime directory to choose a different socket. The
[`simple-shm` client](../README.md#run-the-headless-server) is a quick way to
check that the output is updating.

LAME uses GLES and GBM for GPU rendering and falls back to CPU rendering
if GPU initialization fails. It advertises Linux DMA-BUF import when the
renderer supports it. A copy fence keeps the client's buffer alive until the
GPU finishes reading it. Mesa EGL clients use the advertised formats and
DRM device to render on the GPU. Native X11 EGL clients can use
[DRI3 and Present](native-x11.md#protocol-coverage) when `libxshmfence`
is installed. For the rendering and scanout tests, see the
[DRM/KMS test guide](testing.md#drmkms).

Mouse input and completed DRM page flips wake the compositor. LAME drains
libinput in batches of up to 256 events, checking a 2 ms budget every 16
events. If libinput still has events queued, the next iteration skips the
wait. When the pointer moves over a menu and the output is ready to draw,
LAME gives the client a chance to update the highlight in the cursor frame.

The cursor becomes visible on a page flip. Each output has at most one
frame awaiting GPU completion or a page flip. With EGL fence support, LAME
continues to handle input and client requests while the GPU renders. It
checks the fence at each iteration and limits the poll timeout to 1 ms
until the frame is ready for KMS. If no fence is available, LAME waits
for the GPU before submitting the flip.

### Start a session from a FreeBSD text console

With Xorg stopped, run the launcher from your console as a user in the
`video` group. It starts a private `seatd` instance and shuts it down with
your session. Install `seatd` and the apps for the mode you want. Build the
launcher with Nim 2.2.12 or later from the repository root.

```sh
nim c -d:release -o:build/startlame tools/startlame.nim
```

| Command | What opens | How to return to the console |
| --- | --- | --- |
| `./build/startlame wayland` | Foot | Exit the first Foot shell. |
| `./build/startlame x11` | Fluxbox and xterm | Exit Fluxbox from its desktop menu. |

The launcher tracks the compositor, the window manager, and the first terminal.
If the compositor exits, the launcher stops the other desktop processes it
started and returns to the console. Desktop clients start in separate terminal
sessions, so their child processes cannot continue reading from the console.
Ctrl+C and console hangup request an orderly shutdown. The compositor releases
its devices before `seatd-launch` stops the private seat daemon.
The existing `tools/start-lame.sh` command delegates to the same executable.

The default is `wayland`. For `x11`, add `-d:lameNativeX11` to the build
above. Native Wayland apps can also run in the X11 session. See the
[native X11 setup](native-x11.md#start-from-a-freebsd-console) for display
selection and alternative window managers.

To use the shorter commands `startlame x11` and `startlame wayland`, place
this wrapper on your PATH. Run the following from the repository root.

```sh
mkdir -p "$HOME/bin"
printf '#!/bin/sh\nexec "%s/tools/start-lame.sh" "$@"\n' "$PWD" > "$HOME/bin/startlame"
chmod +x "$HOME/bin/startlame"
```

The default devices match a QEMU VirtIO guest with connector `Virtual-1` and
input devices `event3`, `event4`, and `event5`. Pass your own standalone
arguments after the mode to replace those defaults. The launcher supplies
the Wayland socket.

```sh
./tools/start-lame.sh wayland --drm /dev/dri/card0 \
  --input /dev/input/eventN --input /dev/input/eventM
```

### Choose a window manager

The launcher reads `~/.config/lame/window-managers.json` each time you
start a session. If you set `XDG_CONFIG_HOME`, it looks in
`$XDG_CONFIG_HOME/lame/` instead. A missing file or key uses the
[defaults](../examples/window-managers.json).

```json
{
  "x11": "fluxbox",
  "wayland": "builtin"
}
```

- **X11** accepts a window manager executable such as `fluxbox` or `twm`.
  It runs alongside xterm and owns the session lifetime.
- **Wayland** uses LAME's floating window management with `builtin`.
  Choose `lame-tiler` for the bundled tiler in `build/lame-tiler`, or specify
  a program that speaks [LAME's private manager protocol](embedding.md#private-window-manager-protocol-v1).
  The launcher passes it a private socket path as its only argument.
  Standalone Wayland compositors such as Sway cannot fill this role.
  Closing the first Foot terminal ends the session and stops the manager.

Use an executable name on `PATH` or an absolute path. Values are single
executable names, so use a wrapper script if you need extra arguments.
The launcher validates the config before starting seatd. For a one-time
change, supply another file with `--config` or override the selected entry
with `LAME_X11_WM` or `LAME_WAYLAND_WM`.

```sh
startlame x11 --config ~/other-managers.json
LAME_WAYLAND_WM=lame-tiler startlame wayland
```

To use a window manager written for River, such as nimdow-wl, pass its
absolute path to the standalone host. LAME starts it on a private
connection; see [River window managers](embedding.md#river-window-managers).
Repeat `--river-arg` for each argument. The headless example takes the same
options.

```sh
build/lame-standalone --drm /dev/dri/card0 --river-window-manager /usr/bin/nimdow-wl
```

For external Wayland managers, replay the Atlas lock and add

`-d:lameWindowManager` to the [standalone build](#build-and-start).
You can combine it with `-d:lameNativeX11`. Build the bundled tiler with

```sh
atlas --project:. rep atlas.lock
nimony c -d:release -o:build/lame-tiler examples/tiler.nim
```

## Set the mode and scale

Pass `--connector DP-3` to choose a connected output. LAME normally uses its
active mode. To select a mode the monitor advertises, pass
`--mode 1920x1080@60`. The console on another VT can have its own mode.

For two monitors on the same card, list both connected ports in left-to-right
order. For example, `--connector DP-3 --connector DP-4` places DP-4 to the
right of DP-3. Each gets its own Wayland output. A shared `--mode` must be
supported by both monitors, and `--scale` applies to both. The output control
file addresses the first configured connector. If you unplug a monitor, the
remaining one becomes primary. Reconnecting the monitor adds it on the right.

Set `--scale 1.5` for fractional scaling. For example, a 3840×2160 output
at 1.5× gives apps a 2560×1440 logical desktop. Clients using integer
buffer scaling round up to the next whole scale.

To change the mode while LAME is running, start it with an output control
file. Add the seat and input arguments you use for your normal session.

```sh
control="$XDG_RUNTIME_DIR/lame-output"
build/lame-standalone --drm /dev/dri/card0 --connector DP-3 \
  --mode 1920x1080@60 --output-control "$control" &
lame_pid=$!
```

Once LAME prints its socket, write an advertised mode and send SIGHUP.

```sh
printf '%s\n' 3840x2160@60 > "$control"
kill -HUP "$lame_pid"
```

A mode change updates the existing Wayland output and keeps windows mapped.
LAME rejects modes the monitor does not advertise. Write `off` or `on` and
signal the process to turn the display off or back on. LAME keeps clients
connected across a connector disconnect or VT switch and resumes presentation
when it can acquire the output again.

## Clipboard, input methods, and locking

LAME launches each configured helper with a private Wayland connection via
`WAYLAND_SOCKET`. Use the absolute path to a foreground executable.
Helper launching requires FreeBSD or Linux with glibc 2.34 or later.

- Use `--clipboard-manager` for an `ext-data-control-v1` manager that keeps
  clipboard or primary selections after their owner exits. Each
  `--clipboard-arg` supplies one argument. For example, set
  `--clipboard-manager /usr/local/bin/wl-clip-persist --clipboard-arg --clipboard --clipboard-arg both`
  to keep both selections. [wl-clip-persist 0.5.0](https://github.com/Linus789/wl-clip-persist/tree/v0.5.0)
- Use `--input-method` with a helper that supports `zwp_input_method_v2` and
  `zwp_virtual_keyboard_v1`. Repeat `--input-method-arg` to pass arguments.
  The helper gets the active text field's state and can compose text or
  forward keys through its virtual keyboard. Its candidate popup follows
  the active text field's cursor rectangle and can move above the caret near
  the bottom of a display. Clicking a candidate keeps the text field focused.
- Use `--session-locker` with an `ext-session-lock-v1` locker that authenticates
  the user. Pass its arguments with `--locker-arg`. Send SIGUSR1 to the
  compositor to launch the locker or replace one that exited. Add
  `--lock-on-start` to launch it at startup.

The display stays locked if the locker exits. With `--lock-idle-seconds 300`,
LAME blanks a confirmed lock after five minutes without input, unless a
visible lock surface inhibits idle blanking. Input wakes the display to the
lock screen. If you explicitly powered off the output using the control file,
write `on` to restore it.

## Take a screenshot over MCP

Add `-d:lameDevControl` to the [standalone build](#build-and-start). For
Fluxbox include `-d:lameNativeX11` too. Build the separate stdio adapter
with Nim 2, pkg-config and libpng. From the repository root, run

```sh
nim c -d:release --passC:"$(pkg-config --cflags libpng)" \
  --passL:"$(pkg-config --libs libpng)" -o:build/lame-mcp tools/lame_mcp.nim
codex mcp add lame -- "$PWD/build/lame-mcp"
```

The second command registers the adapter once for Codex. Other MCP clients
can launch the same executable over stdio. Start a new desktop with one of
these commands from the console.

```sh
LAME_DEV_CONTROL=1 startlame x11
LAME_DEV_CONTROL=1 startlame wayland
```

Call `lame_screenshot` for an inline PNG and the PID and pixel dimensions.
With multiple sessions, use `lame_sessions` to list PIDs and pass
`{"pid":1234}` to select one. The adapter also accepts `--pid PID` and
`--timeout MS` (default 15000). Each capture waits for a new page flip on
the primary display and includes the visible cursor. Capture requires a
monotonic KMS presentation clock and stops during a lock, VT switch, output
loss or portal selection.

**Enable this only in a trusted session.** Any process running as your user
can request the full screen without a prompt while the endpoint is active.
The compositor listens on `/tmp/lame-dev-<uid>/<pid>.sock` with mode 0600 in
a private directory. The adapter sends the image directly to the MCP client.
Start LAME without `LAME_DEV_CONTROL=1` to disable the socket. Builds without
`-d:lameDevControl` omit the listener entirely.

The stdio adapter is adapted from Merenda's development control under the
[BSD 3-Clause license](../tools/mcp/LICENSE).

## Take a screenshot with grim

Use `--capture-helper` to run a trusted capture command once at startup.
Give each argument its own `--capture-arg`. The example uses grim with
`ext-image-copy-capture-v1` support, as in grim 1.5.0.

```sh
build/lame-standalone --drm /dev/dri/card0 \
  --capture-helper /usr/local/bin/grim \
  --capture-arg -t --capture-arg png \
  --capture-arg "$XDG_RUNTIME_DIR/screenshot.png"
```

Add `--capture-arg -c` to include the cursor. The capture uses a completed
DRM page flip and requires a monotonic presentation clock. Locking, a mode
change, output loss, or a VT switch ends existing capture sessions.

To let desktop apps request captures, use the
[Screenshot and ScreenCast portals](portals.md). For a view-only local VNC
connection, see the [KMS mirror](../examples/vnc/README.md#standalone-kms-mirror).
