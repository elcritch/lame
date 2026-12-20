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
GPU finishes reading it. For the rendering and scanout tests, see the
[DRM/KMS test guide](testing.md#drmkms).

### Start a session from a FreeBSD text console

With Xorg stopped, run the launcher from your console as a user in the
`video` group. It starts a private `seatd` instance and shuts it down with
your session. Install `seatd` and the apps for the mode you want.

| Command | What opens | How to return to the console |
| --- | --- | --- |
| `./tools/start-lame.sh wayland` | Foot | Exit the first Foot shell. |
| `./tools/start-lame.sh x11` | Fluxbox and xterm | Exit Fluxbox from its desktop menu. |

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
