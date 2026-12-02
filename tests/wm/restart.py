"""Kill and replace the tiler while two Foot windows and their PTYs stay alive."""

import json
import os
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


@contextmanager
def observer(path):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(3)
        connection.connect(str(path))
        with connection.makefile("rb") as handle:
            def request(payload):
                connection.sendall(struct.pack("!I", len(payload)) + payload)
                length, = struct.unpack("!I", handle.read(4))
                assert 0 < length <= 4 * 1024 * 1024
                return decode_cbor(handle.read(length))

            def snapshot():
                version, opcode, revision, locked, work_area, windows = request(b"\x82\x01\x00")
                assert (version, opcode, locked, work_area) == (1, 0, False, [0, 0, 640, 480])
                return revision, {window["appId"]: window for window in windows}

            def place(revision, window, *bounds):
                message = b"\x85\x01\x01" + uint(revision) + uint(window["id"]) + b"\x84"
                message += b"".join(map(uint, bounds))
                assert request(message) == [1, 1, 0]

            yield snapshot, place


def run(headless, tiler):
    with tempfile.TemporaryDirectory(prefix="lame-wm-", dir="/tmp") as name, ExitStack() as peers:
        directory = Path(name)
        manager = directory / "wm"
        wayland = directory / "wayland-test"
        env = dict(os.environ, XDG_RUNTIME_DIR=name, WAYLAND_DISPLAY=wayland.name)
        env.pop("WAYLAND_SOCKET", None)
        host = peers.enter_context(process([headless, "--window-manager-socket", manager, wayland], env=env))
        wait_for(manager.is_socket, "the manager socket")
        assert stat.S_IMODE(manager.stat().st_mode) == 0o600

        config = directory / "foot.ini"
        config.write_text("[main]\nfont=monospace:size=11\nworkers=1\nresize-by-cells=no\n"
                          "initial-window-size-pixels=240x200\n")
        apps, reports = [], []
        with observer(manager) as (snapshot, _):
            for label in ("one", "two"):
                report = directory / f"pty-{label}"
                reports.append(report)
                apps.append(peers.enter_context(process([
                    "foot", "--config", config, "--app-id", f"lame.test.{label}",
                    "--title", f"Tiler terminal {label}", sys.executable, "-B", __file__, "child", report,
                ], env=env)))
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
        run(sys.argv[1], sys.argv[2])
