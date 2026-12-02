#!/usr/bin/env python3
"""Verify standalone scanout mirroring with mock DRM and independent RFB clients."""

import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
import zlib

from lock_desktop import SolidDesktop, WaylandPeer, wait_for
from rfb_input import RfbInput


SMALL = (640, 480)
LARGE = (1280, 720)
FIRST = 0x2468AC
SECOND = 0xB47218


class Viewer(RfbInput):
    def __init__(self, path, zrle=False):
        super().__init__(path)
        self.encoding = 16 if zrle else 0
        self.compression = zlib.decompressobj()
        self.socket.sendall(struct.pack("!BxxxBBBBHHHBBBxxx", 0, 32, 24, 0, 1,
                                        255, 255, 255, 16, 8, 0))
        self.socket.sendall(struct.pack("!BBHii", 2, 0, 2, self.encoding, -223))

    def request(self):
        self.socket.sendall(struct.pack("!BBHHHH", 3, 0, 0, 0, self.width, self.height))

    def matches(self, color, size):
        self.request()
        opcode, _, count = struct.unpack("!BBH", self.read(4))
        assert opcode == 0, opcode
        pixel = struct.pack("<I", color)[:3]
        matched = True
        n_pixels = 0
        for _ in range(count):
            x, y, width, height, encoding = struct.unpack("!HHHHi", self.read(12))
            if encoding == -223:
                self.width, self.height = width, height
                continue
            assert encoding == self.encoding, (encoding, self.encoding)
            assert x + width <= self.width and y + height <= self.height
            n_pixels += width * height
            if encoding == 0:
                data = self.read(width * height * 4)
                for channel in range(3):
                    matched &= data[channel::4] == pixel[channel:channel + 1] * (width * height)
            else:
                length, = struct.unpack("!I", self.read(4))
                tiles = self.compression.decompress(self.read(length))
                # This fixture is solid on both the desktop and the blank frame.
                expected = (b"\1" + pixel) * ((width + 63) // 64 * ((height + 63) // 64))
                assert len(tiles) == len(expected), tiles[:32]
                matched &= tiles == expected
        return matched and (self.width, self.height) == size and n_pixels == size[0] * size[1]


@contextmanager
def start(command, env, log):
    with log.open("wb") as stream:
        host = subprocess.Popen(command, env=env, stdout=stream, stderr=stream)
    try:
        yield host
    finally:
        if host.poll() is None:
            host.terminate()
            try:
                host.wait(timeout=4)
            except subprocess.TimeoutExpired:
                host.kill()
                host.wait(timeout=4)


def check_lifecycle(host, directory, rfb_path, wayland_path, log, snapshot_viewer):
    control = directory / "output-control"
    hold = directory / "hold"
    unplugged = directory / "unplugged"

    def output(command):
        control.write_text(command)
        host.send_signal(signal.SIGHUP)

    def trace(message):
        return log.read_text().count(message)

    with socket.socket(socket.AF_UNIX) as stream:
        stream.connect(str(wayland_path))
        desktop = SolidDesktop(WaylandPeer(stream))
        desktop.resize(SMALL)
        desktop.paint(FIRST)
        with Viewer(rfb_path) as viewer:
            wait_for("first scanout", lambda: viewer.matches(FIRST, SMALL))
            hold.touch()
            submitted = trace("mock submit ")
            desktop.paint(SECOND)
            wait_for("held submission", lambda: trace("mock submit ") > submitted)
            assert viewer.matches(FIRST, SMALL), "mirror advanced before DRM completed the flip"
            hold.unlink()
            wait_for("new scanout", lambda: viewer.matches(SECOND, SMALL))

            output("1280x720")
            desktop.resize(LARGE)
            desktop.paint(SECOND)
            wait_for("RFB desktop resize", lambda: viewer.matches(SECOND, LARGE))

            disabled = trace("mock CRTC disabled")
            output("off")
            wait_for("output off", lambda: trace("mock CRTC disabled") > disabled)
            assert viewer.matches(0, LARGE), "powered-off output retained desktop pixels"
            output("on")
            wait_for("output on", lambda: viewer.matches(SECOND, LARGE))

            unplugged.touch()
            wait_for("connector loss", lambda: trace("KMS connector DP-3 disconnected"))
            assert viewer.matches(0, LARGE), "absent output retained desktop pixels"
            with Viewer(rfb_path, zrle=True) as second:
                assert second.matches(0, LARGE)
            unplugged.unlink()
            wait_for("connector recovery", lambda: viewer.matches(SECOND, LARGE))

            # Leave a Raw update in flight when the Wayland lock request arrives.
            viewer.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            viewer.request()
            assert select.select([viewer.socket], [], [], 2)[0], "Raw update did not start"
            hold.touch()
            (directory / "request-lock").touch()
            wait_for("pending lock", (directory / "lock-pending").exists)
            stale_bytes = 0
            while chunk := viewer.socket.recv(65536):
                stale_bytes += len(chunk)
            assert stale_bytes < LARGE[0] * LARGE[1] * 4, "in-flight desktop update completed"
            with Viewer(rfb_path, zrle=True) as locked:
                assert not (directory / "lock-confirmed").exists()
                assert locked.matches(0, LARGE), "new viewer saw desktop while lock was pending"
                hold.unlink()
                wait_for("confirmed lock", (directory / "lock-confirmed").exists)
                assert locked.matches(0, LARGE), "viewer saw the confirmed lock surface"
                hold.touch()
                (directory / "request-unlock").touch()
                wait_for("unlock", (directory / "unlocked").exists)
                assert locked.matches(0, LARGE), "desktop appeared before an unlocked flip"
                hold.unlink()
                wait_for("first unlocked flip", lambda: locked.matches(SECOND, LARGE))
        # Let the compositor change while no viewer is attached.
        flipped = trace("mock flip ")
        desktop.paint(FIRST)
        wait_for("detached desktop flip", lambda: trace("mock flip ") > flipped)
        with Viewer(rfb_path) as fresh:
            wait_for("fresh viewer's completed scanout", lambda: fresh.matches(FIRST, LARGE))
        snapshot = subprocess.run(
            [snapshot_viewer, rfb_path, "zrle", "snapshot", f"{FIRST:06x}"],
            check=True, capture_output=True, timeout=12,
        )
        header = f"P6\n{LARGE[0]} {LARGE[1]}\n255\n".encode()
        assert snapshot.stdout.startswith(header)
        assert snapshot.stdout[len(header):] == FIRST.to_bytes(3, "big") * (LARGE[0] * LARGE[1])


def main(standalone, snapshot_viewer):
    with tempfile.TemporaryDirectory(prefix="lame-kms-vnc-") as runtime:
        directory = Path(runtime)
        rfb_path = directory / "rfb"
        wayland_path = directory / "wayland"
        log = directory / "host.log"
        env = dict(((key, value) for key, value in os.environ.items()
                    if not key.startswith("LAME_MOCK_")),
                   XDG_RUNTIME_DIR=runtime, LAME_MOCK_TRACE_FLIPS="1",
                   LAME_MOCK_HOLD_FLIP_PATH=str(directory / "hold"),
                   LAME_MOCK_UNPLUGGED_PATH=str(directory / "unplugged"))
        for name in ("WAYLAND_SOCKET", "WAYLAND_DISPLAY", "WAYLAND_DEBUG"):
            env.pop(name, None)
        base = [standalone, "--drm", "/dev/null", "--connector", "DP-3",
                "--mode", "640x480", "--socket", wayland_path]
        public = directory / "public"
        public.mkdir()
        public.chmod(0o755)
        blocked = subprocess.run(base + ["--vnc-socket", public / "rfb"], env=env,
                                 capture_output=True, timeout=4)
        assert blocked.returncode and b"mode 0700" in blocked.stderr, blocked.stderr
        rfb_path.write_text("existing file")
        collision = subprocess.run(base + ["--vnc-socket", rfb_path], env=env,
                                   capture_output=True, timeout=4)
        assert collision.returncode and rfb_path.read_text() == "existing file", collision.stderr
        rfb_path.unlink()
        command = base + ["--vnc-socket", rfb_path, "--output-control", directory / "output-control",
                          "--session-locker", sys.executable, "--locker-arg", str(Path(__file__).with_name("lock_desktop.py").resolve()),
                          "--locker-arg", directory, "--lock-on-start"]
        try:
            with start(command, env, log) as host:
                wait_for("standalone sockets", lambda: rfb_path.is_socket() and wayland_path.is_socket())
                wait_for("private RFB permissions", lambda: stat.S_IMODE(rfb_path.stat().st_mode) == 0o600)
                check_lifecycle(host, directory, rfb_path, wayland_path, log, snapshot_viewer)
            assert host.returncode == 0, host.returncode
            assert not rfb_path.exists()
        except (AssertionError, OSError, RuntimeError, subprocess.SubprocessError):
            print(log.read_text(), file=sys.stderr)
            raise
    print("Standalone Raw and ZRLE mirror verified across completed flips, resize, output loss and lock")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("standalone", type=lambda path: Path(path).resolve())
    parser.add_argument("snapshot_viewer", type=lambda path: Path(path).resolve())
    args = parser.parse_args()
    main(args.standalone, args.snapshot_viewer)
