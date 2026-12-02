"""Private headless Sway session and the input sent to its nested LAME window."""

import array
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import time


HOST_WIDTH, HOST_HEIGHT = 1600, 900
NESTED_WIDTH, NESTED_HEIGHT = 640, 480
LEFT, RIGHT = 272, 273
ESC, TAB, ENTER, M, ALT, DOWN = 1, 15, 28, 50, 56, 108
CLIENT_ERROR = r"wl_display[#@]\d+\.error\("


def require(condition, message):
  if not condition:
    raise RuntimeError(message)


def wait_for(predicate, description, timeout=6):
  end = time.monotonic() + timeout
  while time.monotonic() < end:
    if result := predicate():
      return result
    time.sleep(0.05)
  raise RuntimeError(f"Timed out waiting for {description}")


def ensure_running(process, log):
  if process.poll() is not None:
    raise RuntimeError(f"{log.stem} exited {process.returncode}. See {log}")


def read_trace(log, offset=0):
  with log.open("rb") as file:
    file.seek(offset)
    return file.read().decode("utf-8", errors="replace")


def stop(process):
  for stream in (process.stdin, process.stdout):
    if stream is not None:
      stream.close()
  if process.poll() is None:
    process.terminate()
    try:
      process.wait(timeout=3)
    except subprocess.TimeoutExpired:
      process.kill()
      process.wait(timeout=3)


class VirtualInput:
  def __init__(self, resources, env, runtime):
    self.env = env
    wayland = runtime / env["WAYLAND_DISPLAY"]
    ipc = Path(env["SWAYSOCK"])
    require(wayland.parent == runtime and wayland.is_socket() and
        ipc.parent == runtime and ipc.is_socket(),
        "Virtual input requires the private Wayland and Sway IPC sockets")
    self.connection = resources.enter_context(socket.socket(socket.AF_UNIX))
    self.connection.settimeout(3)
    self.connection.connect(str(wayland))
    self.handle = resources.enter_context(self.connection.makefile("rb"))

    self.request(1, 1, 2)  # wl_display.get_registry
    self.next_callback = 3
    globals_ = self.roundtrip()
    seat = b"wl_seat"
    keyboard_manager = b"zwp_virtual_keyboard_manager_v1"
    pointer_manager = b"zwlr_virtual_pointer_manager_v1"
    for interface in (seat, keyboard_manager, pointer_manager):
      require(interface in globals_, f"Private Sway does not advertise {interface.decode()}")
    self.bind(globals_[seat], seat, 4)
    self.bind(globals_[keyboard_manager], keyboard_manager, 5)
    self.request(5, 0, 4, 6)  # create_virtual_keyboard
    keymap = subprocess.check_output(["xkbcli", "compile-keymap", "--layout", "us"],
                     env=env, timeout=5) + b"\0"
    with tempfile.TemporaryFile(dir=runtime) as file:
      file.write(keymap)
      file.seek(0)
      message = struct.pack("=4I", 6, 16 << 16, 1, len(keymap))
      rights = (socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [file.fileno()]))
      require(self.connection.sendmsg([message], [rights]) == len(message),
          "Short Wayland keyboard keymap request")
    self.bind(globals_[pointer_manager], pointer_manager, 7)
    self.request(7, 0, 4, 8)  # create_virtual_pointer
    self.next_callback = 9
    self.roundtrip()

  def request(self, obj, opcode, *args):
    words = len(args) + 2
    self.connection.sendall(struct.pack(f"={words}I", obj, (words * 4 << 16) | opcode, *args))

  def bind(self, name, interface, object_id):
    interface += b"\0"
    padded = interface.ljust((len(interface) + 3) & ~3, b"\0")
    args = struct.pack("=II", name, len(interface)) + padded + struct.pack("=II", 1, object_id)
    self.connection.sendall(struct.pack("=II", 2, (len(args) + 8) << 16) + args)

  def roundtrip(self):
    callback = self.next_callback
    self.next_callback += 1
    self.request(1, 0, callback)  # wl_display.sync
    globals_ = {}
    while header := self.handle.read(8):
      obj, details = struct.unpack("=II", header)
      opcode = details & 0xFFFF
      body = self.handle.read((details >> 16) - 8)
      if obj == callback and opcode == 0:
        return globals_
      if obj == 1 and opcode == 0:
        raise RuntimeError(f"Private Sway virtual input failed: {body!r}")
      if obj == 2 and opcode == 0:
        name, length = struct.unpack_from("=II", body)
        globals_[body[8:8 + length - 1]] = name
    raise RuntimeError("Private Sway Wayland connection closed during virtual input")

  @staticmethod
  def event_time():
    return (time.monotonic_ns() // 1_000_000) & 0xFFFFFFFF

  def key(self, key, pressed):
    self.request(6, 1, self.event_time(), key, pressed)

  def modifiers(self, mask):
    self.request(6, 2, mask, 0, 0, 0)

  def tap(self, key):
    self.key(key, 1)
    self.key(key, 0)
    self.roundtrip()

  def chord(self, key, *modifiers):
    mask = 0
    for code, bit in modifiers:
      self.key(code, 1)
      mask |= bit
      self.modifiers(mask)
    self.tap(key)
    for code, bit in reversed(modifiers):
      self.key(code, 0)
      mask &= ~bit
      self.modifiers(mask)
    self.roundtrip()

  def point(self, x, y):
    window = self.nested_window()
    require(window is not None, "The nested LAME window is unavailable")
    rect = window["rect"]
    x = rect["x"] + x * rect["width"] // NESTED_WIDTH
    y = rect["y"] + y * rect["height"] // NESTED_HEIGHT
    self.request(8, 1, self.event_time(), x, y, HOST_WIDTH, HOST_HEIGHT)
    self.request(8, 4)  # zwlr_virtual_pointer_v1.frame
    self.roundtrip()

  def button(self, code, pressed):
    self.request(8, 2, self.event_time(), code, pressed)
    self.request(8, 4)
    self.roundtrip()

  def click(self):
    self.button(LEFT, 1)
    self.button(LEFT, 0)

  def ipc(self, *args):
    return json.loads(subprocess.check_output(["swaymsg", "-r", *args], env=self.env, timeout=3))

  def nested_window(self):
    def find(node):
      if node.get("app_id") == "org.lame.nested":
        return node
      for child in node["nodes"] + node["floating_nodes"]:
        if match := find(child):
          return match
      return None

    return find(self.ipc("-t", "get_tree"))

  def focus_nested(self):
    result = self.ipc('[app_id="org.lame.nested"] focus')
    require(result and all(item["success"] for item in result), f"Sway focus failed: {result}")


class Session:
  def __init__(self, resources, runtime, logs, nested):
    self.resources = resources
    self.runtime = runtime
    self.logs = logs
    env = dict(os.environ)
    for key in ("DISPLAY", "SWAYSOCK", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "WAYLAND_DEBUG"):
      env.pop(key, None)
    env.update(XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(runtime / "config"),
          XDG_CACHE_HOME=str(runtime / "cache"), XDG_DATA_HOME=str(runtime / "data"),
          WLR_BACKENDS="headless", WLR_LIBINPUT_NO_DEVICES="1", WLR_RENDERER="pixman",
          WLR_HEADLESS_OUTPUTS="1")
    config = runtime / "sway.conf"
    config.write_text(
      "xwayland disable\nfocus_follows_mouse no\n"
      f"output HEADLESS-1 resolution {HOST_WIDTH}x{HOST_HEIGHT} scale 1\n"
      'for_window [app_id="org.lame.nested"] border none\n', encoding="utf-8",
    )
    host = self.start(["sway", "--config", config], name="sway", env=env)

    def find_socket(pattern):
      ensure_running(host, logs / "sway.log")
      return next((path for path in runtime.glob(pattern) if path.is_socket()), None)

    env["SWAYSOCK"] = str(wait_for(lambda: find_socket("sway-ipc.*.sock"), "private Sway IPC"))
    env["WAYLAND_DISPLAY"] = wait_for(lambda: find_socket("wayland-*"), "private Sway display").name
    self.input = VirtualInput(resources, env, runtime)

    display = runtime / "wayland-lame"
    compositor = self.start([nested, display], name="nested", env=dict(env, WAYLAND_DEBUG="client"))

    def nested_ready():
      ensure_running(compositor, logs / "nested.log")
      return display.is_socket() and self.input.nested_window()

    wait_for(nested_ready, "private nested LAME window and socket")
    self.input.focus_nested()
    self.env = dict(env, WAYLAND_DISPLAY=display.name, WAYLAND_DEBUG="client",
            GDK_BACKEND="wayland", NO_AT_BRIDGE="1", GTK_USE_PORTAL="0",
            QT_QPA_PLATFORM="wayland", QT_WAYLAND_DISABLE_WINDOWDECORATION="1",
            LIBGL_ALWAYS_SOFTWARE="1")

  def start(self, command, *, name, env=None, stdin=subprocess.DEVNULL, capture=False):
    with (self.logs / f"{name}.log").open("wb") as log:
      process = subprocess.Popen(command, env=self.env if env is None else env, stdin=stdin,
                    stdout=subprocess.PIPE if capture else log, stderr=log,
                    start_new_session=True)
    self.resources.callback(stop, process)
    return process


@contextmanager
def private_session(logs, nested):
  with tempfile.TemporaryDirectory(prefix="lame-app-") as directory, ExitStack() as resources:
    yield Session(resources, Path(directory), logs, nested)
