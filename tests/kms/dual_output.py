#!/usr/bin/env python3
"""Verify independent standalone scanout, lock confirmation, and connector removal."""

import os
from pathlib import Path
import re
import socket
import struct
import sys
import tempfile

from capture import start


VNC_FIXTURES = Path(__file__).resolve().parents[1] / "vnc"
sys.path.insert(0, str(VNC_FIXTURES))
from lock_desktop import LOCK, WaylandPeer, wait_for


def fullscreen(peer, output, rgb):
    compositor = peer.bind("wl_compositor")
    shell = peer.bind("xdg_wm_base")
    viewporter = peer.bind("wp_viewporter")
    pixels = peer.bind("wp_single_pixel_buffer_manager_v1")
    surface, xdg, toplevel, viewport = (peer.allocate() for _ in range(4))
    peer.request(compositor, 0, surface)
    peer.request(shell, 2, xdg, surface)
    peer.request(xdg, 1, toplevel)
    peer.request(toplevel, 11, output)
    peer.request(viewporter, 1, viewport, surface)
    peer.request(surface, 6)
    width, height = struct.unpack_from("=ii", peer.event(toplevel, 0))
    assert (width, height) == (640, 480), (width, height)
    serial, = struct.unpack("=I", peer.event(xdg, 0))
    peer.request(xdg, 4, serial)
    peer.request(viewport, 2, width, height)

    def paint(color, frame=False):
        # A surviving output can move when another connector disappears.
        peer.sync()
        for object_id, opcode, data in peer.pending:
            if (object_id, opcode) == (xdg, 0):
                serial, = struct.unpack("=I", data)
                peer.request(xdg, 4, serial)
        peer.pending[:] = [event for event in peer.pending if event[:2] != (xdg, 0)]
        buffer = peer.solid_buffer(pixels, color)
        peer.request(surface, 1, buffer, 0, 0)
        peer.request(surface, 2, 0, 0, width, height)
        callback = None
        if frame:
            callback = peer.allocate()
            peer.request(surface, 3, callback)
        peer.request(surface, 6)
        peer.sync()
        peer.request(buffer, 0)
        return callback

    paint(rgb)
    return paint


def outputs(peer):
    result = {}
    for global_name in peer.globals["wl_output"]:
        output = peer.bind("wl_output", global_name, version=4)
        data = peer.event(output, 4)
        length, = struct.unpack_from("=I", data)
        name = data[4:4 + length - 1].decode()
        position = struct.unpack_from("=ii", peer.event(output, 0))
        result[name] = (global_name, output, position)
    return result


def run(host_path, directory):
    path = directory / "wayland"
    log = directory / "log"
    hold = directory / "hold-second"
    unplugged = directory / "unplug"
    env = dict(os.environ, XDG_RUNTIME_DIR=str(directory), LAME_MOCK_MULTI_OUTPUT="1",
               LAME_MOCK_TRACE_PIXELS="1", LAME_MOCK_HOLD_SECOND_FLIP_PATH=str(hold),
               LAME_MOCK_UNPLUGGED_PATH=str(unplugged), LAME_MOCK_UNPLUGGED_CONNECTOR="DP-3")
    command = [host_path, "--socket", path, "--drm", "/dev/null", "--connector", "DP-3",
               "--connector", "DP-4", "--mode", "640x480", "--session-locker", sys.executable,
               "--locker-arg", VNC_FIXTURES / "lock_desktop.py", "--locker-arg", directory,
               "--lock-on-start"]

    def wait_pixel(crtc, rgb):
        def latest():
            samples = re.findall(rf"^mock scanout {crtc} ([\da-f]+)$", log.read_text(), re.M)
            return samples and int(samples[-1], 16) == rgb
        wait_for(f"CRTC {crtc} to display {rgb:06x}", latest)

    with start(command, env, log) as host:
        wait_for("standalone listener", path.is_socket)
        with socket.socket(socket.AF_UNIX) as left, socket.socket(socket.AF_UNIX) as right:
            left.connect(str(path))
            right.connect(str(path))
            first, second = WaylandPeer(left), WaylandPeer(right)
            ports = outputs(first)
            assert {k: v[2] for k, v in ports.items()} == {"DP-3": (0, 0), "DP-4": (640, 0)}, ports
            repaint_left = fullscreen(first, ports["DP-3"][1], 0x2468ac)
            repaint = fullscreen(second, outputs(second)["DP-4"][1], 0xb47218)
            wait_pixel(23, 0x2468ac)
            wait_pixel(33, 0xb47218)

            hold.touch()
            delayed = repaint(0xa7213d, frame=True)
            ready = repaint_left(0x129586, frame=True)
            first.event(ready, 0)
            second.sync()
            assert all(event[:2] != (delayed, 0) for event in second.pending)
            wait_pixel(33, 0xb47218)
            hold.unlink()
            second.event(delayed, 0)
            wait_pixel(33, 0xa7213d)

            hold.touch()
            (directory / "request-lock").touch()
            wait_for("submitted lock", (directory / "lock-pending").exists)
            wait_pixel(23, 0)
            assert not (directory / "lock-confirmed").exists()
            hold.unlink()
            wait_for("confirmed lock", (directory / "lock-confirmed").exists)
            # The locker binds the last advertised output. The other stays black.
            wait_pixel(33, LOCK)
            wait_pixel(23, 0)
            (directory / "request-unlock").touch()
            wait_pixel(23, 0x129586)
            wait_pixel(33, 0xa7213d)

            unplugged.touch()
            removed, = struct.unpack("=I", second.event(second.registry, 1))
            assert removed == ports["DP-3"][0], removed
            left.close()
            repaint(0x578ca3)
            wait_pixel(33, 0x578ca3)

            unplugged.unlink()
            second.event(second.registry, 0)
            with socket.socket(socket.AF_UNIX) as reconnected:
                reconnected.connect(str(path))
                third = WaylandPeer(reconnected)
                ports = outputs(third)
                assert {k: v[2] for k, v in ports.items()} == {"DP-4": (0, 0), "DP-3": (640, 0)}, ports
                fullscreen(third, ports["DP-3"][1], 0x941b32)
                wait_pixel(23, 0x941b32)
                wait_pixel(33, 0x578ca3)
            assert host.poll() is None
    assert host.returncode == 0, host.returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="lame-dual-output-") as runtime:
        directory = Path(runtime)
        try:
            run(sys.argv[1], directory)
        except Exception:
            print((directory / "log").read_text(), file=sys.stderr)
            raise
    print("Two fullscreen windows, all-output lock confirmation, and independent hotplug recovery passed.")
