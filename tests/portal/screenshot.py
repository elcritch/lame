#!/usr/bin/env python3
"""Exercise the installed XDG frontend and permission store on a private D-Bus session."""

import argparse
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
import resource
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote, urlsplit

import gi

gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf, Gio, GLib


FRONTEND = "org.freedesktop.portal.Desktop"
BACKEND = "org.freedesktop.impl.portal.desktop.lame"
SCREENSHOT = "org.freedesktop.portal.Screenshot"
IMPL = "org.freedesktop.impl.portal.Screenshot"
STORE = "org.freedesktop.impl.portal.PermissionStore"
ACCESS = "org.freedesktop.impl.portal.Access"
TEST_ACCESS = "org.freedesktop.impl.portal.desktop.test_access"
DESKTOP = "/org/freedesktop/portal/desktop"


def call(bus, name, path, interface, method, parameters=None):
  return bus.call_sync(name, path, interface, method, parameters, None,
                       Gio.DBusCallFlags.NO_AUTO_START, 3000, None).unpack()


def wait_for_name(bus, process, name):
  deadline = time.monotonic() + 8
  while time.monotonic() < deadline and process.poll() is None:
    while GLib.MainContext.default().iteration(False):
      pass
    owned, = call(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
                  "org.freedesktop.DBus", "NameHasOwner", GLib.Variant("(s)", (name,)))
    if owned:
      return
    time.sleep(0.03)
  raise RuntimeError(f"Timed out waiting for {name} (process status {process.poll()})")


@contextmanager
def start(command, log, env=None):
  with log.open("wb") as output:
    process = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL,
                               stdout=output, stderr=output)
  try:
    yield process
  finally:
    if process.poll() is None:
      process.terminate()
      try:
        process.wait(timeout=5)
      except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)


def request_screenshot(bus, token, interactive, target=None):
  options = {"handle_token": GLib.Variant("s", token),
             "interactive": GLib.Variant("b", interactive)}
  if target is not None:
    options["target"] = GLib.Variant("u", target)
  handle, = call(bus, FRONTEND, DESKTOP, SCREENSHOT, "Screenshot",
                 GLib.Variant("(sa{sv})", ("", options)))
  return handle


def screenshot(bus, token, interactive=False, target=None, select=None):
  owner = bus.get_unique_name()[1:].replace(".", "_")
  path = f"{DESKTOP}/request/{owner}/{token}"
  loop = GLib.MainLoop()
  results = []

  def on_response(_connection, _sender, _path, _interface, _member, parameters):
    results.append(parameters.unpack())
    loop.quit()

  def timeout():
    loop.quit()
    return GLib.SOURCE_CONTINUE

  subscription = bus.signal_subscribe(FRONTEND, "org.freedesktop.portal.Request", "Response",
                                        path, None, Gio.DBusSignalFlags.NONE, on_response)
  timer = GLib.timeout_add_seconds(8, timeout)
  try:
    handle = request_screenshot(bus, token, interactive, target)
    assert handle == path, (handle, path)
    if select is not None:
      select()
    if not results:
      loop.run()
    assert len(results) == 1, f"No Screenshot response for {token}"
    return results[0]
  finally:
    GLib.source_remove(timer)
    bus.signal_unsubscribe(subscription)


def expect_png(uri, runtime, mock_kms):
  url = urlsplit(uri)
  assert (url.scheme, url.netloc, url.query, url.fragment) == ("file", "", "", ""), uri
  assert "%20" in uri and "%23" in uri, uri
  path = Path(unquote(url.path))
  assert path.parent.parent == runtime and path.suffix == ".png", path
  assert stat.S_IMODE(path.stat().st_mode) == 0o600
  assert stat.S_IMODE(path.parent.stat().st_mode) == 0o700
  png = GdkPixbuf.Pixbuf.new_from_file(str(path))
  width, height = (640, 480) if mock_kms else (8, 4)
  assert (png.get_width(), png.get_height()) == (width, height)
  pixels, stride, channels = png.get_pixels(), png.get_rowstride(), png.get_n_channels()
  if mock_kms:
    black = (b"\0\0\0\xff" if channels == 4 else b"\0\0\0") * width
    for y in range(height):
      assert pixels[y * stride:y * stride + len(black)] == black
  else:
    for y in range(height):
      for x in range(width):
        offset = y * stride + x * channels
        expected = b"\x11\x22\x33" if (x + y) % 2 == 0 else b"\xa0\xb0\xc0"
        assert pixels[offset:offset + 3] == expected, (x, y, pixels[offset:offset + 3])
  return path


def wait_for(predicate, description):
  deadline = time.monotonic() + 3
  while time.monotonic() < deadline:
    while GLib.MainContext.default().iteration(False):
      pass
    if predicate():
      return
    time.sleep(0.01)
  raise AssertionError(f"Timed out waiting for {description}")


def test_selector(args, bus, socket, host_log, runtime, processes):
  version, = call(bus, FRONTEND, DESKTOP, "org.freedesktop.DBus.Properties", "Get",
                  GLib.Variant("(ss)", (SCREENSHOT, "version")))
  targets, = call(bus, FRONTEND, DESKTOP, "org.freedesktop.DBus.Properties", "Get",
                  GLib.Variant("(ss)", (SCREENSHOT, "AvailableTargets")))
  assert version >= 3 and targets == 7, (version, targets)

  root = runtime.parent
  checked_logs = []
  windows = []
  for tag in ("first", "second"):
    log = root / f"{tag}.log"
    window = processes.enter_context(start([args.interactive_window, tag], log,
                                           dict(os.environ, WAYLAND_DISPLAY=str(socket))))
    wait_for(lambda: "MAPPED" in log.read_text(), f"the {tag} window")
    checked_logs.append(log)
    windows.append(window)

  action_path = Path(f"{socket}.input")
  pending_path = Path(f"{action_path}.tmp")

  def control(action):
    pending_path.write_text(action)
    pending_path.replace(action_path)
    wait_for(lambda: not action_path.exists(), f"the {action} input")

  def count_prompts():
    return host_log.read_text().count("PROMPT ")

  def selection(*actions):
    prompt = count_prompts()
    images = set(runtime.glob("lame-screenshots-*/*.png"))

    def drive():
      nonlocal prompt
      for action in actions:
        wait_for(lambda: count_prompts() > prompt, f"the prompt for {action}")
        assert set(runtime.glob("lame-screenshots-*/*.png")) == images, "Image opened before consent"
        prompt = count_prompts()
        control(action)
    return drive

  def expect_selection(token, target, actions, size, pixel, interactive=True):
    response, results = screenshot(bus, token, interactive=interactive, target=target,
                                   select=selection(*actions))
    assert response == 0 and "uri" in results, (token, response, results)
    path = Path(unquote(urlsplit(results["uri"]).path))
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert stat.S_IMODE(path.parent.stat().st_mode) == 0o700
    png = GdkPixbuf.Pixbuf.new_from_file(str(path))
    assert (png.get_width(), png.get_height()) == size, (token, png.get_width(), png.get_height())
    channels, rowstride = png.get_n_channels(), png.get_rowstride()
    pixels = png.get_pixels()
    expected = (pixel + (b"\xff" if channels == 4 else b"")) * size[0]
    for y in range(size[1]):
      assert pixels[y * rowstride:y * rowstride + len(expected)] == expected, (token, y)

  # Selection and recording consent require separate, actually presented prompts.
  expect_selection("selected_area", 4, ("region", "confirm"), (41, 26), b"\x22\x55\xaa")
  expect_selection("selected_window", 2, ("window", "confirm"), (120, 90), b"\xc0\x40\x20",
                   interactive=False)
  expect_selection("choose_area", None, ("choose-region", "region", "confirm"),
                   (41, 26), b"\x22\x55\xaa")
  expect_selection("choose_window", None, ("choose-window", "window", "confirm"),
                   (120, 90), b"\xc0\x40\x20")
  expect_selection("exclude_prompt", 4, ("panel-region", "confirm"), (31, 86), b"\0\0\0")
  assert screenshot(bus, "ui_cancel", interactive=True, select=selection("cancel")) == (1, {})
  assert screenshot(bus, "ui_escape", interactive=True, target=4,
                    select=selection("region", "escape")) == (1, {})
  assert screenshot(bus, "ui_resize", interactive=True, target=4,
                    select=selection("region", "resize")) == (1, {})
  control("restore")

  def unmap():
    selection("window")()
    windows[0].terminate()
    windows[0].wait(timeout=3)

  assert screenshot(bus, "ui_window_unmapped", interactive=True, target=2,
                    select=unmap) == (1, {})
  prompt = count_prompts()
  handle = request_screenshot(bus, "ui_close", True, target=4)
  wait_for(lambda: count_prompts() > prompt, "a pending interactive request")
  dismissals = host_log.read_text().count("DISMISSED")
  call(bus, FRONTEND, handle, "org.freedesktop.portal.Request", "Close")
  wait_for(lambda: host_log.read_text().count("DISMISSED") > dismissals, "request close")

  hold = Path(f"{socket}.prompt")
  hold.touch()

  def premature_input():
    wait_for(lambda: "WAITING " in host_log.read_text(), "the unpresented selector")
    control("region")
    control("confirm")
    assert len(list(runtime.glob("lame-screenshots-*/*.png"))) == 5
    drive = selection("cancel")
    hold.unlink()
    drive()

  assert screenshot(bus, "ui_no_prompt", interactive=True, target=4,
                    select=premature_input) == (1, {})
  assert screenshot(bus, "ui_lock", interactive=True, target=4,
                    select=selection("region", "lock")) == (1, {})
  assert screenshot(bus, "ui_locked", interactive=True, target=4) == (2, {})
  assert len(list(runtime.glob("lame-screenshots-*/*.png"))) == 5
  for log in checked_logs:
    assert "LEAKED INPUT" not in log.read_text(), log.read_text()
  print("Verified region and window pixels, choice, consent, cancellation, and input isolation")


def run(args):
  runtime = Path(os.environ["XDG_RUNTIME_DIR"])
  root = runtime.parent
  socket = runtime / "wayland-lame"
  portal_data = Path(__file__).resolve().parents[2] / "examples" / "portal"
  share = Path(os.environ["XDG_DESKTOP_PORTAL_DIR"])
  share.mkdir(parents=True)
  shutil.copy(portal_data / "lame.portal", share / "lame.portal")
  config = (portal_data / "lame-portals.conf").read_text()
  (share / "portals.conf").write_text(f"{config}{ACCESS}=test-access\n")
  (share / "test-access.portal").write_text(
      f"[portal]\nDBusName={TEST_ACCESS}\nInterfaces={ACCESS};\n")
  bus = Gio.bus_get_sync(Gio.BusType.SESSION)
  denied_dialogs = []

  def deny_access(_bus, _sender, _path, _interface, _method, parameters, invocation):
    denied_dialogs.append(parameters.unpack()[1])
    invocation.return_value(GLib.Variant("(ua{sv})", (1, {})))

  access = Gio.DBusNodeInfo.new_for_xml(f"""
      <node><interface name="{ACCESS}"><method name="AccessDialog">
      <arg type="o" direction="in"/><arg type="s" direction="in"/>
      <arg type="s" direction="in"/><arg type="s" direction="in"/>
      <arg type="s" direction="in"/><arg type="s" direction="in"/>
      <arg type="a{{sv}}" direction="in"/><arg type="u" direction="out"/>
      <arg type="a{{sv}}" direction="out"/></method></interface></node>""")
  bus.register_object(DESKTOP, access.interfaces[0], deny_access, None, None)
  assert call(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
              "RequestName", GLib.Variant("(su)", (TEST_ACCESS, 4))) == (1,)


  hold = Path(f"{socket}.hold")
  control = root / "output-control"
  if args.mock_standalone:
    host_command = [args.mock_standalone, "--drm", "/dev/null", "--connector", "DP-3",
                    "--socket", socket, "--output-control", control,
                    "--screenshot-portal", args.grim]
    host_env = dict(os.environ, LAME_MOCK_HOLD_FLIP_PATH=str(hold))
  else:
    host_command = [args.host, socket, args.grim]
    if args.interactive_window:
      host_command.append("--interactive")
    host_env = None
  host_log = root / "host.log"
  with ExitStack() as processes:
    host = processes.enter_context(start(host_command, host_log, host_env))
    wait_for_name(bus, host, BACKEND)
    store = processes.enter_context(start([args.store], root / "store.log"))
    wait_for_name(bus, store, STORE)
    frontend = processes.enter_context(start([args.frontend, "--verbose"], root / "frontend.log"))
    wait_for_name(bus, frontend, FRONTEND)
    version, = call(bus, FRONTEND, DESKTOP, "org.freedesktop.DBus.Properties", "Get",
                    GLib.Variant("(ss)", (SCREENSHOT, "version")))
    assert version >= 2, version

    try:
      call(bus, BACKEND, DESKTOP, IMPL, "Screenshot", GLib.Variant("(ossa{sv})", (
          f"{DESKTOP}/request/direct/forged", "", "",
          {"permission_store_checked": GLib.Variant("b", True)})))
      raise AssertionError("An unrelated D-Bus peer bypassed the frontend")
    except GLib.Error as error:
      assert Gio.DBusError.get_remote_error(error) == "org.freedesktop.DBus.Error.AccessDenied", error

    public = subprocess.run([args.grim, "-t", "png", str(root / "public.png")],
                            capture_output=True, timeout=5,
                            env=dict(os.environ, WAYLAND_DISPLAY=str(socket)))
    assert public.returncode != 0 and not (root / "public.png").exists(), public.stderr

    def set_permission(permission):
      # The installed frontend represents unidentified host callers with an empty app ID.
      call(bus, STORE, "/org/freedesktop/impl/portal/PermissionStore", STORE, "SetPermission",
           GLib.Variant("(sbssas)", ("screenshot", True, "screenshot", "", [permission])))

    assert screenshot(bus, "unapproved") == (2, {})
    assert denied_dialogs == [""]
    set_permission("no")
    denied = screenshot(bus, "denied")
    assert denied == (2, {}), denied
    set_permission("yes")
    if args.interactive_window:
      test_selector(args, bus, socket, host_log, runtime, processes)
      processes.close()
      assert not list(runtime.glob("lame-screenshots-*"))
      return
    interactive = screenshot(bus, "needs_consent", interactive=True)
    assert interactive == (2, {}), interactive
    assert not list(runtime.glob("lame-screenshots-*/*.png"))

    hold.touch()
    handle = request_screenshot(bus, "cancel", interactive=False)
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline and not list(runtime.glob("lame-screenshots-*/*.png")):
      time.sleep(0.01)
    assert list(runtime.glob("lame-screenshots-*/*.png")), "Capture did not start"
    try:
      call(bus, BACKEND, handle, "org.freedesktop.impl.portal.Request", "Close")
      raise AssertionError("An unrelated peer accessed the backend request")
    except GLib.Error as error:
      assert Gio.DBusError.get_remote_error(error) == "org.freedesktop.DBus.Error.AccessDenied", error
    call(bus, FRONTEND, handle, "org.freedesktop.portal.Request", "Close")
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline and list(runtime.glob("lame-screenshots-*/*.png")):
      time.sleep(0.01)
    assert not list(runtime.glob("lame-screenshots-*/*.png")), "Cancelled image was retained"
    hold.unlink()

    def set_output(command, log_line):
      control.write_text(f"{command}\n")
      host.send_signal(signal.SIGHUP)
      deadline = time.monotonic() + 3
      while time.monotonic() < deadline and log_line not in host_log.read_text():
        time.sleep(0.01)
      assert log_line in host_log.read_text(), f"Output did not turn {command}"

    paths = []
    for token in ("allow", "allow_again"):
      if args.mock_standalone and token == "allow_again":
        set_output("off", "power off")
        assert screenshot(bus, "output_off") == (2, {})
        set_output("on", "power on")
      response, results = screenshot(bus, token)
      assert response == 0 and "uri" in results, (response, results)
      paths.append(expect_png(results["uri"], runtime, args.mock_standalone))
    assert paths[0] != paths[1]
    set_permission("no")
    assert screenshot(bus, "revoked") == (2, {})
    assert len(list(runtime.glob("lame-screenshots-*/*.png"))) == 2

  assert not list(runtime.glob("lame-screenshots-*"))
  print("Verified authorized PNG pixels, repeat capture, permission denial and revocation, "
        "interactive denial, cancellation, and private Wayland and D-Bus access")
  if args.mock_standalone:
    print("Verified denial while the mock KMS output is off and capture after power-on")


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  host = parser.add_mutually_exclusive_group(required=True)
  host.add_argument("--host", type=lambda s: str(Path(s).resolve()))
  host.add_argument("--mock-standalone", type=lambda s: str(Path(s).resolve()))
  parser.add_argument("--grim", required=True, type=lambda s: str(Path(s).resolve()))
  parser.add_argument("--frontend", required=True, type=lambda s: str(Path(s).resolve()))
  parser.add_argument("--store", required=True, type=lambda s: str(Path(s).resolve()))
  parser.add_argument("--interactive-window", type=lambda s: str(Path(s).resolve()),
                      help="exercise selection with this deterministic test app and --host")
  args = parser.parse_args()
  if args.interactive_window and not args.host:
    parser.error("--interactive-window requires --host")
  state = os.environ.get("LAME_SCREENSHOT_TEST_STATE")
  if state is not None:
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    address = os.environ.get("DBUS_SESSION_BUS_ADDRESS", "")
    assert address.split(",")[0] == f"unix:path={Path(state) / 'bus'}", "No test session bus"
    run(args)
    return

  with tempfile.TemporaryDirectory(prefix="lame-portal-") as directory:
    root = Path(directory)
    runtime = root / "runtime #1"
    runtime.mkdir(mode=0o700)
    config = root / "dbus.conf"
    config.write_text(f"""<busconfig>
  <type>session</type><listen>unix:path={root / 'bus'}</listen><auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/>
  </policy>
</busconfig>""")
    env = {key: value for key, value in os.environ.items() if not key.startswith("LAME_MOCK_")}
    for key in ("DBUS_SESSION_BUS_ADDRESS", "DBUS_SYSTEM_BUS_ADDRESS", "WAYLAND_DISPLAY",
                "WAYLAND_SOCKET", "DISPLAY", "XDG_CURRENT_DESKTOP"):
      env.pop(key, None)
    env.update(LAME_SCREENSHOT_TEST_STATE=directory, XDG_RUNTIME_DIR=str(runtime),
               XDG_CONFIG_HOME=str(root / "config"), XDG_CONFIG_DIRS=str(root / "etc"),
               XDG_DATA_HOME=str(root / "data"), XDG_DESKTOP_PORTAL_DIR=str(root / "portals"),
               DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root / 'no-system-bus'}",
               GSETTINGS_BACKEND="memory")
    result = subprocess.run(["dbus-run-session", f"--config-file={config}", "--",
                             sys.executable, __file__, *sys.argv[1:]],
                            env=env, timeout=45)
    if result.returncode:
      for log in sorted(root.glob("*.log")):
        print(f"\n{log.name}\n{log.read_text()}", file=sys.stderr)
      raise SystemExit(result.returncode)


if __name__ == "__main__":
  main()
