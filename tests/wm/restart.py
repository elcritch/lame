"""Exercise live tiling and tiler replacement with real Foot windows and PTYs."""

import json
import os
import select
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path
from termios import TIOCGWINSZ
from fcntl import ioctl


@contextmanager
def process(args, **kwargs):
    with subprocess.Popen(args, **kwargs) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=3)


def wait_for(predicate, description):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if result := predicate():
            return result
        time.sleep(0.05)
    raise RuntimeError(f"Timed out waiting for {description}")


def child(report):
    tty = os.ttyname(0)
    staging = report.with_suffix(".tmp")
    while True:
        size = struct.unpack("HHHH", ioctl(0, TIOCGWINSZ, bytes(8)))
        staging.write_text(json.dumps((os.getpid(), tty, size, time.monotonic())))
        staging.replace(report)
        time.sleep(0.05)


def decode_cbor(data):
    """The definite-length CBOR types used in one v1 reply."""
    offset = 0

    def read():
        nonlocal offset
        major, value = divmod(data[offset], 32)
        offset += 1
        if value >= 24:
            width = (1, 2, 4, 8)[value - 24]
            value = int.from_bytes(data[offset:offset + width], "big")
            offset += width
        if major == 0:
            return value
        if major == 1:
            return -1 - value
        if major == 3:
            text = data[offset:offset + value].decode()
            offset += value
            return text
        if major == 4:
            return [read() for _ in range(value)]
        if major == 5:
            return {read(): read() for _ in range(value)}
        if major == 7 and value in (20, 21):
            return value == 21
        raise ValueError(f"Unexpected CBOR type {major}")

    result = read()
    assert offset == len(data)
    return result


def uint(value):
    if value < 24:
        return bytes([value])
    for code, width in enumerate((1, 2, 4, 8), 24):
        if value < 1 << (width * 8):
            return bytes([code]) + value.to_bytes(width, "big")
    raise ValueError(f"Integer too large for CBOR: {value}")


def read_frame(handle):
    header = handle.read(4)
    length, = struct.unpack("!I", header)
    assert 0 < length <= 4 * 1024 * 1024
    payload = handle.read(length)
    assert len(payload) == length
    return header, payload


def manager_state(reply):
    version, opcode, revision, locked, work_area, windows = reply
    assert (version, opcode, locked, work_area) == (1, 0, False, [0, 0, 640, 480])
    return revision, {window["appId"]: window for window in windows}


@contextmanager
def observer(path):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(3)
        connection.connect(str(path))
        with connection.makefile("rb") as handle:
            def request(payload):
                connection.sendall(struct.pack("!I", len(payload)) + payload)
                _, reply = read_frame(handle)
                return decode_cbor(reply)

            def snapshot():
                return manager_state(request(b"\x82\x01\x00"))

            def place(revision, window, *bounds):
                message = b"\x85\x01\x01" + uint(revision) + uint(window["id"]) + b"\x84"
                message += b"".join(map(uint, bounds))
                assert request(message) == [1, 1, 0]

            yield snapshot, place


@contextmanager
def tiler_snapshots(tiler, manager):
    # The host allows one manager connection. Relay the tiler's exchanges to
    # observe acknowledged bounds while the same tiler stays connected.
    path = manager.with_name("relay")
    with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as upstream:
        listener.bind(str(path))
        listener.listen()
        listener.settimeout(8)
        upstream.settimeout(8)
        upstream.connect(str(manager))
        with process([tiler, path]), listener.accept()[0] as downstream:
            downstream.settimeout(8)
            with upstream.makefile("rb") as replies, downstream.makefile("rb") as requests:
                revision = 0
                pending = False

                def snapshot():
                    nonlocal revision, pending
                    while True:
                        if not pending:
                            upstream.sendall(b"".join(read_frame(requests)))
                        header, payload = read_frame(replies)
                        pending = False
                        downstream.sendall(header + payload)
                        reply = decode_cbor(payload)
                        if reply[:2] == [1, 3]:
                            _, _, revision, locked, outputs, inventory = reply
                            assert not locked
                            windows = {window["appId"]: window for window in inventory}
                            return outputs, windows

                def wait_until_idle():
                    nonlocal pending
                    header, payload = read_frame(requests)
                    assert decode_cbor(payload) == [1, 4, revision]
                    upstream.sendall(header + payload)
                    pending = True
                    # Let the headless host process the request before changing any windows.
                    readable, _, _ = select.select([upstream], [], [], 0.05)
                    assert not readable, "tiler wait returned before a change"

                yield snapshot, wait_until_idle


@contextmanager
def display(headless, **process_options):
    with tempfile.TemporaryDirectory(prefix="lame-wm-", dir="/tmp") as name:
        directory = Path(name)
        manager = directory / "wm"
        wayland = directory / "wayland-test"
        env = dict(os.environ, XDG_RUNTIME_DIR=name, WAYLAND_DISPLAY=wayland.name)
        env.pop("WAYLAND_SOCKET", None)

        config = directory / "foot.ini"
        config.write_text("[main]\nfont=monospace:size=11\nworkers=1\nresize-by-cells=no\n"
                          "initial-window-size-pixels=240x200\n")
        with process([headless, "--window-manager-socket", manager, wayland], env=env,
                     **process_options) as host:
            wait_for(manager.is_socket, "the manager socket")
            assert stat.S_IMODE(manager.stat().st_mode) == 0o600
            yield host, manager, env


@contextmanager
def terminal(manager, env, label):
    report = manager.with_name(f"pty-{label}")
    with process([
        "foot", "--config", manager.with_name("foot.ini"), "--app-id", f"lame.test.{label}",
        "--title", f"Tiler terminal {label}", sys.executable, "-B", __file__, "child", report,
    ], env=env) as app:
        yield app, report


def run_live(headless, tiler):
    with display(headless) as (_, manager, env), tiler_snapshots(tiler, manager) as (snapshot, wait_until_idle):
        outputs, windows = snapshot()
        assert len(outputs) == 1 and not windows
        wait_until_idle()

        def wait_for_columns(*labels):
            names = {f"lame.test.{label}" for label in labels}

            def applied():
                _, windows = snapshot()
                if set(windows) != names:
                    return False
                count = len(windows)
                for i, window in enumerate(sorted(windows.values(), key=lambda window: window["id"])):
                    x = 640 * i // count
                    bounds = {"x": x, "y": 0, "width": 640 * (i + 1) // count - x, "height": 480}
                    if window["bounds"] != bounds:
                        return False
                return {name: window["id"] for name, window in windows.items()}

            description = f"acknowledged bounds for {len(labels)} live tiles ({', '.join(labels)})"
            try:
                return wait_for(applied, description)
            except TimeoutError as error:
                raise RuntimeError(f"Timed out waiting for {description}") from error

        def pty_after_layout(report):
            after = time.monotonic()

            def advanced():
                if report.exists():
                    current = json.loads(report.read_text())
                    if current[-1] > after:
                        return current

            return wait_for(advanced, "the first PTY after layout")

        with terminal(manager, env, "one") as (first, report):
            original_ids = wait_for_columns("one")
            original = pty_after_layout(report)
            wait_until_idle()
            with terminal(manager, env, "two"):
                split_ids = wait_for_columns("one", "two")
                assert split_ids["lame.test.one"] == original_ids["lame.test.one"]
                split = pty_after_layout(report)
                assert split[:2] == original[:2] and split[2][1] < original[2][1]
                wait_until_idle()
                with terminal(manager, env, "three"):
                    third_ids = wait_for_columns("one", "two", "three")
                    assert all(third_ids[name] == id_ for name, id_ in split_ids.items())
                    thirds = pty_after_layout(report)
                    assert thirds[:2] == original[:2] and thirds[2][1] < split[2][1]
                    wait_until_idle()
                assert wait_for_columns("one", "two") == split_ids
                assert pty_after_layout(report)[:3] == split[:3]
                wait_until_idle()
            assert wait_for_columns("one") == original_ids
            assert pty_after_layout(report)[:3] == original[:3]
            assert first.poll() is None
    print("The live tiler kept the original Foot window and PTY through layouts of one, two, and three columns.")


def run(headless, tiler):
    with display(headless) as (host, manager, env), ExitStack() as peers:
        apps, reports = [], []
        with observer(manager) as (snapshot, _):
            for label in ("one", "two"):
                app, report = peers.enter_context(terminal(manager, env, label))
                reports.append(report)
                apps.append(app)
                wait_for(report.exists, f"the {label} PTY")
                wait_for(lambda: snapshot()[1].get(f"lame.test.{label}"), f"the {label} window")
            _, initial = snapshot()
        first, second = sorted(initial, key=lambda key: initial[key]["id"])
        original_ptys = [json.loads(report.read_text()) for report in reports]
        assert original_ptys[0][1] != original_ptys[1][1]

        def resized():
            return all(json.loads(report.read_text())[2] != original[2]
                       for report, original in zip(reports, original_ptys))

        def tiles_applied(snapshot):
            _, windows = snapshot()
            if set(windows) != set(initial):
                return False
            for name, x in ((first, 0), (second, 320)):
                window = windows[name]
                assert window["id"] == initial[name]["id"]
                assert window["title"].startswith("Tiler terminal ")
                if window["bounds"] != {"x": x, "y": 0, "width": 320, "height": 480}:
                    return False
            return True

        with process([tiler, manager]) as first_tiler:
            wait_for(resized, "both PTYs to resize")
            first_tiler.kill()
            assert first_tiler.wait(timeout=3) < 0

        with observer(manager) as (snapshot, place):
            wait_for(lambda: tiles_applied(snapshot), "both acknowledged tiles after the crash")
            revision, tiled = snapshot()
            before_move = json.loads(reports[1].read_text())[2]
            place(revision, tiled[second], 24, 24, 240, 240)
            wait_for(lambda: snapshot()[1][second]["bounds"]["x"] == 24, "an acknowledged move")
        wait_for(lambda: json.loads(reports[1].read_text())[2] != before_move,
                 "the moved terminal to resize its PTY")
        moved = [json.loads(report.read_text()) for report in reports]

        with process([tiler, manager]) as replacement:
            wait_for(lambda: json.loads(reports[1].read_text())[2] != moved[1][2],
                     "the replacement tiler to resize the existing PTY")
            assert replacement.poll() is None
        with observer(manager) as (snapshot, _):
            wait_for(lambda: tiles_applied(snapshot), "both acknowledged tiles after restart")
        assert host.poll() is None and all(app.poll() is None for app in apps)
        for report, original, before_restart in zip(reports, original_ptys, moved):
            def same_pty_advanced():
                current = json.loads(report.read_text())
                assert current[:2] == original[:2]
                return current[-1] > before_restart[-1]

            wait_for(same_pty_advanced, "the original PTY child after restart")
    print("The replacement tiler positioned both existing windows. Both Foot PTYs survived.")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: restart.py HEADLESS TILER")
    if sys.argv[1] == "child":
        child(Path(sys.argv[2]))
    else:
        run_live(sys.argv[1], sys.argv[2])
        run(sys.argv[1], sys.argv[2])
