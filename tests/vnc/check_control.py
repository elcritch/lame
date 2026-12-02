"""Verify RFB input event order, disconnect releases, and the Wayland lock guard."""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

from rfb_input import RfbInput, US_KEYMAP
from run import expect_exit, expect_line, process


SHIFT = 0xffe1


def command(host, letter):
    host.stdin.write(letter.encode())
    expect_line(host, letter)


def check(binary):
    with tempfile.TemporaryDirectory(prefix="lame-vnc-seat-", dir="/tmp") as directory:
        socket = Path(directory) / "rfb"
        with process(
            [binary, directory],
            env=dict(os.environ, **US_KEYMAP),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        ) as host:
            expect_line(host, "ready")
            with RfbInput(socket) as controller:
                controller.pointer(2, 1)
                controller.refresh()
                command(host, "f")
                with RfbInput(socket) as observer:
                    observer.tap("x")
                    observer.pointer(4, 2, 1)
                    observer.refresh()
                controller.pointer(3, 1, 1)
                controller.key(SHIFT, True)
                controller.tap("A")
                controller.refresh()
                command(host, "i")
            command(host, "d")

            with RfbInput(socket) as controller:
                controller.pointer(2, 1)
                controller.key(SHIFT, True)
                controller.refresh()
                command(host, "l")
                controller.tap("a")
                controller.pointer(4, 2, 1)
                controller.refresh()
                command(host, "g")
            command(host, "g")
            command(host, "u")
            host.stdin.close()
            expect_exit(host)
    print("RFB seat verified event order, exclusive input, disconnect releases, and an active lock.")


if __name__ == "__main__":
    check(sys.argv[1])
