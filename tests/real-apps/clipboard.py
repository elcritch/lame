"""PTY and Wayland checks for Foot and Alacritty on a private LAME display."""
import base64
import json
import os
from pathlib import Path
import re
import select
import sys
import tty

from session import ensure_running, read_trace, wait_for


def atomic_write(path, data):
  temporary = path.with_suffix(".tmp")
  temporary.write_text(data)
  temporary.replace(path)


SCRIPT = Path(__file__).resolve()


def pty_child(directory):
  if not os.isatty(0) or not os.isatty(1):
    raise RuntimeError("The test process must use a terminal PTY")
  tty.setraw(0)
  state = {"pid": os.getpid(), "tty": os.ttyname(0), "actions": []}
  command = directory / "command"
  previous = None
  with (directory / "input").open("wb", buffering=0) as capture:
    atomic_write(directory / "state.json", json.dumps(state))
    while True:
      if select.select([0], [], [], 0.02)[0]:
        incoming = os.read(0, 4096)
        if not incoming:
          return
        capture.write(incoming)
        output = b"\x1b[2K\r  PTY bytes received: " + incoming.hex(" ").encode()
        os.write(1, output)
      if not command.exists():
        continue
      request = json.loads(command.read_text())
      if request == previous:
        continue
      if request["operation"] == "stop":
        return
      if request["operation"] == "copy":
        content = base64.b64encode(request["payload"].encode())
        os.write(1, b"\x1b]52;c;" + content + b"\x07")
      else:
        label = request["label"]
        title = "LAME " + directory.name + " " + label
        background = ""
        if "marker" in request:
          r, g, b = request["marker"]
          background = f"\x1b[48;2;{r};{g};{b}m"
        console = f"\x1b]2;{title}\x07{background}\x1b[2J\x1b[H\n  {title}\r\n\r\n"
        os.write(1, console.encode())
      state["actions"].append(request)
      atomic_write(directory / "state.json", json.dumps(state))
      previous = request


class Terminal:
  def __init__(self, name, runtime, logs, start):
    self.name = name
    self.runtime = runtime / name
    self.runtime.mkdir()
    self.log = logs / f"{name}.log"
    self.state = self.runtime / "state.json"
    self.input = self.runtime / "input"
    self.app_id = f"org.lame.clipboard.{name}"
    self.identity = None
    self.toplevel = None
    self.surface = None
    self.xdg_surface = None
    child = [sys.executable, "-B", SCRIPT, "--pty-child", self.runtime]
    if name == "foot":
      config = self.runtime / "foot.ini"
      config.write_text(
        "[main]\nfont=monospace:size=13\nworkers=2\n"
        "initial-window-size-pixels=780x225\n"
        "[security]\nosc52=copy-enabled\n"
      )
      command = ["foot", "--config", config, "--app-id", self.app_id, *child]
    else:
      config = self.runtime / "alacritty.toml"
      config.write_text(
        "[general]\nipc_socket = false\nlive_config_reload = false\n"
        "[terminal]\nosc52 = \"OnlyCopy\"\n"
        "[window]\ndimensions = { columns = 31, lines = 26 }\ndynamic_title = true\n"
        "[font]\nsize = 13.0\n"
        "[colors.primary]\nbackground = '#142235'\nforeground = '#ffffff'\n"
      )
      command = ["alacritty", "--config-file", config, "--class", self.app_id, "-e", *child]
    self.process = start(command, name=name)

  def running(self):
    ensure_running(self.process, self.log)

  def current_state(self):
    self.running()
    if self.state.exists():
      record = json.loads(self.state.read_text())
      identity = (record["pid"], record["tty"])
      if self.identity is None:
        self.identity = identity
      if identity != self.identity or not identity[1].startswith("/dev/pts/"):
        raise RuntimeError(f"{self.name} PTY was replaced: {record}")
      os.kill(identity[0], 0)
      return record
    return None

  def request(self, operation, label, payload=None, marker=None):
    request = {"operation": operation, "label": label}
    if marker is not None:
      request["marker"] = list(marker)
    if payload is not None:
      request["payload"] = payload
    atomic_write(self.runtime / "command", json.dumps(request))
    return request

  def offset(self):
    self.running()
    return self.log.stat().st_size

  def trace(self, offset):
    self.running()
    return read_trace(self.log, offset)

  def checkpoint(self, label, require_frame=True, marker=None):
    offset = self.offset()
    request = self.request("checkpoint", label, marker=marker)
    state = wait_for(self.current_state, f"{self.name} creating its PTY")
    if not state["actions"] or state["actions"][-1] != request:
      def acknowledged():
        state = self.current_state()
        return state if state["actions"] and state["actions"][-1] == request else None

      state = wait_for(acknowledged, f"{self.name} PTY checkpoint {label}")

    def processed():
      trace = self.trace(offset)
      title = re.search(
        rf'xdg_toplevel[#@](\d+)\.set_title\("LAME {self.name} {re.escape(label)}"\)',
        trace,
      )
      if title is None:
        return None
      if self.surface is None:
        setup = self.trace(0)
        role = re.search(
          rf"xdg_surface[#@](\d+)\.get_toplevel\(new id xdg_toplevel[#@]{title[1]}\)",
          setup,
        )
        if role is None:
          return None
        shell = re.search(
          rf"get_xdg_surface\(new id xdg_surface[#@]{role[1]}, wl_surface[#@](\d+)\)",
          setup,
        )
        if shell is None:
          return None
        surface = shell[1]
        self.xdg_surface = role[1]
      else:
        surface = self.surface
      commit = re.search(rf"->\s+wl_surface[#@]{surface}\.commit\(\)", trace[title.end():])
      if require_frame and commit is None:
        return None
      return title[1], surface

    toplevel, surface = wait_for(processed, f"{self.name} Wayland title and frame at {label}")
    if self.toplevel is None:
      self.toplevel = toplevel
    if require_frame and self.surface is None:
      self.surface = surface
    if (self.toplevel != toplevel or (require_frame and self.surface != surface)):
      raise RuntimeError(f"{self.name} window was replaced at {label}: {toplevel}, {surface}")
    print(f"{self.name} pid {self.process.pid}, PTY {state['pid']} {state['tty']}: {label}",
        flush=True)
    return state

  def focused(self):
    events = re.findall(r"wl_keyboard[#@]\d+\.(enter|leave)\(", self.trace(0))
    return bool(events and events[-1] == "enter")

  def pointer_over_body(self):
    trace = self.trace(0)
    coords = None
    for match in re.finditer(r"wl_pointer[#@]\d+\.(enter|leave|motion)\(([^()]*)\)", trace):
      kind, arguments = match[1], match[2].split(", ")
      if kind == "leave":
        coords = None
      elif kind == "enter":
        coords = tuple(map(float, arguments[2:4])) if arguments[1] in {
          f"wl_surface#{self.surface}", f"wl_surface@{self.surface}"
        } else None
      elif coords is not None:
        coords = tuple(map(float, arguments[1:3]))
    if coords is None:
      return False
    geometries = re.findall(
      rf"xdg_surface[#@]{self.xdg_surface}\.set_window_geometry\((\d+), (\d+), (\d+), (\d+)\)",
      trace,
    )
    if not geometries:
      return 5 <= coords[0] and 5 <= coords[1]
    x, y, width, height = map(int, geometries[-1])
    return (x + 5 <= coords[0] <= x + width - 5 and
        y + 5 <= coords[1] <= y + height - 5)

  def shutdown(self):
    self.request("stop", "done")
    if self.process.wait(timeout=5) != 0:
      raise RuntimeError(f"{self.name} exited {self.process.returncode}. See {self.log}")
    if re.search(r"wl_display[#@]\d+\.error\(", self.log.read_text()):
      raise RuntimeError(f"{self.name} recorded a Wayland protocol error. See {self.log}")


def start_terminals(runtime, logs, start):
  foot = Terminal("foot", runtime, logs, start)
  foot.checkpoint("startup")
  alacritty = Terminal("alacritty", runtime, logs, start)
  alacritty.checkpoint("startup")
  return foot, alacritty


def copy(controls, source, label, payload):
  controls.focus(source)
  offset = source.offset()
  controls.fresh_serial()
  key_match = r"wl_keyboard[#@]\d+\.key\((\d+),\s*\d+,\s*42,\s*([01])\)"
  modifier_match = r"wl_keyboard[#@]\d+\.modifiers\((\d+),"
  wait_for(lambda: len(set(re.findall(key_match, source.trace(offset)))) == 2,
       f"{source.name} receiving the controlled Shift key pair", 3)
  source.request("copy", label, payload)
  selection_match = r"wl_data_device[#@]\d+\.set_selection\(wl_data_source[#@]\d+,\s*(\d+)\)"
  selection = wait_for(lambda: re.search(selection_match, source.trace(offset)),
             f"{source.name} sending a Wayland clipboard selection", 4)
  trace = source.trace(offset)
  serial = int(selection[1])
  keys = list(dict.fromkeys((int(serial), int(pressed)) for serial, pressed in re.findall(key_match, trace)))
  modifiers = list(dict.fromkeys(map(int, re.findall(modifier_match, trace))))
  if serial not in [key_serial for key_serial, _ in keys] + modifiers:
    raise RuntimeError(f"{source.name} did not use a controlled keyboard serial: {serial}")
  return serial, keys, modifiers, source.offset()


def paste(controls, source, destination, input_offset, send_offset, payload):
  controls.focus(destination)
  offset = destination.offset()
  controls.paste()
  expected = payload.encode()

  def received():
    destination.running()
    with destination.input.open("rb") as capture:
      capture.seek(input_offset)
      incoming = capture.read()
      return incoming if len(incoming) >= len(expected) else None

  incoming = wait_for(received, f"{destination.name} PTY receiving the clipboard", 4)
  if incoming != expected:
    raise RuntimeError(f"{destination.name} PTY got {incoming!r}, expected {expected!r}")
  receive = re.search(r"wl_data_offer[#@]\d+\.receive\(", destination.trace(offset))
  send = re.search(r"wl_data_source[#@]\d+\.send\(", source.trace(send_offset))
  if not receive or not send:
    raise RuntimeError("Clipboard bytes arrived without the expected Wayland transfer")
  print(f"{source.name} -> {destination.name}: verified {len(expected)} exact PTY bytes", flush=True)


def transfer(controls, source, destination, label, records, disruption=None):
  payload = f"LAME {label} {source.name} clipboard: café"
  destination_input_offset = destination.input.stat().st_size
  serial, keys, modifiers, send_offset = copy(controls, source, label, payload)
  if disruption is not None:
    disruption()
  paste(controls, source, destination, destination_input_offset, send_offset, payload)
  records.append({
    "label": label,
    "source": source.name,
    "receiver": destination.name,
    "selection_serial": serial,
    "shift_key_events": keys,
    "shift_modifier_serials": modifiers,
    "payload": payload,
  })


class NestedInput:
  def __init__(self, device):
    self.device = device

  def fresh_serial(self):
    self.device.key(42, 1)
    self.device.modifiers(1)
    self.device.key(42, 0)
    self.device.modifiers(0)
    self.device.roundtrip()

  def paste(self):
    self.device.chord(47, (29, 4), (42, 1))

  def focus(self, terminal):
    if terminal.focused():
      return
    self.device.point(*((24, 80) if terminal.name == "foot" else (110, 340)))
    wait_for(terminal.pointer_over_body, f"{terminal.name} pointer enter")
    self.device.click()
    wait_for(terminal.focused, f"{terminal.name} keyboard focus")


def check(session, records):
  foot, alacritty = start_terminals(session.runtime, session.logs, session.start)
  controls = NestedInput(session.input)
  transfer(controls, foot, alacritty, "nested-forward", records)
  transfer(controls, alacritty, foot, "nested-return", records)
  for terminal in (foot, alacritty):
    atomic_write(session.logs / f"{terminal.name}-pty.json", terminal.state.read_text())
    terminal.shutdown()


if __name__ == "__main__":
  if len(sys.argv) != 3 or sys.argv[1] != "--pty-child":
    sys.exit("Run smoke.py --check clipboard to start this fixture")
  pty_child(Path(sys.argv[2]))
