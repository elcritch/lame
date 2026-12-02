"""Type through local RFB into a real Foot PTY. Requires the foot executable."""

import os
import subprocess
import sys
import tempfile
import time
import tty
from pathlib import Path

from rfb_input import RfbInput, US_KEYMAP
from run import expect_exit, process


SHIFT = 0xffe1
CONTROL = 0xffe3


def pty_child(directory):
    tty.setcbreak(sys.stdin.fileno())
    directory = Path(directory)
    (directory / "tty").write_text(os.ttyname(sys.stdin.fileno()))
    with (directory / "typed").open("wb", buffering=0) as typed:
        sys.stdout.write("\x1b[48;2;4;35;91m\x1b[2J\x1b[H\x1b[?25l")
        sys.stdout.flush()
        while data := os.read(sys.stdin.fileno(), 1024):
            typed.write(data)


def wait_for(predicate, timeout=8):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= deadline:
            raise RuntimeError("timed out waiting for Foot or RFB")
        time.sleep(0.02)


def check(desktop):
    with tempfile.TemporaryDirectory(prefix="lame-vnc-foot-", dir="/tmp") as name:
        directory = Path(name)
        socket = directory / "rfb"
        typed = directory / "typed"
        environment = dict(
            os.environ, XDG_RUNTIME_DIR=name, WAYLAND_DISPLAY="wayland-lame", **US_KEYMAP
        )
        config = directory / "foot.ini"
        config.write_text(
            "[main]\nfont=monospace:size=11\nworkers=1\ninitial-window-size-pixels=760x365\n"
        )
        with process(
            [desktop, "--control", "--size", "800x400", directory], env=environment
        ) as host:
            wait_for(socket.is_socket)
            with process(
                ["foot", "--config", config, sys.executable, "-B", __file__, "child", directory],
                env=environment,
            ) as foot:
                wait_for(typed.exists)
                original_tty = (directory / "tty").read_text()
                with RfbInput(socket) as viewer:
                    pixel = bytes.fromhex("5b230400")
                    wait_for(lambda: viewer.refresh(full=True).count(pixel) > 100)
                    viewer.pointer(40, 40, 1)
                    viewer.pointer(40, 40)
                    viewer.refresh()

                    with RfbInput(socket) as observer:
                        observer.tap("x")
                        observer.refresh()
                        viewer.key(SHIFT, True)
                        viewer.tap("A")
                        viewer.key(SHIFT, False)
                        viewer.key(CONTROL, True)
                        viewer.tap("a")
                        viewer.key(CONTROL, False)
                        viewer.refresh()
                        wait_for(lambda: typed.read_bytes().endswith(b"\x01"))
                        assert typed.read_bytes() == b"A\x01"

                    viewer.key(SHIFT, True)
                    viewer.key(CONTROL, True)
                    viewer.pointer(45, 40, 1)
                    viewer.refresh()

                with RfbInput(socket) as reconnected:
                    reconnected.refresh()
                    reconnected.pointer(45, 40)
                    reconnected.tap("b")
                    reconnected.refresh()
                    wait_for(lambda: typed.read_bytes().endswith(b"b"))
                    assert typed.read_bytes() == b"A\x01b"
                    assert foot.poll() is None and (directory / "tty").read_text() == original_tty
                    print(f"Same Foot PTY {original_tty} received Shift+A, Ctrl+A, and b after reconnect.")

                foot.terminate()
                foot.wait(timeout=5)
            host.terminate()
            expect_exit(host)


if __name__ == "__main__":
    if sys.argv[1] == "child":
        pty_child(sys.argv[2])
    else:
        check(sys.argv[1])
