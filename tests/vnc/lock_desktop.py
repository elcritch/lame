#!/usr/bin/env python3
"""Draw a solid session lock on a trusted Wayland socket for integration tests."""

import argparse
import os
from pathlib import Path
import socket
import struct
import time


LOCK = 0x33DD55


def wait_for(description, ready):
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        result = ready()
        if result:
            return result
        time.sleep(0.01)
    raise AssertionError(f"Timed out waiting for {description}")


def word_string(text):
    encoded = text.encode() + b"\0"
    return struct.pack("=I", len(encoded)) + encoded + bytes(-len(encoded) % 4)


class WaylandPeer:
    def __init__(self, stream):
        self.stream = stream
        self.stream.settimeout(4)
        self.next_id = 2
        self.globals = {}
        self.pending = []
        self.registry = self.allocate()
        self.request(1, 1, self.registry)
        self.sync()
        for object_id, opcode, data in self.pending:
            assert (object_id, opcode) == (self.registry, 0)
            name, length = struct.unpack_from("=II", data)
            interface = data[8:8 + length - 1].decode()
            self.globals.setdefault(interface, []).append(name)
        self.pending.clear()

    def allocate(self):
        object_id = self.next_id
        self.next_id += 1
        return object_id

    def request(self, object_id, opcode, *words, extra=b""):
        payload = struct.pack(f"={len(words)}I", *words) + extra
        self.stream.sendall(struct.pack("=II", object_id, ((8 + len(payload)) << 16) | opcode) + payload)

    def bind(self, interface, name=None, version=1):
        object_id = self.allocate()
        if name is None:
            name = self.globals[interface][-1]
        self.request(self.registry, 0, name,
                     extra=word_string(interface) + struct.pack("=II", version, object_id))
        return object_id

    def read(self, length):
        data = bytearray()
        while len(data) < length:
            chunk = self.stream.recv(length - len(data))
            assert chunk, "Wayland connection closed"
            data.extend(chunk)
        return bytes(data)

    def event(self, expected, opcode):
        for i, (object_id, event, data) in enumerate(self.pending):
            if (object_id, event) == (expected, opcode):
                del self.pending[i]
                return data
        while True:
            object_id, header = struct.unpack("=II", self.read(8))
            event = header & 0xFFFF
            data = self.read((header >> 16) - 8)
            if (object_id, event) == (expected, opcode):
                return data
            assert (object_id, event) != (1, 0), data
            if (object_id, event) != (1, 1):  # wl_display.delete_id
                self.pending.append((object_id, event, data))

    def sync(self):
        callback = self.allocate()
        self.request(1, 0, callback)
        self.event(callback, 0)

    def solid_buffer(self, pixel_manager, rgb):
        buffer = self.allocate()
        channels = [(rgb >> shift & 255) * 0x01010101 for shift in (16, 8, 0)]
        self.request(pixel_manager, 1, buffer, *channels, 0xFFFFFFFF)
        return buffer


class SolidDesktop:
    def __init__(self, peer, locked=False):
        self.peer = peer
        compositor = peer.bind("wl_compositor")
        output = peer.bind("wl_output")
        viewport_manager = peer.bind("wp_viewporter")
        self.pixel_manager = peer.bind("wp_single_pixel_buffer_manager_v1")
        self.surface = peer.allocate()
        self.buffer = None
        self.lock = None
        peer.request(compositor, 0, self.surface)
        if locked:
            manager = peer.bind("ext_session_lock_manager_v1")
            self.lock = peer.allocate()
            peer.request(manager, 1, self.lock)
            self.role = peer.allocate()
            peer.request(self.lock, 1, self.role, self.surface, output)
        else:
            manager = peer.bind("zwlr_layer_shell_v1")
            self.role = peer.allocate()
            peer.request(manager, 0, self.role, self.surface, output, 0,
                         extra=word_string("kms-vnc-test"))
            peer.request(self.role, 1, 15)  # Anchor the background to all edges.
            peer.request(self.surface, 6)
        self.viewport = peer.allocate()
        peer.request(viewport_manager, 1, self.viewport, self.surface)

    def resize(self, expected=None):
        serial, width, height = struct.unpack("=III", self.peer.event(self.role, 0))
        if expected is not None:
            assert (width, height) == expected, (width, height, expected)
        self.size = width, height
        self.peer.request(self.role, 1 if self.lock else 6, serial)
        self.peer.request(self.viewport, 2, width, height)

    def paint(self, rgb):
        peer = self.peer
        buffer = peer.solid_buffer(self.pixel_manager, rgb)
        peer.request(self.surface, 1, buffer, 0, 0)
        peer.request(self.surface, 2, 0, 0, *self.size)
        peer.request(self.surface, 6)
        if self.buffer is not None:
            peer.request(self.buffer, 0)
        self.buffer = buffer
        peer.sync()


def run_locker(directory):
    with socket.socket(fileno=int(os.environ["WAYLAND_SOCKET"])) as stream:
        peer = WaylandPeer(stream)
        wait_for("lock request", (directory / "request-lock").exists)
        lock = SolidDesktop(peer, locked=True)
        lock.resize()
        lock.paint(LOCK)
        (directory / "lock-pending").touch()
        peer.event(lock.lock, 0)
        (directory / "lock-confirmed").touch()
        wait_for("unlock request", (directory / "request-unlock").exists)
        peer.request(lock.lock, 2)
        peer.sync()
        (directory / "unlocked").touch()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control_directory", type=Path)
    run_locker(parser.parse_args().control_directory)
