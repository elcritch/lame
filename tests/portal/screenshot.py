#!/usr/bin/env python3
"""Exercise the installed XDG frontend and permission store on a private D-Bus session."""

import argparse
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
import resource
import shutil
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
def start(command, log):
  with log.open("wb") as output:
    process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=output, stderr=output)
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


def request_screenshot(bus, token, interactive):
  options = {"handle_token": GLib.Variant("s", token),
             "interactive": GLib.Variant("b", interactive)}
  handle, = call(bus, FRONTEND, DESKTOP, SCREENSHOT, "Screenshot",
                 GLib.Variant("(sa{sv})", ("", options)))
  return handle


def screenshot(bus, token, interactive=False):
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
    handle = request_screenshot(bus, token, interactive)
    assert handle == path, (handle, path)
    loop.run()
    assert len(results) == 1, f"No Screenshot response for {token}"
    return results[0]
  finally:
    GLib.source_remove(timer)
    bus.signal_unsubscribe(subscription)


def expect_png(uri, runtime):
  url = urlsplit(uri)
  assert (url.scheme, url.netloc, url.query, url.fragment) == ("file", "", "", ""), uri
  assert "%20" in uri and "%23" in uri, uri
  path = Path(unquote(url.path))
  assert path.parent.parent == runtime and path.suffix == ".png", path
  assert stat.S_IMODE(path.stat().st_mode) == 0o600
  assert stat.S_IMODE(path.parent.stat().st_mode) == 0o700
  png = GdkPixbuf.Pixbuf.new_from_file(str(path))
  assert (png.get_width(), png.get_height()) == (8, 4)
  pixels, stride = png.get_pixels(), png.get_rowstride()
  for y in range(4):
    for x in range(8):
      offset = y * stride + x * png.get_n_channels()
      expected = b"\x11\x22\x33" if (x + y) % 2 == 0 else b"\xa0\xb0\xc0"
      assert pixels[offset:offset + 3] == expected, (x, y, pixels[offset:offset + 3])
  return path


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


  with ExitStack() as processes:
    host = processes.enter_context(start([args.host, socket, args.grim], root / "host.log"))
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
    interactive = screenshot(bus, "needs_consent", interactive=True)
    assert interactive == (2, {}), interactive
    assert not list(runtime.glob("lame-screenshots-*/*.png"))

    hold = Path(f"{socket}.hold")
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

    paths = []
    for token in ("allow", "allow_again"):
      response, results = screenshot(bus, token)
      assert response == 0 and "uri" in results, (response, results)
      paths.append(expect_png(results["uri"], runtime))
    assert paths[0] != paths[1]
    set_permission("no")
    assert screenshot(bus, "revoked") == (2, {})
    assert len(list(runtime.glob("lame-screenshots-*/*.png"))) == 2

  assert not list(runtime.glob("lame-screenshots-*"))
  print("Verified authorized PNG pixels, repeat capture, permission denial and revocation, "
        "interactive denial, cancellation, and private Wayland and D-Bus access")


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  parser.add_argument("--host", required=True, type=lambda s: str(Path(s).resolve()))
  parser.add_argument("--grim", required=True, type=lambda s: str(Path(s).resolve()))
  parser.add_argument("--frontend", required=True, type=lambda s: str(Path(s).resolve()))
  parser.add_argument("--store", required=True, type=lambda s: str(Path(s).resolve()))
  args = parser.parse_args()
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
    env = dict(os.environ)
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
