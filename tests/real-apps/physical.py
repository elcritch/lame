#!/usr/bin/env python3
"""Exercise Foot and Alacritty across Linux or FreeBSD DRM/KMS transitions on spare VTs."""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from clipboard import atomic_write, start_terminals, transfer
from session import ensure_running, read_trace, require, wait_for


SCRIPT = Path(__file__).resolve()
WATCHDOG_SECONDS = 100


def write_json(path, value):
  atomic_write(path, json.dumps(value, indent=2) + "\n")


def console_vt(args, number=None):
  # SSH stdin cannot service VT ioctls. The explicit console device is used for
  # both queries and switches, and timeout also bounds a stalled sudo child.
  command = ["sudo", "-n", "/usr/bin/timeout", "-k", "2", "4"]
  if platform.system() == "Linux":
    command += [args.evdev_input, args.console_device]
    query, switch = ["active"], ["switch"]
  else:
    command += ["/bin/sh", "-c", 'console=$1; shift; exec /usr/sbin/vidcontrol "$@" < "$console"',
                "vidcontrol", args.console_device]
    query, switch = ["-i", "active"], ["-s"]
  if number is None:
    return int(subprocess.check_output([*command, *query], text=True, timeout=7))
  subprocess.run([*command, *switch, str(number)], check=True, timeout=7)
  wait_for(lambda: console_vt(args) == number, f"active VT {number}")


def tty_name(number):
  return f"tty{number}" if platform.system() == "Linux" else f"ttyv{number - 1:x}"


def idle_getty(number):
  result = subprocess.run(["ps", "-t", tty_name(number), "-o", "comm="],
                          capture_output=True, timeout=5, text=True)
  return result.returncode == 0 and result.stdout.split() in (["getty"], ["agetty"])


def output_state(args):
  words = subprocess.check_output([args.kms_probe, args.drm, args.connector], timeout=3,
                                  text=True).split()
  return {key: int(value) for key, value in (word.split("=", 1) for word in words)}


def mode_matches(state, mode):
  if mode is None:
    return state["connected"] and (state["dpms"] > 0 or not state["active"])
  return (state["connected"] and state["dpms"] <= 0 and state["active"] and state["fb"] and
          (state["width"], state["height"], state["hz"]) == tuple(mode))


def desktop_session_active(args):
  if not args.consolekit:
    return None
  output = subprocess.check_output(["ck-list-sessions"], timeout=5, text=True)
  device = f"/dev/{tty_name(args.baseline_vt)}"
  return any(re.search(rf"(?m)^\s*display-device = '?{device}'?\s*$", block) and
             re.search(r"(?m)^\s*active = TRUE\s*$", block)
             for block in re.split(r"(?=^Session\S*:\s*$)", output, flags=re.MULTILINE))


def desktop_state(args):
  socket = Path(args.baseline_socket)
  env = dict(os.environ, WAYLAND_DISPLAY=str(socket))
  env.pop("WAYLAND_SOCKET", None)
  roundtrip = False
  if socket.is_socket():
    try:
      result = subprocess.run(["wayland-info"], env=env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=3)
      roundtrip = result.returncode == 0
    except subprocess.TimeoutExpired:
      pass
  pids = {}
  for name in args.desktop_process:
    result = subprocess.run(["pgrep", "-u", str(os.getuid()), "-x", name],
                            capture_output=True, text=True, timeout=3)
    require(result.returncode in (0, 1), f"Could not query process {name}: {result.stderr}")
    pids[name] = [int(value) for value in result.stdout.split()]
  return dict(active_vt=console_vt(args), desktop_pids=pids, wayland_roundtrip=roundtrip,
              consolekit_active=desktop_session_active(args),
              seatd_socket=Path(args.seatd_socket).is_socket(), drm=output_state(args))


def verify_restored(args, baseline, log):
  mode = [baseline["drm"][key] for key in ("width", "height", "hz")]

  def matching():
    current = desktop_state(args)
    write_json(log, current)
    keys = ("active_vt", "desktop_pids", "wayland_roundtrip", "consolekit_active", "seatd_socket")
    if all(current[key] == baseline[key] for key in keys) and mode_matches(current["drm"], mode):
      return current
    return None

  wait_for(matching, "the original desktop session and physical scanout", 15)
  print(f"Restored VT {baseline['active_vt']}, desktop session and {mode[0]}x{mode[1]}@{mode[2]} scanout",
        flush=True)


def process_start(pid):
  result = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)],
                          capture_output=True, timeout=3, text=True)
  return result.stdout.strip()


def launch_recorded(record, read_fd, command):
  pid = os.getpid()
  start = process_start(pid)
  require(start and os.getpgid(pid) == pid, "Could not identify test process group")
  write_json(record, dict(pid=pid, started=start))
  if os.read(read_fd, 1) != b"A":
    return
  os.close(read_fd)
  os.execvpe(command[0], command, os.environ)


def start_recorded(command, *, name, env, runtime, logs, processes):
  record = runtime / "processes" / f"{name}.json"
  log = logs / f"{name}.log"
  read_fd, write_fd = os.pipe()
  try:
    with log.open("wb") as out:
      process = subprocess.Popen([sys.executable, "-B", SCRIPT, "--launch-recorded",
                                  record, str(read_fd), *command], env=env, stdin=subprocess.DEVNULL,
                                 stdout=out, stderr=out, start_new_session=True, pass_fds=(read_fd,))
      processes.append(process)

    def registered():
      ensure_running(process, log)
      return record.is_file()

    wait_for(registered, f"watchdog registration for {name}")
    os.write(write_fd, b"A")
    return process
  finally:
    os.close(read_fd)
    os.close(write_fd)


def signal_group(pid, sig):
  try:
    if os.getpgid(pid) == pid:
      os.killpg(pid, sig)
  except ProcessLookupError:
    pass


def watchdog(runtime, lease_fd):
  config = json.loads((runtime / "watchdog.json").read_text())
  args, baseline = argparse.Namespace(**config["options"]), config["baseline"]
  atomic_write(runtime / "watchdog-ready", "ready\n")
  while select.select([lease_fd], [], [], WATCHDOG_SECONDS)[0]:
    message = os.read(lease_fd, 128)
    if b"D" in message:
      return
    if not message:
      break
  if not (runtime / "watchdog-armed").is_file():
    return
  print("Watchdog lease ended. Restoring the original desktop VT.", flush=True)
  records = [json.loads(path.read_text()) for path in (runtime / "processes").glob("*.json")]
  for sig in (signal.SIGTERM, signal.SIGKILL):
    for record in records:
      if process_start(record["pid"]) == record["started"]:
        signal_group(record["pid"], sig)
    if sig == signal.SIGTERM:
      time.sleep(1)
  if console_vt(args) != baseline["active_vt"]:
    console_vt(args, baseline["active_vt"])
  verify_restored(args, baseline, Path(args.logs) / "watchdog-restored.json")


def stop_process(process):
  if process.poll() is None:
    signal_group(process.pid, signal.SIGTERM)
    try:
      process.wait(timeout=3)
    except subprocess.TimeoutExpired:
      signal_group(process.pid, signal.SIGKILL)
      process.wait(timeout=3)


class EvdevInput:
  def __init__(self, args, server=None, socket=None):
    self.args = args
    self.server = server
    self.socket = socket

  def request(self, operation, *values):
    args = self.args
    if operation != "probe":
      require(self.server.poll() is None and self.socket.is_socket(),
              "Controlled evdev input requires the private LAME server and socket")
    subprocess.run(["sudo", "-n", args.evdev_input, args.console_device, str(args.vt),
                    args.keyboard_device, args.keyboard_name, args.pointer_device, args.pointer_name,
                    operation, *map(str, values)], check=True, timeout=5)

  def fresh_serial(self):
    self.request("shift")

  def paste(self):
    self.request("paste")

  def focus(self, terminal):
    if terminal.focused():
      return
    # Foot extends beyond the cascaded Alacritty window, which is taller.
    candidates = ((22, 75), (400, 50), (255, 35), (185, 26), (32, 90), (13, 70), (8, 48), (510, 85))
    if terminal.name == "alacritty":
      candidates = ((110, 270), (70, 170), (45, 114), (165, 355), (95, 220), (130, 320),
                    (55, 142), (210, 470))
    for x, y in candidates:
      self.request("reset")
      self.request("move", x, y)
      time.sleep(0.06)
      if terminal.pointer_over_body():
        self.request("click")
        wait_for(terminal.focused, f"{terminal.name} keyboard focus", 3)
        return
    raise RuntimeError(f"Could not place the pointer in {terminal.name}. See {terminal.log}")


def client_modes(env):
  output = subprocess.check_output(["wayland-info"], env=env, timeout=3, text=True)
  modes = set()
  for block in re.split(r"(?=\ninterface:)", output):
    if not re.search(r"interface:\s*'wl_output'", block):
      continue
    for mode in re.split(r"\n\s*mode:\s*\n", block)[1:]:
      width = re.search(r"width:\s*(\d+)", mode)
      height = re.search(r"height:\s*(\d+)", mode)
      refresh = re.search(r"refresh:\s*(\d+(?:\.\d+)?)\s+Hz", mode)
      if width and height and refresh and re.search(r"flags:.*current", mode):
        modes.add((int(width[1]), int(height[1]), int(float(refresh[1]) + 0.5)))
  return modes


def mode_dimensions(specification):
  return tuple(map(int, re.split("[x@]", specification)))


def check_capture(data, mode, marker):
  header = re.match(rb"P6\n(\d+) (\d+)\n255\n", data)
  require(header, "Capture did not produce a binary RGB PPM")
  width, height = (int(value) for value in header.groups())
  require((width, height) == mode[:2], f"Unexpected capture size {width}x{height}")
  require(len(data) - header.end() == width * height * 3, "Incomplete capture")
  sample = memoryview(data)[header.end():]
  if marker is None:
    require(data.count(b"\0", header.end()) == len(sample), "Locked mirror contained desktop pixels")
  else:
    # Terminal cell backgrounds contain long runs of this checkpoint's color.
    run = marker * 8
    offset = data.find(run, header.end())
    while offset >= 0 and (offset - header.end()) % 3:
      offset = data.find(run, offset + 1)
    require(offset >= 0, f"Missing terminal marker {marker.hex()} at a pixel boundary")
  return dict(width=width, height=height, sha256=hashlib.sha256(sample).hexdigest(),
              marker=marker.hex() if marker is not None else "black")


def run_checks(args, runtime, logs, env, server, socket, control, disconnected, start, heartbeat, report):
  server_log = logs / "standalone.log"
  terminal_env = dict(env, WAYLAND_DEBUG="client")
  if not args.accelerated_clients:
    terminal_env["LIBGL_ALWAYS_SOFTWARE"] = "1"

  def start_terminal(command, *, name):
    return start(command, name=name, env=terminal_env)

  terminals = start_terminals(runtime, logs, start_terminal)
  foot, alacritty = terminals
  controls = EvdevInput(args, server, socket)
  simple_name = "simple-shm"
  simple = start([args.simple_shm], name=simple_name, env=env) if args.simple_shm else None
  initial, alternate = map(mode_dimensions, (args.initial_mode, args.alternate_mode))

  def mirror(mode, marker):
    color = marker.hex() if marker is not None else "000000"
    captured = subprocess.check_output(
        [args.vnc_viewer, runtime / "mirror.rfb", "zrle", "snapshot", color], timeout=10)
    return check_capture(captured, mode, marker)

  def record_output(label, size=None):
    heartbeat()
    ensure_running(server, server_log)
    require(console_vt(args) == args.vt, f"The test VT is inactive at {label}")

    def matching():
      state = output_state(args)
      return state if mode_matches(state, size) else None

    state = wait_for(matching, f"physical DRM state at {label}", 10)
    row = dict(checkpoint=label, drm=state)
    report["output"].append(row)
    if size:
      wait_for(lambda: size in client_modes(env), f"Wayland output mode {size}", 5)
      row["wayland_mode"] = size
    inspect = size and not label.startswith("soak-")
    screenshot = args.grim and label == "alternate-mode"
    marker = hashlib.sha256(label.encode()).digest()[:3] if inspect and (args.vnc_viewer or screenshot) else None
    for terminal in terminals:
      terminal.checkpoint(label, require_frame=size is not None, marker=marker)
    if inspect and args.vnc_viewer:
      row["vnc"] = mirror(size, marker)
    if screenshot:
      (runtime / "capture-now").touch()
      wait_for(lambda: "Capture helper exited" in read_trace(server_log), "private grim screenshot", 10)
      row["screenshot"] = check_capture((runtime / "screenshot.ppm").read_bytes(), size, marker)

    if simple:
      ensure_running(simple, logs / f"{simple_name}.log")
      if size:
        framebuffers = set()

        def new_framebuffer():
          state = matching()
          if state:
            framebuffers.add(state["fb"])
          return len(framebuffers) >= 2

        wait_for(new_framebuffer, f"two active framebuffer IDs at {label}", 6)
        row["framebuffer_ids"] = sorted(framebuffers)
    write_json(logs / "checkpoints.json", report)
    print(f"{label}: CRTC {state['crtc']} {state['width']}x{state['height']}@{state['hz']}, "
          f"DPMS {state['dpms']}, active={state['active']}", flush=True)

  def clipboard(source, destination, label, action=None):
    heartbeat()
    transfer(controls, source, destination, label, report["clipboard"], disruption=action)
    write_json(logs / "checkpoints.json", report)

  def change_output(command, label, size=None):
    ensure_running(server, server_log)
    require(console_vt(args) == args.vt, "Output control requires the active test VT")
    atomic_write(control, command + "\n")
    server.send_signal(signal.SIGHUP)
    record_output(label, size)

  def power_cycle(label, size):
    change_output("off", label + "-off")
    change_output("on", label + "-on", size)

  def stop_simple():
    simple.send_signal(signal.SIGINT)
    require(simple.wait(timeout=5) == 0, "simple-shm did not shut down cleanly")
    frames = re.search(r"Completed (\d+) frame callbacks", read_trace(logs / f"{simple_name}.log"))
    require(frames and int(frames[1]) > 2, "simple-shm did not report active frame callbacks")
    report["simple_shm_frames"] = report.get("simple_shm_frames", 0) + int(frames[1])

  def reconnect():
    atomic_write(disconnected, "simulate connector loss\n")
    try:
      record_output("simulated-disconnected")
      time.sleep(0.25)
      require(mode_matches(output_state(args), None), "Physical scanout did not stay paused")
    finally:
      disconnected.unlink(missing_ok=True)
    record_output("simulated-reconnected", initial)

  def reactivate_vt(label):
    heartbeat()
    require(idle_getty(args.away_vt), "The alternate VT is no longer idle")
    offset = server_log.stat().st_size
    console_vt(args, args.away_vt)
    wait_for(lambda: "KMS seat deactivation acknowledged" in read_trace(server_log, offset),
             "seatd deactivation", 6)
    for terminal in terminals:
      terminal.checkpoint(label + "-inactive", require_frame=False)
    console_vt(args, args.vt)
    record_output(label + "-reactivated", initial)

  record_output("initial-mode", initial)
  if args.vnc_viewer:
    (runtime / "request-lock").touch()
    server.send_signal(signal.SIGUSR1)
    wait_for(lambda: (runtime / "lock-confirmed").exists(), "lock on a completed physical flip", 8)
    report["locked_mirror"] = mirror(initial, None)
    (runtime / "request-unlock").touch()
    wait_for(lambda: (runtime / "unlocked").exists(), "trusted fixture to unlock", 8)
    record_output("after-unlock", initial)
  clipboard(foot, alacritty, "initial-forward")
  clipboard(alacritty, foot, "initial-return")
  change_output(args.alternate_mode, "alternate-mode", alternate)
  if args.flip_trace:
    heartbeat()
    stop_simple()
    trace = logs / "page-flips.tsv"
    require(trace.is_file(), "The flip tracer did not record any page flips")
    time.sleep(0.5)
    idle_offset = trace.stat().st_size
    time.sleep(5)
    offset = trace.stat().st_size
    with trace.open("rb") as samples:
      samples.seek(idle_offset)
      idle_flips = samples.read(offset - idle_offset).count(b"\n")
    animation = start([args.simple_shm, "180"], name="flip-trace-simple-shm", env=env)
    require(animation.wait(timeout=25) == 0 and
            "Completed 180 frame callbacks" in read_trace(logs / "flip-trace-simple-shm.log"),
            "simple-shm did not complete the 180-frame page-flip capture")
    with trace.open("rb") as samples:
      samples.seek(offset)
      capture = samples.read()
    require(capture.count(b"\n") > 1, "The flip tracer did not capture a sequence of page flips")
    filename = "4k-flips.tsv" if alternate[:2] == (3840, 2160) else "alternate-flips.tsv"
    (logs / filename).write_bytes(capture)
    report["flip_capture"] = dict(mode=args.alternate_mode, idle_seconds=5, idle_flips=idle_flips,
                                  samples=capture.count(b"\n"), file=filename)
    simple_name = "simple-shm-resumed"
    simple = start([args.simple_shm], name=simple_name, env=env)
  clipboard(foot, alacritty, "across-output-power", lambda: power_cycle("output", alternate))
  change_output(args.initial_mode, "return-to-initial-mode", initial)
  clipboard(alacritty, foot, "across-connector-loss", reconnect)
  clipboard(foot, alacritty, "across-vt-switch", lambda: reactivate_vt("vt"))

  offset = server_log.stat().st_size
  invalid = args.rejected_mode
  atomic_write(control, invalid + "\n")
  server.send_signal(signal.SIGHUP)
  wait_for(lambda: f"KMS output request {invalid} rejected" in read_trace(server_log, offset),
           "invalid mode rejection")
  record_output("invalid-mode-rejected", initial)
  clipboard(alacritty, foot, "final-return")

  soak_start = time.monotonic()
  for iteration in range(1, (args.soak_seconds + args.soak_interval - 1) // args.soak_interval + 1):
    wake = soak_start + min(args.soak_seconds, iteration * args.soak_interval)
    while time.monotonic() < wake:
      heartbeat()
      ensure_running(server, server_log)
      for terminal in terminals:
        terminal.running()
      time.sleep(min(20, max(0, wake - time.monotonic())))
    label = f"soak-{iteration:03d}"
    if iteration % 2:
      change_output(args.alternate_mode, label + "-mode", alternate)
      clipboard(foot, alacritty, label + "-selection", lambda: power_cycle(label, alternate))
    else:
      change_output(args.initial_mode, label + "-mode", initial)
      clipboard(alacritty, foot, label + "-selection", lambda: reactivate_vt(label))
    rss = subprocess.check_output(["ps", "-p", str(server.pid), "-o", "rss="], text=True, timeout=3)
    report["soak"].append(dict(cycle=iteration, compositor_rss_kib=int(rss)))
    write_json(logs / "checkpoints.json", report)
    print(f"{label} passed, compositor RSS {rss.strip()} KiB", flush=True)

  for terminal in terminals:
    atomic_write(logs / f"{terminal.name}-pty.json", terminal.state.read_text() + "\n")
    terminal.shutdown()
  if simple:
    stop_simple()


def exercise(args, logs, report, baseline, lock_fd):
  with tempfile.TemporaryDirectory(prefix="lame-physical-") as name:
    runtime = Path(name)
    (runtime / "processes").mkdir()
    socket = runtime / "wayland-lame"
    control = runtime / "output-control"
    disconnected = runtime / "simulate-disconnect"
    atomic_write(control, args.initial_mode + "\n")
    write_json(runtime / "watchdog.json", dict(options=vars(args), baseline=baseline))
    read_fd, write_fd = os.pipe()
    try:
      with (logs / "watchdog.log").open("wb") as out:
        sentinel = subprocess.Popen([sys.executable, "-B", SCRIPT, "--watchdog", runtime, str(read_fd)],
                                   stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                                   start_new_session=True, pass_fds=(read_fd, lock_fd))
    except BaseException:
      os.close(write_fd)
      raise
    finally:
      os.close(read_fd)
    processes = []
    previous_handlers = {}
    armed = runtime / "watchdog-armed"

    def interrupted(signum, _):
      raise InterruptedError(f"Received {signal.Signals(signum).name}")

    def heartbeat():
      ensure_running(sentinel, logs / "watchdog.log")
      os.write(write_fd, b"H")

    def start(command, *, name, env):
      heartbeat()
      return start_recorded(command, name=name, env=env, runtime=runtime, logs=logs,
                            processes=processes)

    try:
      wait_for(lambda: (runtime / "watchdog-ready").is_file(), "the restoration watchdog")
      for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        previous_handlers[sig] = signal.signal(sig, interrupted)
      require(console_vt(args) == args.baseline_vt and idle_getty(args.vt) and idle_getty(args.away_vt),
              "The baseline and spare VTs changed since preflight")
      heartbeat()
      atomic_write(armed, "ready to switch VTs\n")
      console_vt(args, args.vt)
      if args.consolekit:
        wait_for(lambda: not desktop_session_active(args), "ConsoleKit releasing the desktop VT")
      env = dict(os.environ)
      for key in ("DISPLAY", "SWAYSOCK", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "WAYLAND_DEBUG",
                  "LD_PRELOAD", "LAME_TEST_DISCONNECTED", "LAME_TEST_CONNECTOR"):
        env.pop(key, None)
      env.update(XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(runtime / "config"),
                 XDG_CACHE_HOME=str(runtime / "cache"), XDG_DATA_HOME=str(runtime / "data"))
      preload = [args.connector_loss]
      if args.flip_trace:
        preload.append(args.flip_trace)
      server_env = dict(env, LIBSEAT_BACKEND="seatd", SEATD_SOCK=args.seatd_socket,
                        LD_PRELOAD=" ".join(preload), LAME_TEST_CONNECTOR=args.connector,
                        LAME_TEST_DISCONNECTED=str(disconnected))
      if args.flip_trace:
        server_env["LAME_FLIP_TRACE"] = str(logs / "page-flips.tsv")
      client_env = dict(env, WAYLAND_DISPLAY=socket.name)
      command = [args.standalone, "--drm", args.drm, "--connector", args.connector,
                 "--mode", args.initial_mode, "--socket", socket, "--output-control", control,
                 "--input", args.keyboard_device, "--input", args.pointer_device]
      if args.vnc_viewer:
        command += ["--vnc-socket", runtime / "mirror.rfb", "--session-locker", sys.executable,
                    "--locker-arg", SCRIPT.parents[1] / "vnc" / "lock_desktop.py",
                    "--locker-arg", runtime]
      if args.grim:
        command += ["--capture-helper", sys.executable, "--capture-arg", "-B", "--capture-arg", SCRIPT,
                    "--capture-arg", "--capture-when-ready", "--capture-arg", args.grim,
                    "--capture-arg", runtime]
      server = start(command, name="standalone", env=server_env)

      def ready():
        ensure_running(server, logs / "standalone.log")
        return socket.is_socket()

      wait_for(ready, "the standalone LAME Wayland socket", 12)
      run_checks(args, runtime, logs, client_env, server, socket, control, disconnected, start,
                 heartbeat, report)
      server.terminate()
      require(server.wait(timeout=5) == 0 and not socket.exists(), "LAME did not shut down cleanly")
    finally:
      for sig in previous_handlers:
        signal.signal(sig, signal.SIG_IGN)
      try:
        for process in reversed(processes):
          stop_process(process)
        if armed.is_file():
          if console_vt(args) != baseline["active_vt"]:
            console_vt(args, baseline["active_vt"])
          verify_restored(args, baseline, logs / "desktop-after.json")
          report["desktop_restored"] = True
        os.write(write_fd, b"D")
      finally:
        os.close(write_fd)
        try:
          require(sentinel.wait(timeout=60) == 0, f"Restoration watchdog failed. See {logs / 'watchdog.log'}")
          if (logs / "watchdog-restored.json").is_file():
            report["desktop_restored"] = True
        finally:
          for sig, old in previous_handlers.items():
            signal.signal(sig, old)


def preflight(args):
  commands = ["sudo", "ps", "pgrep", "wayland-info", "foot", "alacritty"]
  if args.consolekit:
    commands.append("ck-list-sessions")
  missing = [command for command in commands if shutil.which(command) is None]
  require(not missing, f"Missing dependencies: {', '.join(missing)}")
  for path in (args.kms_probe, args.evdev_input, args.standalone, args.simple_shm, args.vnc_viewer, args.grim):
    if path:
      require(Path(path).is_file() and os.access(path, os.X_OK), f"Expected an executable: {path}")
  if args.vnc_viewer and args.standalone:
    help_text = subprocess.check_output([args.standalone, "--help"], text=True, timeout=3)
    require("--vnc-socket" in help_text, "The standalone binary needs live VNC mirroring")
    require((SCRIPT.parents[1] / "vnc" / "lock_desktop.py").is_file(), "Missing private lock fixture")
  require(Path(args.connector_loss).is_file(), "Expected the connector-loss test library")
  if args.flip_trace:
    require(Path(args.flip_trace).is_file(), "Expected the flip-trace test library")
  require(idle_getty(args.vt) and idle_getty(args.away_vt), "Both spare VTs must run only getty")
  baseline = desktop_state(args)
  require(baseline["active_vt"] == args.baseline_vt, "The configured desktop VT is not active")
  require(baseline["seatd_socket"] and baseline["wayland_roundtrip"],
          "The seatd socket and baseline Wayland roundtrip must be available")
  require(baseline["consolekit_active"] is not False and all(baseline["desktop_pids"].values()),
          "The selected baseline desktop session must be active")
  mode = [baseline["drm"][key] for key in ("width", "height", "hz")]
  require(mode_matches(baseline["drm"], mode), "The selected connector has no active baseline scanout")
  EvdevInput(args).request("probe")
  return baseline


def main():
  if len(sys.argv) == 4 and sys.argv[1] == "--capture-when-ready":
    grim, runtime = sys.argv[2], Path(sys.argv[3])
    wait_for(lambda: (runtime / "capture-now").exists(), "physical capture request", 120)
    os.execv(grim, [grim, "-t", "ppm", str(runtime / "screenshot.ppm")])
  if len(sys.argv) >= 5 and sys.argv[1] == "--launch-recorded":
    launch_recorded(Path(sys.argv[2]), int(sys.argv[3]), sys.argv[4:])
    return
  if len(sys.argv) == 4 and sys.argv[1] == "--watchdog":
    watchdog(Path(sys.argv[2]), int(sys.argv[3]))
    return

  parser = argparse.ArgumentParser(description=__doc__)
  parser.add_argument("--run", action="store_true", help="switch VTs and run the physical test")
  parser.add_argument("--standalone", help="Nimony-built standalone LAME binary")
  parser.add_argument("--kms-probe", required=True, help="compiled drm-output helper")
  parser.add_argument("--evdev-input", required=True, help="compiled evdev-input helper")
  parser.add_argument("--connector-loss", required=True, help="compiled connector-loss shared library")
  parser.add_argument("--drm", required=True, help="DRM card device")
  parser.add_argument("--connector", required=True, help="physical connector name")
  parser.add_argument("--baseline-socket", required=True, help="active desktop Wayland socket")
  parser.add_argument("--baseline-vt", type=int, required=True)
  parser.add_argument("--vt", type=int, required=True, help="spare getty VT for LAME")
  parser.add_argument("--away-vt", type=int, required=True, help="second spare getty VT for seat loss")
  parser.add_argument("--desktop-process", action="append", default=[],
                      help="baseline desktop process name to verify after restoration, repeat as needed")
  parser.add_argument("--consolekit", action="store_true", help="verify ConsoleKit handoff and restoration")
  parser.add_argument("--console-device", default="/dev/tty0" if platform.system() == "Linux" else "/dev/ttyv0")
  parser.add_argument("--seatd-socket", default="/var/run/seatd.sock")
  parser.add_argument("--keyboard-device", required=True)
  parser.add_argument("--keyboard-name", required=True, help="identifying fragment of the evdev device name")
  parser.add_argument("--pointer-device", required=True)
  parser.add_argument("--pointer-name", required=True, help="identifying fragment of the evdev device name")
  parser.add_argument("--initial-mode", required=True, help="WIDTHxHEIGHT@HZ")
  parser.add_argument("--alternate-mode", required=True, help="WIDTHxHEIGHT@HZ")
  parser.add_argument("--rejected-mode", default="4096x1234@60", help="valid syntax for an unsupported mode")
  parser.add_argument("--simple-shm", help="optional repo simple-shm example for sustained page flips")
  parser.add_argument("--vnc-viewer", help="check the live mirror using the repo's LibVNCClient viewer")
  parser.add_argument("--grim", help="capture the alternate mode using a trusted grim executable")
  parser.add_argument("--flip-trace", help="capture alternate-mode flip completions with the given tracer library")
  parser.add_argument("--accelerated-clients", action="store_true", help="allow Alacritty to use hardware EGL")
  parser.add_argument("--soak-seconds", type=int, default=0)
  parser.add_argument("--soak-interval", type=int, default=300)
  parser.add_argument("--logs", required=True, help="new log directory for a live run")
  args = parser.parse_args()
  if platform.system() not in ("FreeBSD", "Linux") or os.geteuid() == 0:
    parser.error("The physical smoke check requires an unprivileged user on FreeBSD or Linux")
  vts = (args.baseline_vt, args.vt, args.away_vt)
  if len(set(vts)) != 3 or any(not 1 <= vt <= 16 for vt in vts):
    parser.error("Use three distinct VT numbers between 1 and 16")
  modes = (args.initial_mode, args.alternate_mode, args.rejected_mode)
  if len(set(modes)) != 3 or any(not re.fullmatch(r"[1-9]\d*x[1-9]\d*@[1-9]\d*", mode) for mode in modes):
    parser.error("Use three distinct WIDTHxHEIGHT@HZ mode specifications")
  if args.keyboard_device == args.pointer_device:
    parser.error("Select separate keyboard and pointer devices")
  if args.soak_seconds < 0 or args.soak_interval < 1:
    parser.error("Use a nonnegative soak duration and a positive soak interval")
  if args.run and not args.standalone:
    parser.error("--run requires --standalone")
  if args.flip_trace and not args.simple_shm:
    parser.error("--flip-trace requires --simple-shm")
  for name in ("standalone", "simple_shm", "kms_probe", "evdev_input", "connector_loss", "flip_trace", "vnc_viewer", "grim",
               "logs", "baseline_socket"):
    path = getattr(args, name)
    if path:
      setattr(args, name, str(Path(path).resolve()))
  if any(re.search(r"\s|:", path) for path in (args.connector_loss, args.flip_trace) if path):
    parser.error("Preload library paths may not contain whitespace or a colon")

  baseline = preflight(args)
  print(json.dumps(baseline, indent=2), flush=True)
  if not args.run:
    print("Read-only physical preflight passed.")
    return

  logs = Path(args.logs)
  logs.mkdir(mode=0o700, parents=True, exist_ok=False)
  write_json(logs / "desktop-before.json", baseline)
  report = dict(standalone_sha256=hashlib.sha256(Path(args.standalone).read_bytes()).hexdigest(),
                system=platform.platform(), desktop_restored=False, output=[], clipboard=[], soak=[])
  for option in ("simple_shm", "flip_trace"):
    path = getattr(args, option)
    if path:
      report[option + "_sha256"] = hashlib.sha256(Path(path).read_bytes()).hexdigest()
  try:
    lock_path = Path(args.baseline_socket).parent / "lame-physical-vt.lock"
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
      fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
      exercise(args, logs, report, baseline, lock_fd)
    finally:
      os.close(lock_fd)
    report["status"] = "passed"
    print("PASS physical terminal and output validation", flush=True)
  except (Exception, KeyboardInterrupt) as error:
    report.update(status="failed", error=str(error))
    raise
  finally:
    write_json(logs / "checkpoints.json", report)


if __name__ == "__main__":
  main()
