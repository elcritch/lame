"""Verify exact RFB pixels across viewer sessions and simulated output flips."""

import os
import select
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path


@contextmanager
def process(args, **kwargs):
    with subprocess.Popen(args, bufsize=0, **kwargs) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                child.kill()


def expect_line(child, expected):
    readable, _, _ = select.select([child.stdout], [], [], 5)
    line = child.stdout.readline() if readable else b""
    if line != expected.encode() + b"\n":
        raise RuntimeError(f"{child.args[0]}: expected {expected!r}, got {line!r}")


def expect_exit(child):
    result = child.wait(timeout=5)
    if result != 0:
        raise RuntimeError(f"{child.args[0]}: exited with status {result}")


def expect_socket_removed(socket):
    if socket.exists():
        raise RuntimeError(f"{socket} survived shutdown")


def check_desktop(desktop, app, viewer, encoding):
    with tempfile.TemporaryDirectory(prefix="lame-vnc-", dir="/tmp") as directory:
        wayland = Path(directory) / "wayland-lame"
        rfb = Path(directory) / "rfb"
        with process([desktop, "--size", "800x400", directory], stdout=subprocess.PIPE) as host:
            expect_line(host, f"WAYLAND_DISPLAY={wayland}")
            expect_line(host, f"RFB_SOCKET={rfb}")
            environment = dict(os.environ, XDG_RUNTIME_DIR=directory, WAYLAND_DISPLAY=wayland.name)
            with process([app], env=environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as client:
                expect_line(client, "initial")
                subprocess.run([viewer, str(rfb), encoding, "initial"], check=True, timeout=10)

                # The first RFB viewer has exited. The same Wayland process and
                # toplevel commit again and receive a frame callback while detached.
                client.stdin.write(b"n")
                expect_line(client, "updated")
                with process([viewer, str(rfb), encoding, "reconnect"], stdout=client.stdin) as second:
                    client.stdin.close()
                    expect_line(client, "incremental")
                    expect_exit(second)
                expect_exit(client)

            host.terminate()
            expect_exit(host)
            expect_socket_removed(wayland)
            expect_socket_removed(rfb)


def check_mirror(mirror, viewer, encoding):
    with tempfile.TemporaryDirectory(prefix="lame-vnc-", dir="/tmp") as directory:
        rfb = Path(directory) / "rfb"
        with process([mirror, directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as host:
            expect_line(host, "ready")
            with process([viewer, str(rfb), encoding, "mirror"], stdout=host.stdin) as client:
                host.stdin.close()
                expect_exit(client)
            expect_exit(host)
            expect_socket_removed(rfb)


def check_cli(desktop):
    result = subprocess.run([desktop, "--help"], check=True, capture_output=True, timeout=5)
    if b"PRIVATE_RUNTIME_DIRECTORY" not in result.stdout or b"--control" not in result.stdout:
        raise RuntimeError("headless VNC CLI help is missing the runtime argument or control option")
    with tempfile.TemporaryDirectory(prefix="lame-vnc-", dir="/tmp") as directory:
        Path(directory).chmod(0o755)
        result = subprocess.run([desktop, directory], capture_output=True, timeout=5)
        if result.returncode == 0 or b"mode 0700" not in result.stderr:
            raise RuntimeError("headless VNC accepted a shared runtime directory")
        if any(Path(directory).iterdir()):
            raise RuntimeError("headless VNC touched a shared runtime directory")


if __name__ == "__main__":
    desktop, app, mirror, viewer = sys.argv[1:]
    check_cli(desktop)
    for encoding in ("raw", "zrle"):
        print(f"Testing headless viewer reconnect with {encoding}", flush=True)
        check_desktop(desktop, app, viewer, encoding)
        print(f"Testing simulated output mirroring with {encoding}", flush=True)
        check_mirror(mirror, viewer, encoding)
