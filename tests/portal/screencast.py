#!/usr/bin/env python3
"""Verify ScreenCast consent and live pixels with private D-Bus and PipeWire sessions."""

import argparse
from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from screenshot import (
    BACKEND, DESKTOP, FRONTEND, SCREENSHOT, STORE, Gio, GLib,
    SolidDesktop, WaylandPeer, call, install_access_fixture, screenshot, set_permission,
    start, wait_for, wait_for_name,
)


CAST = "org.freedesktop.portal.ScreenCast"
IMPL = "org.freedesktop.impl.portal.ScreenCast"
REQUEST = "org.freedesktop.portal.Request"
SESSION = "org.freedesktop.portal.Session"
SIZE = (420, 280)
BEFORE = 0x2255AA
AFTER = 0xB34C28


def sender_path(bus):
  return bus.get_unique_name()[1:].replace(".", "_")


@contextmanager
def signals(bus, interface, signal, path):
  received = []

  def collect(_bus, _sender, _path, _interface, _member, parameters):
    received.append(parameters.unpack())

  subscription = bus.signal_subscribe(
      FRONTEND, interface, signal, path, None, Gio.DBusSignalFlags.NONE, collect)
  try:
    yield received
  finally:
    bus.signal_unsubscribe(subscription)


@contextmanager
def request(bus, method, token, signature="", values=(), **options):
  path = f"{DESKTOP}/request/{sender_path(bus)}/{token}"
  options["handle_token"] = GLib.Variant("s", token)
  with signals(bus, REQUEST, "Response", path) as responses:
    handle, = call(bus, FRONTEND, DESKTOP, CAST, method,
                   GLib.Variant(f"({signature}a{{sv}})", (*values, options)))
    assert handle == path, (handle, path)
    yield handle, responses


def finish(responses, description):
  wait_for(lambda: len(responses) == 1, description)
  return responses[0]


def create_session(bus, token):
  with request(bus, "CreateSession", f"{token}_create",
               session_handle_token=GLib.Variant("s", token)) as (_, responses):
    code, results = finish(responses, f"{token} session creation")
    assert code == 0, (code, results)
    session = results["session_handle"]
    assert session == f"{DESKTOP}/session/{sender_path(bus)}/{token}", session
  return session


def select_monitor(bus, token, session):
  with request(bus, "SelectSources", f"{token}_select", "o", (session,),
               types=GLib.Variant("u", 1), cursor_mode=GLib.Variant("u", 1),
               multiple=GLib.Variant("b", False)) as (_, responses):
    code, results = finish(responses, f"{token} monitor selection")
    assert code == 0, (code, results)


def open_remote(bus, session):
  reply, fds = bus.call_with_unix_fd_list_sync(
      FRONTEND, DESKTOP, CAST, "OpenPipeWireRemote", GLib.Variant("(oa{sv})", (session, {})),
      GLib.VariantType.new("(h)"), Gio.DBusCallFlags.NO_AUTO_START, 3000, None, None)
  handle, = reply.unpack()
  assert fds.get_length() == 1
  return fds.get(handle)


def assert_remote_unavailable(bus, session):
  try:
    fd = open_remote(bus, session)
  except GLib.Error as error:
    assert Gio.DBusError.get_remote_error(error), error
  else:
    os.close(fd)
    raise AssertionError(f"Opened a PipeWire remote for an unauthorized session: {session}")


def pipewire_objects():
  return json.loads(subprocess.check_output(["pw-dump"], timeout=3))


def capture_nodes():
  return {
      obj["id"] for obj in pipewire_objects()
      if obj["type"] == "PipeWire:Interface:Node"
      and obj.get("info", {}).get("props", {}).get("node.name") == "lame-screencast"
  }


def test_cast(args, bus, display, host_log, root, processes):
  def property_value(interface, key):
    value, = call(bus, FRONTEND, DESKTOP, "org.freedesktop.DBus.Properties", "Get",
                  GLib.Variant("(ss)", (interface, key)))
    return value

  assert property_value(CAST, "version") >= 4
  assert property_value(CAST, "AvailableSourceTypes") == 1
  assert property_value(CAST, "AvailableCursorModes") == 1
  assert property_value(SCREENSHOT, "version") >= 2
  assert not capture_nodes()

  try:
    call(bus, BACKEND, DESKTOP, IMPL, "CreateSession", GLib.Variant("(oosa{sv})", (
        f"{DESKTOP}/request/forged/create", f"{DESKTOP}/session/forged/cast", "", {})))
  except GLib.Error as error:
    assert Gio.DBusError.get_remote_error(error) == "org.freedesktop.DBus.Error.AccessDenied", error
  else:
    raise AssertionError("An unrelated D-Bus peer accessed the ScreenCast backend")

  wayland = processes.enter_context(socket.socket(socket.AF_UNIX))
  wayland.connect(str(display))
  peer = WaylandPeer(wayland)
  assert "ext_output_image_capture_source_manager_v1" not in peer.globals
  assert "ext_image_copy_capture_manager_v1" not in peer.globals
  desktop = SolidDesktop(peer)
  desktop.resize(SIZE)
  desktop.paint(BEFORE)
  action_path = Path(f"{display}.input")
  pending_path = Path(f"{action_path}.tmp")

  def control(action):
    pending_path.write_text(action)
    pending_path.replace(action_path)
    wait_for(lambda: not action_path.exists(), f"the compositor's {action} input")

  def count(marker):
    return host_log.read_text().count(marker)

  def selected(token):
    session = create_session(bus, token)
    assert_remote_unavailable(bus, session)
    select_monitor(bus, token, session)
    assert_remote_unavailable(bus, session)
    assert not capture_nodes()
    return session

  # Unsupported inputs must not create a source, even if the request reaches the backend.
  for option, value in (("types", 2), ("cursor_mode", 2)):
    session = create_session(bus, f"invalid_{option}")
    try:
      with request(bus, "SelectSources", f"deny_{option}", "o", (session,),
                   **{option: GLib.Variant("u", value)}) as (_, responses):
        assert finish(responses, f"{option} denial") == (2, {})
    except GLib.Error as error:
      assert Gio.DBusError.get_remote_error(error), error
      # Some frontends reject cursor mode validation before forwarding SelectSources.
      call(bus, FRONTEND, session, SESSION, "Close")
    assert_remote_unavailable(bus, session)
    assert not capture_nodes()

  def start_request(token, session):
    return request(bus, "Start", token, "os", (session, ""))

  def wait_for_prompt(previous):
    wait_for(lambda: count("PROMPT ") > previous, "a presented ScreenCast consent panel")
    assert not capture_nodes(), "PipeWire registered a video source before consent"

  # A key held from before presentation must not authorize the stream.
  session = selected("cancelled")
  hold = Path(f"{display}.prompt")
  hold.touch()
  previous_prompt = count("PROMPT ")
  with start_request("ui_deny", session) as (_, responses):
    wait_for(lambda: count("WAITING ") > 0, "an unpresented consent panel")
    control("enter")
    assert not responses and not capture_nodes()
    assert_remote_unavailable(bus, session)
    hold.unlink()
    wait_for_prompt(previous_prompt)
    control("release-enter")
    assert not responses and not capture_nodes()
    control("cancel")
    assert finish(responses, "user cancellation") == (1, {})
  assert_remote_unavailable(bus, session)
  assert not capture_nodes()

  session = selected("request_closed")
  previous_prompt = count("PROMPT ")
  with start_request("close_request", session) as (handle, responses):
    wait_for_prompt(previous_prompt)
    previous_dismissal = count("DISMISSED")
    call(bus, FRONTEND, handle, REQUEST, "Close")
    wait_for(lambda: count("DISMISSED") > previous_dismissal, "pending request dismissal")
    assert not any(code == 0 for code, _ in responses)
  assert_remote_unavailable(bus, session)
  assert not capture_nodes()

  def test_session(token, revoke=None, with_screenshot=False, logical_size=SIZE):
    desktop.paint(BEFORE)
    session = selected(token)
    previous_prompt = count("PROMPT ")
    with start_request(f"{token}_start", session) as (_, responses):
      wait_for_prompt(previous_prompt)
      control("cast-enter")
      code, results = finish(responses, "approved ScreenCast Start")
    assert code == 0, (code, results)
    (node, properties), = results["streams"]
    nodes = capture_nodes()
    assert node > 0 and nodes == {node}, (node, nodes)
    assert properties["size"] == logical_size and properties["source_type"] == 1, properties
    assert "restore_token" not in results, results
    client_log = root / f"{token}.log"
    with ExitStack() as capture:
      fd = open_remote(bus, session)
      try:
        client = capture.enter_context(start(
            [args.client, str(fd), str(node), *map(str, SIZE), f"{BEFORE:06x}", f"{AFTER:06x}"],
            client_log, pass_fds=(fd,)))
      finally:
        os.close(fd)

      def wait_for_frame(rgb):
        def received():
          log = client_log.read_text()
          assert client.poll() is None, log
          return f"FRAME {rgb:06x}" in log
        wait_for(received, f"a complete {rgb:06x} frame over the portal's PipeWire FD")

      wait_for_frame(BEFORE)
      if with_screenshot:
        # A previous cast remains authorized, but holds its last frame while a
        # different portal is asking for consent. Change the desktop underneath.
        previous_prompt = count("PROMPT ")

        def dismiss_screenshot():
          wait_for(lambda: count("PROMPT ") > previous_prompt, "a presented Screenshot consent panel")
          desktop.paint(AFTER)
          # Give an incorrectly ungated live source time to publish the change.
          time.sleep(0.2)
          log = client_log.read_text()
          assert client.poll() is None and f"FRAME {AFTER:06x}" not in log, log
          control("cancel")

        assert screenshot(bus, "screenshot_during_cast", interactive=True,
                          select=dismiss_screenshot) == (1, {})
      else:
        desktop.paint(AFTER)
      wait_for_frame(AFTER)

      with signals(bus, SESSION, "Closed", session) as closed:
        if revoke is None:
          call(bus, FRONTEND, session, SESSION, "Close")
        else:
          control(revoke)
          assert finish(closed, f"the {revoke} Session.Closed signal") == ({},)
        wait_for(lambda: not capture_nodes(), "PipeWire source destruction")
      assert_remote_unavailable(bus, session)

  test_session("live_share", with_screenshot=True)
  scaled_size = tuple(dimension // 2 for dimension in SIZE)
  control("scale-up")
  desktop.resize(scaled_size)
  test_session("output_lost", "output-off", logical_size=scaled_size)
  control("output-on")
  control("scale-reset")
  desktop.resize(SIZE)
  test_session("desktop_locked", "lock")
  print("Verified ScreenCast consent, cancellation, live pixels, scaled output metadata, "
        "privacy during Screenshot consent, and teardown on session close, output loss, "
        "and desktop lock")


def run(args, root):
  runtime = Path(os.environ["XDG_RUNTIME_DIR"])
  display = runtime / "wayland-lame"
  portal = Path(__file__).resolve().parents[2] / "examples" / "portal"
  share = Path(os.environ["XDG_DESKTOP_PORTAL_DIR"])
  share.mkdir()
  for descriptor in ("lame.portal", "lame-screencast.portal"):
    shutil.copy(portal / descriptor, share / descriptor)
  config = Path(os.environ["XDG_CONFIG_HOME"]) / "pipewire" / "pipewire.conf.d"
  config.mkdir(parents=True)
  # Some PipeWire packages start WirePlumber themselves unless disabled.
  (config / "90-lame-test.conf").write_text("context.properties = { exec.session-manager = false }\n")
  bus = Gio.bus_get_sync(Gio.BusType.SESSION)
  install_access_fixture(bus, share, portal)
  host_log = root / "host.log"

  with ExitStack() as processes:
    pipewire = processes.enter_context(start(["pipewire"], root / "pipewire.log"))
    wait_for(lambda: (runtime / "pipewire-0").is_socket(), "the private PipeWire server")
    assert pipewire.poll() is None
    manager = processes.enter_context(start(["wireplumber"], root / "wireplumber.log"))
    wait_for(lambda: any(
        obj["type"] == "PipeWire:Interface:Client" and "WirePlumber" in
        obj.get("info", {}).get("props", {}).get("application.name", "")
        for obj in pipewire_objects()), "the private session manager")
    assert manager.poll() is None
    host = processes.enter_context(start(
        [args.host, display, "--native", "--screencast", args.panel_helper], host_log))
    wait_for(lambda: "READY" in host_log.read_text(), "the virtual portal host")
    wait_for_name(bus, host, BACKEND)
    store = processes.enter_context(start([args.store], root / "permission-store.log"))
    wait_for_name(bus, store, STORE)
    set_permission(bus, "yes")
    frontend = processes.enter_context(start([args.frontend, "--verbose"], root / "frontend.log"))
    wait_for_name(bus, frontend, FRONTEND)
    test_cast(args, bus, display, host_log, root, processes)


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  for name in ("host", "frontend", "store", "panel-helper", "client"):
    parser.add_argument(f"--{name}", required=True, type=lambda s: str(Path(s).resolve()))
  args = parser.parse_args()
  state = os.environ.get("LAME_SCREENCAST_TEST_STATE")
  if state:
    root = Path(state)
    address = os.environ.get("DBUS_SESSION_BUS_ADDRESS", "")
    assert address.split(",")[0] == f"unix:path={root / 'bus'}", "No private test D-Bus"
    run(args, root)
    return

  with tempfile.TemporaryDirectory(prefix="lame-cast-") as directory:
    root = Path(directory)
    runtime = root / "runtime"
    runtime.mkdir(mode=0o700)
    config = root / "dbus.conf"
    config.write_text(f"""<busconfig>
  <type>session</type><listen>unix:path={root / 'bus'}</listen><auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/>
  </policy>
</busconfig>""")
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("PIPEWIRE_", "WIREPLUMBER_", "WP_"))}
    for key in ("DBUS_SESSION_BUS_ADDRESS", "DBUS_SYSTEM_BUS_ADDRESS", "WAYLAND_DISPLAY",
                "WAYLAND_SOCKET", "DISPLAY", "XDG_CURRENT_DESKTOP"):
      env.pop(key, None)
    env.update(LAME_SCREENCAST_TEST_STATE=directory, XDG_RUNTIME_DIR=str(runtime),
               PIPEWIRE_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(root / "config"),
               XDG_CONFIG_DIRS=str(root / "etc"), XDG_DATA_HOME=str(root / "data"),
               XDG_DESKTOP_PORTAL_DIR=str(root / "portals"),
               DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root / 'no-system-bus'}",
               GSETTINGS_BACKEND="memory")
    try:
      subprocess.run(["dbus-run-session", f"--config-file={config}", "--",
                      sys.executable, "-B", __file__, *sys.argv[1:]], env=env,
                     check=True, timeout=60)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
      for log in sorted(root.glob("*.log")):
        print(f"\n{log.name}\n{log.read_text()}", file=sys.stderr)
      raise SystemExit(f"ScreenCast integration failed: {error}")


if __name__ == "__main__":
  main()
