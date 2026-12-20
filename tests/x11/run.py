"""Drive a real Xlib client and compare every pixel of each LAME output frame."""

import errno
import os
import select
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path


@contextmanager
def process(args, **kwargs):
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          bufsize=0, **kwargs) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                child.kill()


def line(child):
    if not select.select([child.stdout], [], [], 5)[0]:
        raise TimeoutError(f"{child.args} did not respond")
    return child.stdout.readline().strip()


def frame(host):
    host.stdin.write(b"f")
    return [int(value) for value in line(host).split()]


def expected(phase):
    pixels = [0xff0000ff] * (12 * 12)
    if phase in ("unmapped", "destroyed"):
        return pixels
    for y in range(4):
        for x in range(6):
            pixel = 0xff112233
            if phase != "mapped" and x < 3 and y >= 1:
                pixel = 0xff33aa22
            if phase in ("uploaded", "remapped") and x >= 4 and 1 <= y <= 2:
                pixel = 0xffe01100 + (y - 1) * 16 + (x - 4)
            pixels[(y + 5) * 12 + x + 3] = pixel
    return pixels


def read_exact(sock, size):
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError("unexpected disconnect")
        data.extend(chunk)
    return data


def check_error_reply(path):
    # A missing GC must not alias an unused GC slot. Xlib hides raw GC XIDs.
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(4)
        sock.connect(str(path))
        sock.sendall(struct.pack("<BB5H", ord("l"), 0, 11, 0, 0, 0, 0))
        prefix = read_exact(sock, 8)
        assert prefix[0] == 1
        setup = read_exact(sock, 4 * int.from_bytes(prefix[6:8], "little"))
        base = struct.unpack_from("<I", setup, 4)[0]
        sock.sendall(struct.pack("<BBHIIhhHHHHII", 1, 0, 8, base, 0x100,
                                 0, 0, 2, 2, 0, 1, 0, 0))
        sock.sendall(struct.pack("<BBHIIhhHH", 70, 0, 5, base, 0, 0, 0, 1, 1))
        reply = read_exact(sock, 32)
        assert reply[:4] == bytes((0, 13, 2, 0)) and reply[10] == 70


def run(host_exe, client_exe, features_exe, directory):
    xdir = Path("/tmp/.X11-unix")
    for n in range(1000):
        number = 30000 + (os.getpid() + n) % 30000
        path, lock = xdir / f"X{number}", Path(f"/tmp/.X{number}-lock")
        if not os.path.lexists(path) and not os.path.lexists(lock):
            break
    else:
        raise RuntimeError("no available test display number")
    args = [host_exe, str(directory / "wl"), str(number)]
    env = dict(os.environ, DISPLAY=f":{number}", XAUTHORITY=str(directory / "xauth"))
    with process(args) as host:
        assert line(host) == b"ready"
        assert int(lock.read_text()) == host.pid
        if sys.platform.startswith("linux"):
            with socket.socket(socket.AF_UNIX) as probe:
                try:
                    probe.bind("\0" + str(path))
                except OSError as error:
                    assert error.errno == errno.EADDRINUSE
                else:
                    raise AssertionError("Linux abstract display address was available")
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
        collision = subprocess.run([host_exe, str(directory / "other"), str(number)],
                                   capture_output=True, timeout=5)
        assert collision.returncode and int(lock.read_text()) == host.pid
        check_error_reply(path)
        with process([client_exe], env=env) as client:
            for phase in ("mapped", "drawn", "uploaded", "unmapped", "remapped", "destroyed"):
                assert line(client) == phase.encode(), phase
                assert frame(host) == expected(phase), phase
                client.stdin.write(b"n")
            assert client.wait(timeout=5) == 0
        with process([client_exe], env=env) as client:
            assert line(client) == b"mapped"
            assert frame(host) == expected("mapped")
            client.kill()
            client.wait(timeout=5)
            deadline = time.monotonic() + 5
            while frame(host) != expected("destroyed"):
                assert time.monotonic() < deadline, "disconnected window remained visible"
        with process([features_exe], env=env) as features:
            assert line(features) == b"input"
            host.stdin.write(b"i")
            assert features.wait(timeout=5) == 0
        host.stdin.write(b"q")
        assert host.wait(timeout=5) == 0
    assert not path.exists() and not lock.exists()

    if sys.platform.startswith("linux"):
        with socket.socket(socket.AF_UNIX) as occupant:
            occupant.bind("\0" + str(path))
            collision = subprocess.run(args, capture_output=True, timeout=5)
            assert collision.returncode and not path.exists() and not lock.exists()

    # With no X lock, an occupied filesystem entry must still survive startup.
    with path.open("xb") as occupant:
        try:
            occupant.write(b"reserved")
            occupant.flush()
            collision = subprocess.run(args, capture_output=True, timeout=5)
            assert collision.returncode and path.read_bytes() == b"reserved"
            assert not lock.exists()
        finally:
            path.unlink()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="lame-x11-") as directory:
        run(*sys.argv[1:], Path(directory))
    print("Native X11: mixed rendering, window management, input, selections, RENDER, MIT-SHM, and display ownership passed")
